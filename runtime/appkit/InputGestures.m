// Native iPadOS gestures for AoeGameViewHost:
// - Calibrated 2/3-finger map pan (inverts AoE2:DE's right-drag joystick curve)
// - Pinch zoom & mouse/trackpad scroll-wheel zoom
// - Apple Pencil (2nd gen / Pro) double-tap & squeeze deselect
// - Disables iPadOS 3-finger undo/copy HUD

typedef NS_ENUM(NSInteger, AoeMapGestureMode) {
    AoeMapModeUndecided,
    AoeMapModeZoom,
    AoeMapModeScroll
};
static AoeMapGestureMode AoeMapMode;

static BOOL AoeGestureRunning(UIGestureRecognizer *g) {
    return g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged;
}

static const CGFloat AoeScrollDeadZone = 68.0;
static const CGFloat AoeScrollLinear = 3.84;
static const CGFloat AoeScrollSquare = 0.0622;
static const CGFloat AoeScrollYStretch = 1.78;
static const CGFloat AoeScrollMaxSpeed = 1800.0;
static const CGFloat AoeScrollCatchUp = 0.08;
static const CGFloat AoeScrollGain = 1.2;

static CGFloat AoeScrollRadius(CGFloat speed) {
    return AoeScrollDeadZone +
           (sqrt(AoeScrollLinear * AoeScrollLinear + 4.0 * AoeScrollSquare * speed) - AoeScrollLinear) /
           (2.0 * AoeScrollSquare);
}

static struct {
    BOOL active, started, pressed;
    CGPoint fingerStart, finger, base, target, moved, velocity, anchor;
    NSTimeInterval pressedAt, tick;
    __unsafe_unretained NSTimer *timer;
} AoeScroll;

@implementation AoeGameViewHost (Gestures)

- (UIEditingInteractionConfiguration)editingInteractionConfiguration API_AVAILABLE(ios(13.0)) {
    return UIEditingInteractionConfigurationNone;
}

- (void)installGestures {
    self.multipleTouchEnabled = YES;

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleMapPan:)];
    pan.minimumNumberOfTouches = 2;
    pan.maximumNumberOfTouches = 4;
    pan.allowedTouchTypes = @[@(UITouchTypeDirect)];
    pan.cancelsTouchesInView = NO;
    pan.delegate = self;
    [self addGestureRecognizer:pan];
    self.mapPan = pan;

    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(handlePinch:)];
    pinch.cancelsTouchesInView = YES;
    pinch.delegate = self;
    [self addGestureRecognizer:pinch];
    self.zoomPinch = pinch;

    // Hardware mouse scroll wheel & two-finger trackpad scroll -> zoom.
    UIPanGestureRecognizer *wheel = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleScrollWheel:)];
    wheel.allowedScrollTypesMask = UIScrollTypeMaskAll;
    wheel.allowedTouchTypes = @[];
    wheel.delegate = self;
    [self addGestureRecognizer:wheel];

    if (@available(iOS 12.1, *)) {
        UIPencilInteraction *pencil = [UIPencilInteraction new];
        pencil.delegate = (id<UIPencilInteractionDelegate>)self;
        [self addInteraction:pencil];
    }
}

- (void)pencilDeselect {
    AoePencilOrderArmed = NO;
    AoeGlobalOrderMode = NO;
    AoeRefreshAllOrderButtons();
    static NSTimeInterval lastAt = 0;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - lastAt < 0.3) return;
    lastAt = now;
    if (!AoeMaybeSelected && !AoeMenuOpen) return;
    AoeMaybeSelected = NO;
    AoeMenuOpen = NO;
    AoePostVirtualKey(53, @"\e", YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        AoePostVirtualKey(53, @"\e", NO);
    });
}

- (void)pencilInteractionDidTap:(UIPencilInteraction *)interaction API_AVAILABLE(ios(12.1)) {
    (void)interaction;
    if (UIPencilInteraction.preferredTapAction != UIPencilPreferredActionIgnore) [self pencilDeselect];
}
- (void)pencilInteraction:(UIPencilInteraction *)interaction didReceiveTap:(UIPencilInteractionTap *)tap API_AVAILABLE(ios(17.5)) {
    (void)interaction; (void)tap;
    if (UIPencilInteraction.preferredTapAction != UIPencilPreferredActionIgnore) [self pencilDeselect];
}
- (void)pencilInteraction:(UIPencilInteraction *)interaction didReceiveSqueeze:(UIPencilInteractionSqueeze *)sq API_AVAILABLE(ios(17.5)) {
    (void)interaction;
    if (sq.phase == UIPencilInteractionPhaseEnded &&
        UIPencilInteraction.preferredSqueezeAction != UIPencilPreferredActionIgnore) {
        [self pencilDeselect];
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    return (a == self.zoomPinch && b == self.mapPan) || (a == self.mapPan && b == self.zoomPinch);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    (void)g;
    for (UIView *v = touch.view; v && v != self; v = v.superview) {
        if ([v isKindOfClass:UIControl.class]) return NO;
    }
    return YES;
}

- (void)handleMapPan:(UIPanGestureRecognizer *)g {
    static CGPoint offset, last;
    static NSUInteger fingers;
    CGPoint c = [g locationInView:self];
    UIGestureRecognizerState st = g.state;
    if (st == UIGestureRecognizerStateBegan) {
        offset = CGPointZero;
        fingers = g.numberOfTouches;
        if (!AoeGestureRunning(self.zoomPinch)) AoeMapMode = AoeMapModeUndecided;
    } else if (g.numberOfTouches != fingers) {
        fingers = g.numberOfTouches;
        offset = CGPointMake(last.x - c.x, last.y - c.y);
    }
    if (g.numberOfTouches >= 3 && AoeMapMode != AoeMapModeZoom) AoeMapMode = AoeMapModeScroll;
    CGPoint pt = CGPointMake(c.x + offset.x, c.y + offset.y);
    last = pt;
    NSInteger phase = (st == UIGestureRecognizerStateBegan) ? 0 :
                      (st == UIGestureRecognizerStateChanged) ? 1 :
                      (st == UIGestureRecognizerStateEnded || st == UIGestureRecognizerStateCancelled ||
                       st == UIGestureRecognizerStateFailed) ? 2 : -1;
    [self mapScrollPhase:phase point:pt];
}

- (void)mapScrollPhase:(NSInteger)phase point:(CGPoint)pt {
    if (phase == 0) {
        AoeMenuOpen = NO;
        AoeScroll.active = YES;
        AoeScroll.started = NO;
        AoeScroll.fingerStart = AoeScroll.finger = pt;
        AoeScroll.base = AoeScroll.target;
        return;
    }
    if (!AoeScroll.active) return;
    if (AoeMapMode == AoeMapModeZoom && !AoeScroll.started) {
        if (phase == 2) AoeScroll.active = NO;
        return;
    }
    if (!AoeScroll.started) {
        CGFloat moved = hypot(pt.x - AoeScroll.fingerStart.x, pt.y - AoeScroll.fingerStart.y);
        if (phase == 1 && moved >= ((AoeMapMode == AoeMapModeScroll || AoeScroll.pressed) ? 6.0 : 16.0)) {
            AoeScroll.started = YES;
            AoeMapMode = AoeMapModeScroll;
        }
    }
    if (AoeScroll.started) {
        AoeScroll.finger = pt;
        AoeScroll.target = CGPointMake(AoeScroll.base.x + (pt.x - AoeScroll.fingerStart.x) * AoeScrollGain,
                                       AoeScroll.base.y + (pt.y - AoeScroll.fingerStart.y) * AoeScrollGain);
        if (!AoeScroll.pressed) {
            AoeScroll.pressed = YES;
            AoeScroll.pressedAt = AoeScroll.tick = CACurrentMediaTime();
            AoeScroll.moved = AoeScroll.velocity = CGPointZero;
            AoeScroll.anchor = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetHeight(self.bounds) * 0.43);
            [self dispatchMouse:5 point:AoeScroll.anchor wheel:0];
            [self dispatchMouse:3 point:AoeScroll.anchor wheel:0];
            __weak AoeGameViewHost *weakSelf = self;
            NSTimer *t = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *timer) {
                (void)timer;
                [weakSelf mapScrollTick];
            }];
            [NSRunLoop.mainRunLoop addTimer:t forMode:NSRunLoopCommonModes];
            AoeScroll.timer = t;
        }
    }
    if (phase == 2) {
        AoeScroll.active = NO;
        if (!AoeGestureRunning(self.zoomPinch)) AoeMapMode = AoeMapModeUndecided;
    }
}

- (void)mapScrollTick {
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval dt = MIN(now - AoeScroll.tick, 0.1);
    AoeScroll.tick = now;
    AoeScroll.moved.x += AoeScroll.velocity.x * dt;
    AoeScroll.moved.y += AoeScroll.velocity.y * dt;
    CGPoint need = CGPointMake(AoeScroll.target.x - AoeScroll.moved.x, AoeScroll.target.y - AoeScroll.moved.y);
    CGFloat dist = hypot(need.x, need.y);
    if (dist < 1.5 && !AoeScroll.active && (now - AoeScroll.pressedAt) >= 0.35) {
        [AoeScroll.timer invalidate];
        AoeScroll.timer = nil;
        AoeScroll.pressed = NO;
        AoeScroll.velocity = CGPointZero;
        [self dispatchMouse:7 point:AoeScroll.anchor wheel:0];
        [self dispatchMouse:4 point:AoeScroll.anchor wheel:0];
        [self dispatchMouse:5 point:AoeScroll.finger wheel:0];
        AoeScroll.target = AoeScroll.moved = CGPointZero;
        return;
    }
    CGFloat speed = (dist < 1.5) ? 0 : MIN(dist / AoeScrollCatchUp, AoeScrollMaxSpeed);
    AoeScroll.velocity = (speed > 0) ? CGPointMake(need.x / dist * speed, need.y / dist * speed) : CGPointZero;
    CGPoint ptr = AoeScroll.anchor;
    if (speed > 0) {
        CGFloat r = AoeScrollRadius(speed);
        ptr = CGPointMake(AoeScroll.anchor.x - need.x / dist * r,
                          AoeScroll.anchor.y - need.y / dist * r / AoeScrollYStretch);
    }
    [self dispatchMouse:7 point:ptr wheel:0];
}

- (void)sendZoomSteps:(CGFloat *)pending point:(CGPoint)pt {
    while (fabs(*pending) >= 1.0) {
        CGFloat step = (*pending > 0) ? 1.0 : -1.0;
        [self dispatchMouse:22 point:pt wheel:step];
        *pending -= step;
    }
}

- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    static CGFloat pending;
    if (g.state == UIGestureRecognizerStateBegan) {
        pending = 0;
        if (!AoeGestureRunning(self.mapPan)) AoeMapMode = AoeMapModeUndecided;
    }
    if (g.state != UIGestureRecognizerStateChanged) return;
    if (g.numberOfTouches != 2 || AoeMapMode == AoeMapModeScroll) { g.scale = 1; pending = 0; return; }
    pending += log(g.scale) * 21.0;
    g.scale = 1;
    if (fabs(pending) >= 1.0) AoeMapMode = AoeMapModeZoom;
    [self sendZoomSteps:&pending point:[g locationInView:self]];
}

- (void)handleScrollWheel:(UIPanGestureRecognizer *)g {
    static CGFloat pending;
    if (g.state == UIGestureRecognizerStateBegan) {
        pending = 0;
        AoeSetHardwareInputMode(YES);
    }
    if (g.state != UIGestureRecognizerStateChanged) return;
    pending += [g translationInView:self].y / 8.0;
    [g setTranslation:CGPointZero inView:self];
    [self sendZoomSteps:&pending point:[g locationInView:self]];
}

@end
