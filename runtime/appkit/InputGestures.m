// Direct touch and Apple Pencil for AoeGameViewHost. Included by WindowViewHost.m. Hardware
// pointers never enter this file, except to end what the fingers were doing.
//
//   Map      finger: tap = select or order, drag = move the map, hold = order, hold + drag = box
//            two fingers: move + zoom, tap = cancel or deselect
//            Pencil: tap = select or order, drag = box, hover = the game lights up what is there
//   Placing  drag moves the building, lift places it; walls are drawn from start to end
//   Panels   touch highlights, lift presses, resting shows the game's tooltip without pressing
//   Menus    tap presses, drag moves the list or slider under the finger
//
// This file only works out what the fingers mean and passes that on with AoeBridgeAct; the game's
// own functions do the rest (GameBridgeCore.h, GameBridgeMenus.h). There is no pointer. Only while
// a building is being placed the game is told a position, because it draws the building there.
//
// Without the bridge, and in the scenario editor, TouchFallback.m imitates a mouse instead.
// All points are in window coordinates.

typedef NS_ENUM(NSInteger, AoeTouchState) {
    AoeTouchIdle,
    AoeTouchPending,    // one contact on the map, meaning still open
    AoeTouchHeld,       // it rested: lift orders, slide draws a box
    AoeTouchMap,        // fingers hold the map
    AoeTouchBox,        // drawing a selection box or a line of walls
    AoeTouchGhost,      // sliding a building or a target; lift confirms
    AoeTouchInterface,  // on a panel or a menu
    AoeTouchDone,       // finished, waiting for all contacts to lift
    // Without the bridge:
    AoeTouchPanel,      // on the game's HUD
    AoeTouchMenu,       // on a menu, meaning still open
    AoeTouchScroll,     // scrolling a list
    AoeTouchPress       // left button is down: minimap, sliders
};

static const NSTimeInterval AoeHoldDelay = 0.28, AoePeekDelay = 0.5;
static const NSTimeInterval AoeSecondFingerGrace = 0.045;
static const NSTimeInterval AoeTwoFingerTapMax = 0.35, AoeDoubleTapWindow = 0.35;
static const CGFloat AoeFingerSlop = 9, AoePencilSlop = 5, AoeDoubleTapRadius = 24;
static const CGFloat AoePinchSlop = 12;
static NSString *const AoeMenuTapped = @"AoeMenuTapped";
static const double AoeGlideCatch = 80;                 // px/s; slower than this a touch is a tap

static struct {
    AoeTouchState state;
    AoeZone zone;
    BOOL direct;                    // this touch goes to the game itself
    BOOL pencil, moved, peek;
    NSUInteger generation;          // invalidates timers of earlier touches
    CGPoint start, last;
    NSTimeInterval startedAt;
    // Fingers on the map
    CGPoint mapStart, mapPrev;
    CGFloat spread;
    NSUInteger mapFingers;
    BOOL mapMoved, zooming;
    NSTimeInterval mapAt, thrownAt;
    AoeVec thrown;
    // Double tap
    CGPoint clickPoint;
    NSTimeInterval clickAt;
    NSInteger clickCount;
} T;

static NSMutableArray<UITouch *> *AoeContacts;
static BOOL AoePencilOver;          // hovering
static __weak UITouch *AoePrimary;
static AoeCamInput AoeCamera;
static AoeTrail AoeFingerTrail;

static void AoeAfter(NSTimeInterval s, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

@interface AoeGameViewHost (Shared)
- (AoeVec)fraction:(CGPoint)windowPoint;
- (BOOL)pointInHUD:(CGPoint)windowPoint;
- (BOOL)pointInMinimap:(CGPoint)windowPoint;
- (void)after:(NSTimeInterval)delay ifStill:(AoeTouchState)state run:(void (^)(AoeGameViewHost *))block;
@end

#include "TouchFallback.m"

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

    UIHoverGestureRecognizer *hover = [[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(handlePencilHover:)];
    hover.allowedTouchTypes = @[@(UITouchTypePencil)];
    hover.cancelsTouchesInView = NO;
    [self addGestureRecognizer:hover];

    if (@available(iOS 12.1, *)) {
        UIPencilInteraction *pencil = [UIPencilInteraction new];
        pencil.delegate = (id<UIPencilInteractionDelegate>)self;
        [self addInteraction:pencil];
    }
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(abortDirectTouch) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(gameStateChanged) name:AoeGameStateDidChange object:nil];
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

- (void)pencilInteractionDidTap:(UIPencilInteraction *)interaction API_AVAILABLE(ios(12.1)) {
    (void)interaction;
    if (UIPencilInteraction.preferredTapAction != UIPencilPreferredActionIgnore) AoeCancelOrDeselect();
}
- (void)pencilInteraction:(UIPencilInteraction *)interaction didReceiveTap:(UIPencilInteractionTap *)tap API_AVAILABLE(ios(17.5)) {
    (void)interaction; (void)tap;
    if (UIPencilInteraction.preferredTapAction != UIPencilPreferredActionIgnore) AoeCancelOrDeselect();
}
- (void)pencilInteraction:(UIPencilInteraction *)interaction didReceiveSqueeze:(UIPencilInteractionSqueeze *)sq API_AVAILABLE(ios(17.5)) {
    (void)interaction;
    if (sq.phase != UIPencilInteractionPhaseEnded || !self.window) return;
    if (UIPencilInteraction.preferredSqueezeAction == UIPencilPreferredActionIgnore) return;
    CGPoint at = sq.hoverPose ? [self convertPoint:sq.hoverPose.location toView:self.window] : T.last;
    [AoeTouchHUD.shared togglePaletteAt:at inWindow:self.window];
}

// --- Where a touch lands ---

- (AoeVec)fraction:(CGPoint)windowPoint {
    CGPoint p = [self convertPoint:windowPoint fromView:self.window];
    CGSize s = self.bounds.size;
    return (AoeVec){ s.width > 0 ? p.x / s.width : 0, s.height > 0 ? p.y / s.height : 0 };
}

- (BOOL)pointInHUD:(CGPoint)windowPoint {
    AoeVec f = [self fraction:windowPoint];
    if (AoeBridgeActive()) {
        AoeGameState s = AoeBridgeState();
        double x = f.x * s.w, y = f.y * s.h;
        for (int i = 0; i < s.areas; i++) {
            AoeIntRect r = s.area[i];
            if (x >= r.left && x < r.right && y >= r.top && y < r.bottom) return YES;
        }
        if (s.areas) return NO;
    }
    return f.y < 0.05 || f.y > 0.82;
}

// The minimap jumps on touch-down and follows the finger, like a slider.
- (BOOL)pointInMinimap:(CGPoint)windowPoint {
    AoeVec f = [self fraction:windowPoint];
    AoeGameState s = AoeBridgeState();
    if (!AoeBridgeActive() || s.unit <= 0) return f.x > 0.74 && f.y > 0.72;
    return f.x * s.w > s.w - 860 * s.unit && f.y * s.h > s.h - 413 * s.unit;    // mappanel.json
}

// --- Telling the game ---

- (void)tell:(AoeActKind)kind at:(CGPoint)pt count:(NSInteger)count {
    AoeBridgeAct(kind, [self fraction:pt], (int)count, AoeVirtualModifiers ? AoeShift : 0);
}

// The game draws a building that is being placed where the pointer is.
- (void)placeAt:(CGPoint)pt {
    if (self.window) AoeUIKitSetPointerPosition([self.window convertPoint:pt toCoordinateSpace:self.window.screen.coordinateSpace]);
}

static BOOL AoePlacing(void) {
    if (!AoeInMatch() || AoeInMenu()) return NO;
    AoeGameMode m = AoeCurrentMode();
    return m == AoeModePlace || m == AoeModePlaceLine;
}

// A tap on the map; twice in the same place for all units of that kind.
- (void)tapAt:(CGPoint)pt {
    NSTimeInterval now = CACurrentMediaTime();
    BOOL again = T.clickCount == 1 && now - T.clickAt <= AoeDoubleTapWindow &&
                 hypot(pt.x - T.clickPoint.x, pt.y - T.clickPoint.y) < AoeDoubleTapRadius;
    if (again) pt = T.clickPoint;       // fingers land a little off; the game wants the same unit
    T.clickCount = again ? 2 : 1;
    T.clickAt = now;
    T.clickPoint = pt;
    if (T.direct) [self tell:AoeActTap at:pt count:T.clickCount];
    else [self clickAt:pt secondary:NO count:T.clickCount];
    AoeRipple(self.window, pt, AoeFeedbackSelect);
}

- (void)orderAt:(CGPoint)pt {
    T.clickCount = 0;
    if (T.direct) [self tell:AoeActOrder at:pt count:1];
    else [self clickAt:pt secondary:YES count:1];
    AoeRipple(self.window, pt, AoeFeedbackOrder);
}

// --- One contact ---

- (void)beginContact:(UITouch *)touch {
    CGPoint pt = [touch locationInView:self.window];
    AoePrimary = touch;
    T.generation++;
    T.start = T.last = pt;
    T.startedAt = CACurrentMediaTime();
    T.pencil = touch.type == UITouchTypePencil;
    T.moved = T.peek = NO;
    T.direct = AoeBridgeDirect();
    [AoeTouchHUD.shared hidePalette];
    if (!T.direct) [self fallbackBegin];
    else if (!AoePlacing()) AoeUIKitParkPointer();

    if (!AoeInMatch() || AoeInMenu()) {
        if (T.direct) [self beginInterface:AoeZoneMenu];
        else [self beginMenu:touch];
        return;
    }
    if ([self pointInHUD:pt]) {
        if (T.direct) [self beginInterface:[self pointInMinimap:pt] ? AoeZoneMinimap : AoeZonePanel];
        else [self beginPanel];
        return;
    }

    double glide = AoeBridgeActive() ? AoeBridgeState().glide : [self fallbackGlide];
    if (glide > AoeGlideCatch && !T.pencil) { [self holdMap]; return; }     // stops the map, no tap
    if (glide > 0) [self letMapRest];

    if (T.direct && AoePlacing()) [self placeAt:pt];
    if (AoeCurrentMode() == AoeModePlace || (T.pencil && AoeCurrentMode() == AoeModeTarget)) {
        T.state = AoeTouchGhost;
        return;
    }
    T.state = AoeTouchPending;
    if (!T.direct) [self fallbackHover:pt];
    if (AoeCurrentMode() != AoeModeNormal) return;
    [self after:AoeHoldDelay ifStill:AoeTouchPending run:^(AoeGameViewHost *s) {
        T.state = AoeTouchHeld;
        AoeRipple(s.window, T.last, AoeFeedbackAim);
        AoeHaptic(s, [s convertPoint:T.last fromView:s.window], UIImpactFeedbackStyleMedium);
    }];
}

// Panels and menus: the game's own interface decides, the finger is passed on (GameBridgeMenus.h).
- (void)beginInterface:(AoeZone)zone {
    T.state = AoeTouchInterface;
    T.zone = zone;
    [self tell:AoeActTouch at:T.start count:zone];
    if (zone != AoeZonePanel) return;
    NSUInteger gen = T.generation;
    AoeAfter(AoePeekDelay, ^{ if (T.generation == gen && T.state == AoeTouchInterface) T.peek = YES; });
}

- (void)endInterface:(CGPoint)pt cancelled:(BOOL)cancelled {
    // Resting on a button reads its tooltip; sliding off it cancels, like everywhere on iPad.
    if (T.zone == AoeZonePanel && (T.peek || ![self pointInHUD:pt])) cancelled = YES;
    [self tell:cancelled ? AoeActLetGo : AoeActRelease at:pt count:0];
    if (T.zone == AoeZoneMenu && !cancelled && !T.moved)
        AoeAfter(0.15, ^{ [NSNotificationCenter.defaultCenter postNotificationName:AoeMenuTapped object:nil]; });
}

- (void)after:(NSTimeInterval)delay ifStill:(AoeTouchState)state run:(void (^)(AoeGameViewHost *))block {
    NSUInteger gen = T.generation;
    __weak AoeGameViewHost *ws = self;
    AoeAfter(delay, ^{
        AoeGameViewHost *s = ws;
        if (s && T.generation == gen && T.state == state && !T.moved) block(s);
    });
}

// The game's own box is a hairline that a finger hides. This one lies over it, right under the finger.
static CAShapeLayer *AoeBox;
- (void)showBox:(CGPoint)pt {
    if (!AoeBox) return;
    CGRect r = CGRectStandardize(CGRectMake(T.start.x, T.start.y, pt.x - T.start.x, pt.y - T.start.y));
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    AoeBox.path = [UIBezierPath bezierPathWithRoundedRect:r cornerRadius:MIN(4, MIN(r.size.width, r.size.height) / 2)].CGPath;
    [CATransaction commit];
}

static void AoeHideBox(void) {
    CAShapeLayer *box = AoeBox;
    if (!box) return;
    AoeBox = nil;
    [CATransaction begin];
    [CATransaction setAnimationDuration:0.14];
    [CATransaction setCompletionBlock:^{ [box removeFromSuperlayer]; }];
    box.opacity = 0;
    [CATransaction commit];
}

- (void)beginBox {
    T.state = AoeTouchBox;
    T.clickCount = 0;
    AoeHideBox();
    if (AoeCurrentMode() == AoeModeNormal && self.window) {
        UIView *ground = self;
        while (ground.superview && ground.superview != self.window) ground = ground.superview;
        AoeBox = [CAShapeLayer layer];
        AoeBox.fillColor = [UIColor colorWithRed:1 green:0.93 blue:0.76 alpha:0.14].CGColor;
        AoeBox.strokeColor = [UIColor colorWithRed:1 green:0.93 blue:0.76 alpha:0.95].CGColor;
        AoeBox.lineWidth = 2;
        [self.window.layer insertSublayer:AoeBox above:ground.layer];
        [self showBox:T.last];
    }
    if (!T.direct) { [self fallbackBeginBox]; return; }
    [self tell:AoeCurrentMode() == AoeModePlaceLine ? AoeActPress : AoeActBox at:T.start count:0];
    [self dragTo:T.last];
}

- (void)dragTo:(CGPoint)pt {
    if (AoePlacing()) [self placeAt:pt];
    [self tell:AoeActDrag at:pt count:0];
}

- (void)moveContact:(UITouch *)touch {
    CGPoint pt = [touch locationInView:self.window];
    CGFloat dy = pt.y - T.last.y;
    T.last = pt;
    if (T.state == AoeTouchBox) [self showBox:pt];
    CGFloat dist = hypot(pt.x - T.start.x, pt.y - T.start.y);
    BOOL slid = dist >= (T.pencil ? AoePencilSlop : AoeFingerSlop);
    if (!T.direct && [self fallbackMoveTo:pt by:dy slid:slid]) return;
    switch (T.state) {
        case AoeTouchPending: {
            if (!slid || T.moved) return;
            T.moved = YES;
            BOOL box = T.pencil || AoeCurrentMode() == AoeModePlaceLine || (AoeDragSelects() && AoeCurrentMode() == AoeModeNormal);
            if (!box) { [self holdMap]; return; }
            // Two fingers rarely land in the same frame; give the second one a moment.
            NSTimeInterval left = T.pencil ? 0 : AoeSecondFingerGrace - (CACurrentMediaTime() - T.startedAt);
            if (left <= 0) { [self beginBox]; return; }
            NSUInteger gen = T.generation;
            __weak AoeGameViewHost *ws = self;
            AoeAfter(left, ^{ if (T.generation == gen && T.state == AoeTouchPending) [ws beginBox]; });
            return;
        }
        case AoeTouchHeld: if (slid) [self beginBox]; return;
        case AoeTouchBox: [self dragTo:pt]; return;
        case AoeTouchGhost: if (AoePlacing()) [self placeAt:pt]; return;
        case AoeTouchInterface:
            if (slid) T.moved = YES;
            if (T.moved || T.zone != AoeZoneMenu) [self tell:AoeActSlide at:pt count:0];
            return;
        default: return;
    }
}

- (void)endContact:(UITouch *)touch cancelled:(BOOL)cancelled {
    CGPoint pt = [touch locationInView:self.window];
    AoeTouchState was = T.state;
    T.state = AoeTouchIdle;
    AoePrimary = nil;
    AoeHideBox();
    if (!T.direct && [self fallbackEnd:was at:pt touch:touch cancelled:cancelled]) return;
    switch (was) {
        case AoeTouchPending: if (!cancelled) [self tapAt:T.start]; return;
        case AoeTouchHeld: if (!cancelled) [self orderAt:T.start]; return;
        case AoeTouchBox: [self tell:cancelled ? AoeActAbort : AoeActLift at:pt count:0]; return;
        case AoeTouchGhost: if (!cancelled && ![self pointInHUD:pt]) [self tell:AoeActTap at:pt count:1]; return;
        case AoeTouchInterface: [self endInterface:pt cancelled:cancelled]; return;
        default: return;
    }
}

// --- Fingers on the map ---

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

// Takes hold of the map where the fingers are now. Also called when a finger joins or leaves, so
// the map never jumps.
- (void)holdMap {
    CGPoint c; CGFloat s;
    [self measureContacts:&c spread:&s];
    NSTimeInterval now = CACurrentMediaTime();
    T.generation++;
    if (T.state != AoeTouchMap) {
        T.state = AoeTouchMap;
        T.mapAt = now;
        T.mapMoved = T.moved;
        T.mapFingers = 0;
        T.thrownAt = 0;
        AoePrimary = nil;
    }
    T.mapFingers = MAX(T.mapFingers, AoeContacts.count);
    T.mapStart = T.mapPrev = c;
    T.spread = s;
    T.zooming = NO;
    AoeVec f = [self fraction:c];
    AoeFingerTrail.count = 0;
    AoeTrailAdd(&AoeFingerTrail, f, now);
    if (AoeBridgeActive()) {
        AoeCamera.grab++;
        AoeCamera.held = true;
        AoeCamera.at = f;
        AoeCamera.scale = 1;
        AoeBridgeCamera(AoeCamera);
    } else [self fallbackHoldMap];
}

- (void)moveMap {
    CGPoint c; CGFloat s;
    [self measureContacts:&c spread:&s];
    if (hypot(c.x - T.mapStart.x, c.y - T.mapStart.y) > 10) T.mapMoved = YES;
    // Zooming starts once the fingers really spread, from the size they have then.
    if (AoeContacts.count >= 2 && !T.zooming && fabs(s - T.spread) > AoePinchSlop) {
        T.zooming = T.mapMoved = YES;
        T.spread = s;
    }
    AoeVec f = [self fraction:c];
    AoeTrailAdd(&AoeFingerTrail, f, CACurrentMediaTime());
    if (AoeBridgeActive()) {
        AoeCamera.at = f;
        AoeCamera.scale = T.zooming ? s / T.spread : 1;
        AoeBridgeCamera(AoeCamera);
    } else [self fallbackMoveMap:c spread:s];
    T.mapPrev = c;
}

- (void)liftFromMap:(BOOL)cancelled {
    NSTimeInterval now = CACurrentMediaTime();
    AoeVec v = T.zooming ? (AoeVec){0, 0} : AoeTrailVelocity(&AoeFingerTrail, now);
    if (AoeContacts.count) {
        // Fingers rarely lift together: remember the throw in case the rest follows at once.
        T.thrown = v;
        T.thrownAt = now;
        [self holdMap];
        return;
    }
    if (now - T.thrownAt < 0.1) v = T.thrown;
    if (cancelled) v = (AoeVec){0, 0};
    T.state = AoeTouchIdle;
    if (AoeBridgeActive()) {
        AoeCamera.held = false;
        AoeCamera.lift++;
        AoeCamera.velocity = v;
        AoeBridgeCamera(AoeCamera);
    } else [self fallbackLiftMap:v];
    if (!cancelled && !T.mapMoved && T.mapFingers == 2 && now - T.mapAt < AoeTwoFingerTapMax) {
        AoeCancelOrDeselect();
        AoeRipple(self.window, T.mapStart, AoeFeedbackAim);
    }
}

// Stops momentum without taking hold.
- (void)letMapRest {
    AoeCamera.held = false;
    AoeCamera.lift++;
    AoeCamera.velocity = (AoeVec){0, 0};
    if (AoeBridgeActive()) AoeBridgeCamera(AoeCamera);
    else [self fallbackLiftMap:AoeCamera.velocity];
}

// --- UIKit entry points (direct touch and Pencil only) ---

- (void)directTouchesBegan:(NSSet<UITouch *> *)touches {
    BOOL pencilDown = T.pencil && AoePrimary && T.state != AoeTouchIdle && T.state != AoeTouchDone;
    for (UITouch *t in touches) {
        if (t.type == UITouchTypePencil) {
            // The tip always wins over a resting hand.
            [self abortDirectTouch];
            [AoeContacts addObject:t];
            [self beginContact:t];
            return;
        }
        if (!pencilDown) [AoeContacts addObject:t];
    }
    if (pencilDown || !AoeContacts.count) return;
    switch (T.state) {
        case AoeTouchIdle:
            if (AoeContacts.count >= 2 && AoeInMatch() && !AoeInMenu() && ![self pointInHUD:[AoeContacts.firstObject locationInView:self.window]]) {
                T.direct = AoeBridgeDirect();
                if (!T.direct) [self fallbackBegin];
                T.moved = NO;
                [self holdMap];
            } else [self beginContact:AoeContacts.firstObject];
            break;
        case AoeTouchPending: case AoeTouchHeld: case AoeTouchGhost:
            T.moved = NO;
            [self holdMap];
            break;
        case AoeTouchMap: [self holdMap]; break;
        default: break;     // extra fingers during a box or a press change nothing
    }
}

- (void)directTouchesMoved:(NSSet<UITouch *> *)touches {
    if (T.state == AoeTouchMap) {
        for (UITouch *t in touches) if ([AoeContacts containsObject:t]) { [self moveMap]; return; }
        return;
    }
    UITouch *p = AoePrimary;
    if (p && [touches containsObject:p]) [self moveContact:p];
}

- (void)directTouchesEnded:(NSSet<UITouch *> *)touches cancelled:(BOOL)cancelled {
    UITouch *p = AoePrimary;
    BOOL primaryUp = p && [touches containsObject:p];
    NSUInteger before = AoeContacts.count;
    for (UITouch *t in touches) [AoeContacts removeObjectIdenticalTo:t];
    if (T.state == AoeTouchMap) {
        if (AoeContacts.count != before) [self liftFromMap:cancelled];
        return;
    }
    if (primaryUp) {
        [self endContact:p cancelled:cancelled];
        if (AoeContacts.count) T.state = AoeTouchDone;
    }
    if (T.state == AoeTouchDone && !AoeContacts.count) T.state = AoeTouchIdle;
}

// A hardware pointer, the Pencil or leaving the app ends whatever the fingers were doing.
- (void)abortDirectTouch {
    AoeHideBox();
    if (!T.direct) [self fallbackAbort];
    else if (T.state == AoeTouchBox) [self tell:AoeActAbort at:T.last count:0];
    else if (T.state == AoeTouchInterface) [self tell:AoeActLetGo at:T.last count:0];
    if (T.state == AoeTouchMap) [self letMapRest];
    T.generation++;
    T.state = AoeTouchIdle;
    T.clickCount = 0;
    AoePrimary = nil;
    [AoeContacts removeAllObjects];
}

// Something the touch controls depend on has changed in the game.
- (void)gameStateChanged {
    [self refreshSideStripVisibility];
    static BOOL placed;
    BOOL placing = AoePlacing();
    if (placing != placed && !AoeHardwarePointerActive && AoeBridgeDirect()) {
        // A new building waits in the middle of the map until a finger or the Pencil takes it.
        CGRect b = self.bounds;
        if (!placing) AoeUIKitParkPointer();
        else if (!AoeContacts.count && !AoePencilOver)
            [self placeAt:[self convertPoint:CGPointMake(CGRectGetMidX(b), CGRectGetHeight(b) * 0.43) toView:self.window]];
    }
    placed = placing;
    if (AoeInMatch() && !AoeInMenu()) return;
    // A dialog opened or the match ended under the fingers.
    AoeHideBox();
    if (T.state == AoeTouchBox && T.direct) [self tell:AoeActAbort at:T.last count:0];
    else if (T.state == AoeTouchMap) [self letMapRest];
    else if (T.state != AoeTouchPending && T.state != AoeTouchHeld && T.state != AoeTouchGhost) return;
    T.generation++;
    T.state = AoeContacts.count ? AoeTouchDone : AoeTouchIdle;
    AoePrimary = nil;
}

// --- Pencil above the glass ---

// The game lights up what is under the tip, and a building being placed follows it.
- (void)handlePencilHover:(UIHoverGestureRecognizer *)g {
    static BOOL overInterface;
    BOOL over = g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged;
    if (over && !AoeHoverIsPencil(g)) return;
    if (!over && !AoePencilOver) return;
    AoePencilOver = over;
    // Held over the glass by the hand that is not touching, it must not disturb the fingers.
    if (AoeFingersBusy() || self.activeTouch || !self.window) return;
    CGPoint pt = [g locationInView:self.window];
    if (!AoeBridgeDirect()) {
        if (over) [self dispatchMouse:5 point:[g locationInView:self] wheel:0];
        return;
    }
    if (AoeHardwarePointerActive) AoeSetHardwareInputMode(NO);
    BOOL map = over && AoeInMatch() && !AoeInMenu() && ![self pointInHUD:pt];
    if (map) [self placeAt:pt];
    else if (!AoePlacing()) AoeUIKitParkPointer();
    if (over && !map) [self tell:AoeActHover at:pt count:0];
    else if (overInterface) [self tell:AoeActUnhover at:pt count:0];
    overInterface = over && !map;
}

@end
