// Direct touch and Apple Pencil for AoeGameViewHost, as one state machine instead of competing
// gesture recognizers. Included by WindowViewHost.m. Hardware pointers never enter this file,
// except to end a running map pan.
//
// A press is only sent to the game once its meaning is known, so a second finger never has to
// undo a click. Points are in window coordinates.

typedef NS_ENUM(NSInteger, AoeTouchState) {
    AoeTouchIdle,
    AoeTouchPending,    // one contact in the world, not decided yet
    AoeTouchPress,      // HUD, minimap, menus: direct button press
    AoeTouchWaiting,    // like Press, but a pan still has to let go of the right button
    AoeTouchBox,        // selection box
    AoeTouchAim,        // sliding a building ghost / command target; lift confirms
    AoeTouchNav,        // two or more fingers
    AoeTouchConsumed    // done, waiting for all contacts to lift
};
typedef NS_ENUM(NSInteger, AoeNavMode) { AoeNavUndecided, AoeNavPan, AoeNavZoom };

static const NSTimeInterval AoeHoldDelay = 0.28, AoeBoxGrace = 0.045, AoeHoverSettle = 0.040;
static const NSTimeInterval AoeClickHold = 0.020;      // two 120 Hz frames between down and up
static const NSTimeInterval AoeTwoFingerTapMax = 0.35, AoeDoubleTapWindow = 0.35;
static const CGFloat AoeFingerSlop = 10, AoePencilSlop = 6, AoeDoubleTapRadius = 24;

static struct {
    AoeTouchState state;
    AoeNavMode nav;
    BOOL pencil, secondary, moved;
    NSUInteger generation;          // invalidates timers of earlier touches
    CGPoint start, last;
    NSTimeInterval startedAt;
    // Two-finger navigation
    CGPoint navStart, navPrev, tapPoint;
    CGFloat spreadStart, spreadPrev, notches;
    NSUInteger navFingers;
    BOOL navMoved;
    CGPoint fingerVelocity;
    NSTimeInterval navAt, navTick;
    // Double tap
    CGPoint clickPoint;
    NSTimeInterval clickAt;
    NSInteger clickCount;
} T;

static NSMutableArray<UITouch *> *AoeContacts;
static __weak UITouch *AoePrimary;
static dispatch_block_t AoePendingUp;
static AoePan AoeMapPan;
static CGPoint AoePanAnchor;
static CADisplayLink *AoePanLink;
static NSMutableString *AoeTouchLog;

extern NSString *AoeCurrentCursorName(void);
extern NSInteger AoeCurrentCursorKind(void);
extern void AoeUIKitSetPointerOwned(BOOL owned);

// Anonymous tap statistics (cursor name + decision) for tuning; only sent when the build has a
// diagnostics URL.
static void AoeLogTap(NSString *line) {
    if (!AoeDiagBaseURL().length) return;
    if (!AoeTouchLog) AoeTouchLog = [NSMutableString string];
    [AoeTouchLog appendFormat:@"%@\n", line];
    if (AoeTouchLog.length < 1200) return;
    AoePostDiag(@"/touch", AoeTouchLog, NO);
    [AoeTouchLog setString:@""];
}

static BOOL AoeMapPanActive(void) { return AoeMapPan.pressed; }

static void AoeFlushPendingUp(void) {
    dispatch_block_t up = AoePendingUp;
    AoePendingUp = nil;
    if (up) up();
}

@implementation AoeGameViewHost (Gestures)

- (UIEditingInteractionConfiguration)editingInteractionConfiguration API_AVAILABLE(ios(13.0)) {
    return UIEditingInteractionConfigurationNone;
}

- (void)installGestures {
    self.multipleTouchEnabled = YES;
    if (!AoeContacts) AoeContacts = [NSMutableArray array];

    // Hardware mouse scroll wheel & two-finger trackpad scroll -> zoom.
    UIPanGestureRecognizer *wheel = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleScrollWheel:)];
    wheel.allowedScrollTypesMask = UIScrollTypeMaskAll;
    wheel.allowedTouchTypes = @[];
    [self addGestureRecognizer:wheel];

    if (@available(iOS 12.1, *)) {
        UIPencilInteraction *pencil = [UIPencilInteraction new];
        pencil.delegate = (id<UIPencilInteractionDelegate>)self;
        [self addInteraction:pencil];
    }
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
    CGPoint pt = [g locationInView:self];
    while (fabs(pending) >= 1.0) {
        CGFloat step = pending > 0 ? 1.0 : -1.0;
        [self dispatchMouse:22 point:pt wheel:step];
        pending -= step;
    }
}

// --- Pencil double-tap / squeeze ---

- (void)pencilDeselect {
    AoePencilOrderArmed = NO;
    AoeCommandArmedUntil = 0;
    static NSTimeInterval lastAt = 0;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - lastAt < 0.3) return;
    lastAt = now;
    // Escape with nothing selected would open the game menu.
    if (!AoeMaybeSelected && !AoeMenuOpen) return;
    AoeMaybeSelected = NO;
    AoeMenuOpen = NO;
    AoeTapHotkey((AoeHotkey){53, 0x1B, 0});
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
        UIPencilInteraction.preferredSqueezeAction != UIPencilPreferredActionIgnore) [self pencilDeselect];
}

// --- Sending to the game ---

- (void)touchMouse:(NSUInteger)type at:(CGPoint)windowPoint {
    [self dispatchMouse:type point:[self convertPoint:windowPoint fromView:self.window] wheel:0];
}

- (BOOL)pointInHUD:(CGPoint)windowPoint {
    CGPoint p = [self convertPoint:windowPoint fromView:self.window];
    CGFloat h = self.bounds.size.height;
    return p.y < h * 0.05 || p.y > h * 0.82;
}

- (void)clickAt:(CGPoint)pt secondary:(BOOL)secondary {
    if (AoeMapPan.pressed) {        // momentum still holds the right button: click once it is up
        AoePanCatch(&AoeMapPan);
        AoeMapPan.tracking = NO;
        __weak AoeGameViewHost *ws = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 16 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            [ws clickAt:pt secondary:secondary];
        });
        return;
    }
    AoeFlushPendingUp();
    NSTimeInterval now = CACurrentMediaTime();
    BOOL again = !secondary && T.clickCount > 0 && now - T.clickAt <= AoeDoubleTapWindow &&
                 hypot(pt.x - T.clickPoint.x, pt.y - T.clickPoint.y) < AoeDoubleTapRadius;
    if (again) pt = T.clickPoint;   // fingers land a little off; the game wants the same unit
    NSInteger clicks = again ? T.clickCount + 1 : 1;
    T.clickCount = secondary ? 0 : clicks;
    T.clickAt = now;
    T.clickPoint = pt;

    self.activeClickCount = clicks;
    [self touchMouse:5 at:pt];
    [self touchMouse:secondary ? 3 : 1 at:pt];
    dispatch_block_t up = ^{
        self.activeClickCount = clicks;
        [self touchMouse:secondary ? 4 : 2 at:pt];
    };
    AoePendingUp = up;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(AoeClickHold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (AoePendingUp == up) AoeFlushPendingUp();
    });

    if (secondary) {
        AoeMenuOpen = NO;
        [AoeTouchHUD.shared orderIssued];
    } else {
        AoeMaybeSelected = YES;
    }
    AoeCommandArmedUntil = 0;
    AoeRipple(self.window, pt, secondary ? AoeFeedbackOrder : AoeFeedbackSelect);
    if (secondary) AoeHaptic(self, [self convertPoint:pt fromView:self.window], UIImpactFeedbackStyleLight);
}

- (BOOL)tapIsOrder {
    AoeTapInput in = {
        .cursor = (AoeCursorKind)AoeCurrentCursorKind(),
        .smartTap = AoeSmartTapOn(),
        .commandPending = AoeCommandPending(),
        .orderHeld = AoeOrderActive(),
        .pencilArmed = T.pencil && AoePencilOrderArmed,
    };
    BOOL order = AoeTapIsOrder(in);
    AoeLogTap([NSString stringWithFormat:@"cursor=%@ pencil=%d cmd=%d held=%d order=%d",
               AoeCurrentCursorName(), T.pencil, in.commandPending, in.orderHeld, order]);
    return order;
}

- (void)performTapAt:(CGPoint)pt inverted:(BOOL)inverted {
    BOOL order = [self tapIsOrder];
    if (inverted) order = !order;
    if (T.pencil) AoePencilOrderArmed = YES;       // after a selection the next Pencil taps are orders
    else if (!order) AoePencilOrderArmed = NO;
    [self clickAt:pt secondary:order];
}

// --- One contact ---

- (void)beginContact:(UITouch *)touch {
    CGPoint pt = [touch locationInView:self.window];
    AoeFlushPendingUp();
    AoePrimary = touch;
    T.generation++;
    T.start = T.last = pt;
    T.startedAt = CACurrentMediaTime();
    T.pencil = touch.type == UITouchTypePencil;
    T.moved = NO;
    self.activeClickCount = 1;
    if (AoeMapPan.pressed) AoePanCatch(&AoeMapPan);

    if (!AoeMatchActive() || [self pointInHUD:pt]) {
        T.secondary = AoeMatchActive() && AoeOrderActive();     // e.g. send units via the minimap
        self.activeClickCount = MAX((NSInteger)touch.tapCount, 1);
        [self beginPress];
        return;
    }
    T.state = AoeTouchPending;
    if (!AoeMapPan.pressed) [self touchMouse:5 at:pt];          // hover: the game picks its cursor now
    NSUInteger gen = T.generation;
    __weak AoeGameViewHost *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(AoeHoldDelay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (T.generation == gen && T.state == AoeTouchPending && !T.moved) [ws holdFired];
    });
}

- (void)beginPress {
    if (![self finishPan]) {
        T.state = AoeTouchWaiting;
        [self retry:AoeTouchWaiting selector:@selector(beginPress)];
        return;
    }
    T.state = AoeTouchPress;
    [self touchMouse:5 at:T.start];
    [self touchMouse:T.secondary ? 3 : 1 at:T.start];
    if (!CGPointEqualToPoint(T.start, T.last)) [self touchMouse:T.secondary ? 7 : 6 at:T.last];
}

// Try again next frame if the same contact is still in the same state.
- (void)retry:(AoeTouchState)state selector:(SEL)sel {
    NSUInteger gen = T.generation;
    __weak AoeGameViewHost *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        AoeGameViewHost *s = ws;
        if (s && T.generation == gen && T.state == state) ((void (*)(id, SEL))objc_msgSend)(s, sel);
    });
}

- (void)holdFired {
    BOOL targeting = AoeCurrentCursorKind() == AoeCursorTargeting;
    if (targeting || AoeCommandPending()) {
        T.state = AoeTouchAim;
        AoeRipple(self.window, T.last, AoeFeedbackAim);
        return;
    }
    T.state = AoeTouchConsumed;
    [self performTapAt:T.start inverted:YES];
    AoeHaptic(self, [self convertPoint:T.start fromView:self.window], UIImpactFeedbackStyleMedium);
}

- (void)beginBox {
    if (![self finishPan]) { [self retry:AoeTouchPending selector:@selector(beginBox)]; return; }
    T.state = AoeTouchBox;
    self.activeClickCount = 1;
    T.clickCount = 0;
    [self touchMouse:5 at:T.start];
    [self touchMouse:1 at:T.start];
    [self touchMouse:6 at:T.last];
}

- (void)moveContact:(UITouch *)touch {
    CGPoint pt = [touch locationInView:self.window];
    T.last = pt;
    CGFloat dist = hypot(pt.x - T.start.x, pt.y - T.start.y);
    switch (T.state) {
        case AoeTouchPending: {
            if (dist < (T.pencil ? AoePencilSlop : AoeFingerSlop)) return;
            // Two fingers rarely land in the same frame; give the second one a moment.
            NSTimeInterval left = AoeBoxGrace - (CACurrentMediaTime() - T.startedAt);
            if (T.moved) return;        // box start already scheduled
            T.moved = YES;
            if (T.pencil || left <= 0 || dist >= 28) { [self beginBox]; return; }
            NSUInteger gen = T.generation;
            __weak AoeGameViewHost *ws = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (T.generation == gen && T.state == AoeTouchPending) [ws beginBox];
            });
            return;
        }
        case AoeTouchPress: [self touchMouse:T.secondary ? 7 : 6 at:pt]; return;
        case AoeTouchBox:   [self touchMouse:6 at:pt]; return;
        case AoeTouchAim:
            if (dist >= 6) T.moved = YES;
            [self touchMouse:5 at:pt];
            return;
        default: return;
    }
}

- (void)endContact:(UITouch *)touch cancelled:(BOOL)cancelled {
    CGPoint pt = [touch locationInView:self.window];
    AoeTouchState was = T.state;
    T.state = AoeTouchIdle;
    AoePrimary = nil;
    switch (was) {
        case AoeTouchPress:
            [self touchMouse:T.secondary ? 7 : 6 at:pt];
            [self touchMouse:T.secondary ? 4 : 2 at:pt];
            if (T.secondary) [AoeTouchHUD.shared orderIssued];
            // The command buttons sit bottom left; the next hold-and-slide may be placing a building.
            if (AoeMatchActive() && !T.secondary && pt.y > self.window.bounds.size.height * 0.82) {
                if (pt.x < self.window.bounds.size.width * 0.25) AoeArmCommand(8, NO);
            }
            return;
        case AoeTouchBox:
            [self touchMouse:6 at:pt];
            [self touchMouse:2 at:pt];
            AoeMenuOpen = NO;
            AoeMaybeSelected = YES;
            AoePencilOrderArmed = T.pencil;
            AoeCommandArmedUntil = 0;
            return;
        case AoeTouchAim: {
            if (cancelled) return;
            // Slid or a command is waiting: confirm. Held still after a plain HUD tap: it was an order.
            BOOL confirm = T.moved || AoeCommandNeedsTarget() || AoeCurrentCursorKind() == AoeCursorTargeting;
            if (!confirm) AoeCommandArmedUntil = 0;
            [self clickAt:pt secondary:!confirm && ![self tapIsOrder]];
            return;
        }
        case AoeTouchWaiting:
            if (!cancelled) [self clickAt:pt secondary:T.secondary];
            return;
        case AoeTouchPending: {
            if (cancelled) return;
            // Let the game show its cursor for this spot before deciding (very quick taps only).
            NSTimeInterval wait = AoeHoverSettle - (CACurrentMediaTime() - T.startedAt);
            CGPoint start = T.start;
            if (wait <= 0) { [self performTapAt:start inverted:NO]; return; }
            NSUInteger gen = T.generation;
            __weak AoeGameViewHost *ws = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (T.generation == gen) [ws performTapAt:start inverted:NO];
            });
            return;
        }
        default: return;
    }
}

// --- Two or more fingers ---

- (void)measureContacts:(CGPoint *)centroid spread:(CGFloat *)spread {
    CGPoint c = CGPointZero;
    for (UITouch *t in AoeContacts) {
        CGPoint p = [t locationInView:self.window];
        c.x += p.x; c.y += p.y;
    }
    NSUInteger n = MAX(AoeContacts.count, 1u);
    c.x /= n; c.y /= n;
    CGFloat s = 0;
    for (UITouch *t in AoeContacts) {
        CGPoint p = [t locationInView:self.window];
        s += hypot(p.x - c.x, p.y - c.y);
    }
    *centroid = c;
    *spread = MAX(s / n * 2, 1);
}

- (void)beginNav {
    CGPoint c; CGFloat s;
    CGPoint first = T.start;
    BOOL staggered = AoePrimary && CACurrentMediaTime() - T.startedAt > 0.08;
    [self measureContacts:&c spread:&s];
    T.generation++;
    T.state = AoeTouchNav;
    T.nav = AoeNavUndecided;
    T.navStart = T.navPrev = c;
    T.tapPoint = staggered ? first : c;    // a deliberately placed first finger marks the spot
    T.spreadStart = T.spreadPrev = s;
    T.notches = 0;
    T.navFingers = AoeContacts.count;
    T.navMoved = NO;
    T.fingerVelocity = CGPointZero;
    T.navAt = T.navTick = CACurrentMediaTime();
    AoePrimary = nil;
}

- (void)rebaseNav {     // a finger was added or removed mid-gesture: no jump
    CGPoint c; CGFloat s;
    [self measureContacts:&c spread:&s];
    T.navStart = T.navPrev = c;
    T.spreadStart = T.spreadPrev = s;
    T.navTick = CACurrentMediaTime();
}

- (void)moveNav {
    if (AoeContacts.count < 2) return;
    CGPoint c; CGFloat s;
    [self measureContacts:&c spread:&s];
    CGFloat travel = hypot(c.x - T.navStart.x, c.y - T.navStart.y);
    CGFloat pinch = fabs(s - T.spreadStart);
    if (T.nav == AoeNavUndecided) {
        if (AoeContacts.count >= 3 ? travel < 6 : MAX(travel, pinch * 0.7) < 8) return;
        T.navMoved = YES;
        T.nav = (AoeContacts.count == 2 && pinch * 0.7 > travel) ? AoeNavZoom : AoeNavPan;
        T.navPrev = c;
        T.spreadPrev = s;
        if (T.nav == AoeNavPan) [self beginPan];
    } else if (AoeContacts.count == 2) {
        // Change of mind without lifting.
        if (T.nav == AoeNavPan && pinch > 60 && pinch > travel * 1.5) {
            [self liftPan:CGPointZero];
            T.nav = AoeNavZoom;
            [self rebaseNav];
            return;
        }
        if (T.nav == AoeNavZoom && travel > 60 && travel > pinch * 1.5) {
            T.nav = AoeNavPan;
            [self rebaseNav];
            [self beginPan];
            return;
        }
    }
    if (T.nav == AoeNavPan) {
        NSTimeInterval now = CACurrentMediaTime(), dt = now - T.navTick;
        CGFloat g = AoePanGain();
        CGPoint d = CGPointMake((c.x - T.navPrev.x) * g, (c.y - T.navPrev.y) * g);
        AoePanDrag(&AoeMapPan, d.x, d.y);
        if (dt > 0.001) {
            CGFloat k = 1 - exp(-dt / 0.035);
            T.fingerVelocity.x += (d.x / dt - T.fingerVelocity.x) * k;
            T.fingerVelocity.y += (d.y / dt - T.fingerVelocity.y) * k;
            T.navTick = now;
        }
        T.navPrev = c;
    } else if (T.nav == AoeNavZoom && AoeMapPan.pressed) {
        T.spreadPrev = s;       // the pan is still letting go
    } else if (T.nav == AoeNavZoom) {
        T.notches += AoeZoomNotches(AoeZoomEstimate, s / T.spreadPrev);
        T.spreadPrev = s;
        CGPoint local = [self convertPoint:c fromView:self.window];
        while (fabs(T.notches) >= 1) {
            CGFloat step = T.notches > 0 ? 1 : -1;
            [self dispatchMouse:22 point:local wheel:step];
            T.notches -= step;
            AoeZoomEstimate = MIN(MAX(AoeZoomEstimate + step * AOE_ZOOM_STEP, 0.5), 2.0);
        }
    }
}

- (void)endNav:(BOOL)cancelled {
    T.state = AoeTouchIdle;
    if (T.nav == AoeNavPan) {
        // A finger that rested before lifting throws nothing.
        BOOL resting = CACurrentMediaTime() - T.navTick > 0.06;
        [self liftPan:(cancelled || resting) ? CGPointZero : T.fingerVelocity];
        return;
    }
    if (cancelled || T.navMoved || T.navFingers != 2 || !AoeMatchActive() ||
        CACurrentMediaTime() - T.navAt > AoeTwoFingerTapMax) return;
    T.pencil = NO;
    [self clickAt:T.tapPoint secondary:YES];
}

// --- Map pan ---

- (void)beginPan {
    if (AoeMapPan.pressed) {        // grabbed again during momentum: keep scrolling
        AoePanCatch(&AoeMapPan);
        AoeMapPan.tracking = YES;
        return;
    }
    AoeFlushPendingUp();
    AoeMenuOpen = NO;
    CGRect b = self.bounds;
    AoePanAnchor = CGPointMake(CGRectGetMidX(b), CGRectGetHeight(b) * 0.43);
    AoeUIKitSetPointerOwned(YES);
    self.activeClickCount = 1;
    [self dispatchMouse:5 point:AoePanAnchor wheel:0];
    [self dispatchMouse:3 point:AoePanAnchor wheel:0];
    AoePanPress(&AoeMapPan, CACurrentMediaTime());
    AoePanLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(panTick:)];
    if (@available(iOS 15.0, *)) AoePanLink.preferredFrameRateRange = CAFrameRateRangeMake(80, 120, 120);
    [AoePanLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)liftPan:(CGPoint)velocity {
    if (AoeMapPan.pressed) AoePanLift(&AoeMapPan, (AoeVec){velocity.x, velocity.y});
}

- (void)panTick:(CADisplayLink *)link {
    (void)link;
    CGSize sz = self.bounds.size;
    double stretch = 16.0 / 9.0;    // for every view at most as wide as 16:9
    AoeVec off;
    // The game blanks its cursor the moment drag scrolling really starts.
    static BOOL blankSeen;
    BOOL blank = AoeCurrentCursorKind() == AoeCursorBlank;
    if (blank) blankSeen = YES;
    // Without that signal, assume only a selection makes the game wait.
    BOOL scrolling = blank || (!blankSeen && !AoeMaybeSelected);
    if (!AoeMapPan.live && scrolling) {
        AoeLogTap([NSString stringWithFormat:@"pan live after %.0f ms blank=%d cursor=%@",
                   (CACurrentMediaTime() - AoeMapPan.pressedAt) * 1000, blank, AoeCurrentCursorName()]);
    }
    if (AoePanStep(&AoeMapPan, CACurrentMediaTime(), scrolling, sz.width, stretch, &off)) {
        [self dispatchMouse:7 point:CGPointMake(AoePanAnchor.x + off.x, AoePanAnchor.y + off.y) wheel:0];
        return;
    }
    [self releasePan];
}

- (void)releasePan {
    if (!AoeMapPan.pressed) return;
    AoeMapPan.pressed = NO;
    [AoePanLink invalidate];
    AoePanLink = nil;
    [self dispatchMouse:7 point:AoePanAnchor wheel:0];
    [self dispatchMouse:4 point:AoePanAnchor wheel:0];
    AoeUIKitSetPointerOwned(NO);
    if (T.state == AoeTouchPending) [self touchMouse:5 at:T.start];     // now the game can hover
}

// Ends a pan so another press can go out. NO while the game would still read the release as an
// order at the anchor.
- (BOOL)finishPan {
    if (!AoeMapPan.pressed) return YES;
    AoePanCatch(&AoeMapPan);
    AoeMapPan.tracking = NO;
    if (CACurrentMediaTime() - AoeMapPan.pressedAt < AOE_SCROLL_GATE) return NO;
    [self releasePan];
    return YES;
}

// --- UIKit entry points (direct touch and Pencil only) ---

- (void)directTouchesBegan:(NSSet<UITouch *> *)touches {
    BOOL pencilActive = AoePrimary && T.pencil && T.state != AoeTouchIdle;
    for (UITouch *t in touches) {
        if (t.type == UITouchTypePencil) {
            // The tip always wins over a resting hand.
            if (T.state == AoeTouchNav) [self endNav:YES];
            else if (AoePrimary) [self endContact:AoePrimary cancelled:YES];
            [AoeContacts removeAllObjects];
            [self beginContact:t];
            return;
        }
        if (pencilActive) continue;
        [AoeContacts addObject:t];
    }
    if (pencilActive || !AoeContacts.count) return;
    switch (T.state) {
        case AoeTouchIdle:
            if (AoeContacts.count >= 2 && AoeMatchActive()) { AoePrimary = nil; [self beginNav]; }
            else [self beginContact:AoeContacts.firstObject];
            break;
        case AoeTouchPending:
            if (AoeContacts.count >= 2) [self beginNav];
            break;
        case AoeTouchNav:
            T.navFingers = MAX(T.navFingers, AoeContacts.count);
            [self rebaseNav];
            break;
        default: break;     // extra fingers during a box, press or aim are ignored
    }
}

- (void)directTouchesMoved:(NSSet<UITouch *> *)touches {
    if (T.state == AoeTouchNav) { [self moveNav]; return; }
    UITouch *p = AoePrimary;
    if (p && [touches containsObject:p]) [self moveContact:p];
}

- (void)directTouchesEnded:(NSSet<UITouch *> *)touches cancelled:(BOOL)cancelled {
    UITouch *p = AoePrimary;
    BOOL primaryUp = p && [touches containsObject:p];
    for (UITouch *t in touches) [AoeContacts removeObjectIdenticalTo:t];
    if (T.state == AoeTouchNav) {
        if (AoeContacts.count == 0) [self endNav:cancelled];
        else if (AoeContacts.count == 1 && T.nav == AoeNavPan && AoeMapPan.tracking) {
            // Throw on the first lifted finger; the second one only trails behind.
            BOOL resting = CACurrentMediaTime() - T.navTick > 0.06;
            [self liftPan:resting ? CGPointZero : T.fingerVelocity];
            T.nav = AoeNavZoom;     // nothing left to do until all fingers are up
        } else [self rebaseNav];
        return;
    }
    if (primaryUp) [self endContact:p cancelled:cancelled];
    if (T.state == AoeTouchConsumed && !AoeContacts.count) T.state = AoeTouchIdle;
}

// A hardware pointer press or leaving the app ends whatever the fingers were doing.
- (void)abortDirectTouch {
    AoeFlushPendingUp();
    if (T.state == AoeTouchPress || T.state == AoeTouchBox) {
        UITouch *p = AoePrimary;
        if (p) [self endContact:p cancelled:YES];
    }
    T.generation++;
    T.state = AoeTouchIdle;
    AoePrimary = nil;
    [AoeContacts removeAllObjects];
    [self finishPan];
}

@end
