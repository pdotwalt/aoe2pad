// Direct touch and Apple Pencil for AoeGameViewHost. Included by WindowViewHost.m. Hardware
// pointers never enter this file, except to end what the fingers were doing.
//
//   Map      finger: tap = select or order, drag = move the map, hold = order, hold + drag = box
//            two fingers: move + zoom, tap = cancel or deselect
//            Pencil: tap = select or order, drag = box, hover = the game's own hover
//   Placing  drag moves the building, lift places it; walls are drawn from start to end
//   Panels   touch highlights, lift clicks, resting shows the game's tooltip without clicking
//   Menus    tap clicks, vertical drag scrolls, sideways drag or hold + drag holds the button
//
// With the game bridge the map follows the fingers exactly and the game decides what a tap means.
// Without it (TouchFallback.m) both are done with mouse events. All points are in window
// coordinates.

typedef NS_ENUM(NSInteger, AoeTouchState) {
    AoeTouchIdle,
    AoeTouchPending,    // one contact on the map, meaning still open
    AoeTouchHeld,       // it rested: lift orders, slide draws a box
    AoeTouchMap,        // fingers hold the map
    AoeTouchBox,        // left button is down: selection box or a line of walls
    AoeTouchGhost,      // sliding a building or a target; lift confirms
    AoeTouchPanel,      // on the game's HUD
    AoeTouchMenu,       // on a menu, meaning still open
    AoeTouchScroll,     // scrolling a list
    AoeTouchPress,      // left button is down: minimap, sliders
    AoeTouchDone        // finished, waiting for all contacts to lift
};

static const NSTimeInterval AoeHoldDelay = 0.28, AoePeekDelay = 0.5, AoeMenuHoldDelay = 0.25;
static const NSTimeInterval AoeSecondFingerGrace = 0.045;
static const NSTimeInterval AoeClickHold = 0.020;       // two 120 Hz frames between down and up
static const NSTimeInterval AoeTwoFingerTapMax = 0.35, AoeDoubleTapWindow = 0.35;
static const CGFloat AoeFingerSlop = 9, AoePencilSlop = 5, AoeDoubleTapRadius = 24;
static const CGFloat AoePinchSlop = 12, AoeScrollNotch = 36;
static NSString *const AoeMenuTapped = @"AoeMenuTapped";
static const double AoeGlideCatch = 80;                 // px/s; slower than this a touch is a tap

static struct {
    AoeTouchState state;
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
    // Lists
    CGFloat scrolled, scrollSpeed;
} T;

static NSMutableArray<UITouch *> *AoeContacts;
static __weak UITouch *AoePrimary;
static dispatch_block_t AoePendingUp;
static AoeCamInput AoeCamera;
static AoeTrail AoeFingerTrail;
static CADisplayLink *AoeScrollLink;

extern NSString *AoeCurrentCursorName(void);
extern NSInteger AoeCurrentCursorKind(void);
extern void AoeUIKitSetPointerOwned(BOOL owned);

static void AoeFlushPendingUp(void) {
    dispatch_block_t up = AoePendingUp;
    AoePendingUp = nil;
    if (up) up();
}

static void AoeAfter(NSTimeInterval s, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

@interface AoeGameViewHost (Sending)
- (void)touchMouse:(NSUInteger)type at:(CGPoint)windowPoint;
- (void)clickAt:(CGPoint)pt secondary:(BOOL)secondary count:(NSInteger)count;
- (void)tapAt:(CGPoint)pt;
- (AoeVec)fraction:(CGPoint)windowPoint;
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
    return f.x > 0.74 && f.y > 0.72;
}

// --- Sending to the game ---

- (void)touchMouse:(NSUInteger)type at:(CGPoint)windowPoint {
    if ([self deferMouse:type at:windowPoint]) return;
    [self dispatchMouse:type point:[self convertPoint:windowPoint fromView:self.window] wheel:0];
}

- (void)clickAt:(CGPoint)pt secondary:(BOOL)secondary count:(NSInteger)count {
    AoeFlushPendingUp();
    self.activeClickCount = count;
    [self touchMouse:5 at:pt];
    [self touchMouse:secondary ? 3 : 1 at:pt];
    dispatch_block_t up = ^{
        self.activeClickCount = count;
        [self touchMouse:secondary ? 4 : 2 at:pt];
    };
    AoePendingUp = up;
    AoeAfter(AoeClickHold, ^{ if (AoePendingUp == up) AoeFlushPendingUp(); });
}

// A tap on the map: left click, twice in the same place for all units of that kind.
- (void)tapAt:(CGPoint)pt {
    NSTimeInterval now = CACurrentMediaTime();
    BOOL again = T.clickCount == 1 && now - T.clickAt <= AoeDoubleTapWindow &&
                 hypot(pt.x - T.clickPoint.x, pt.y - T.clickPoint.y) < AoeDoubleTapRadius;
    if (again) pt = T.clickPoint;       // fingers land a little off; the game wants the same unit
    T.clickCount = again ? 2 : 1;
    T.clickAt = now;
    T.clickPoint = pt;
    AoeBridgeTap([self fraction:pt]);
    [self clickAt:pt secondary:NO count:T.clickCount];
    AoeRipple(self.window, pt, AoeFeedbackSelect);
}

- (void)orderAt:(CGPoint)pt {
    T.clickCount = 0;
    [self clickAt:pt secondary:YES count:1];
    AoeRipple(self.window, pt, AoeFeedbackOrder);
}

// Tooltips must not stay open under a finger that is gone.
- (void)parkPointer {
    NSUInteger gen = T.generation;
    __weak AoeGameViewHost *ws = self;
    AoeAfter(0.25, ^{
        AoeGameViewHost *s = ws;
        if (!s.window || T.generation != gen || T.state != AoeTouchIdle || AoeHardwarePointerActive || !AoeInMatch()) return;
        CGRect b = s.bounds;
        [s dispatchMouse:5 point:CGPointMake(CGRectGetMidX(b), CGRectGetHeight(b) * 0.45) wheel:0];
    });
}

// --- One contact ---

- (void)beginContact:(UITouch *)touch {
    CGPoint pt = [touch locationInView:self.window];
    AoeFlushPendingUp();
    [self flushDecision];
    [self stopScrolling];
    AoePrimary = touch;
    T.generation++;
    T.start = T.last = pt;
    T.startedAt = CACurrentMediaTime();
    T.pencil = touch.type == UITouchTypePencil;
    T.moved = T.peek = NO;
    self.activeClickCount = 1;
    [AoeTouchHUD.shared hidePalette];

    if (!AoeInMatch() || AoeInMenu()) { [self beginMenu:touch]; return; }
    if ([self pointInHUD:pt]) { [self beginPanel]; return; }

    double glide = AoeBridgeActive() ? AoeBridgeState().glide : [self fallbackGlide];
    if (glide > AoeGlideCatch && !T.pencil) { [self holdMap]; return; }     // stops the map, no tap
    if (glide > 0) [self letMapRest];

    if (AoeCurrentMode() == AoeModePlace || (T.pencil && AoeCurrentMode() == AoeModeTarget)) {
        T.state = AoeTouchGhost;
        [self touchMouse:5 at:pt];
        return;
    }
    T.state = AoeTouchPending;
    if (!AoeBridgeActive()) [self fallbackHover:pt];
    if (AoeCurrentMode() != AoeModeNormal) return;
    [self after:AoeHoldDelay ifStill:AoeTouchPending run:^(AoeGameViewHost *s) {
        T.state = AoeTouchHeld;
        AoeRipple(s.window, T.last, AoeFeedbackAim);
        AoeHaptic(s, [s convertPoint:T.last fromView:s.window], UIImpactFeedbackStyleMedium);
    }];
}

- (void)after:(NSTimeInterval)delay ifStill:(AoeTouchState)state run:(void (^)(AoeGameViewHost *))block {
    NSUInteger gen = T.generation;
    __weak AoeGameViewHost *ws = self;
    AoeAfter(delay, ^{
        AoeGameViewHost *s = ws;
        if (s && T.generation == gen && T.state == state && !T.moved) block(s);
    });
}

- (void)beginBox {
    T.state = AoeTouchBox;
    T.clickCount = 0;
    self.activeClickCount = 1;
    [self touchMouse:5 at:T.start];
    [self touchMouse:1 at:T.start];
    [self touchMouse:6 at:T.last];
}

- (void)moveContact:(UITouch *)touch {
    CGPoint pt = [touch locationInView:self.window];
    CGFloat dy = pt.y - T.last.y;
    T.last = pt;
    CGFloat dist = hypot(pt.x - T.start.x, pt.y - T.start.y);
    BOOL slid = dist >= (T.pencil ? AoePencilSlop : AoeFingerSlop);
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
        case AoeTouchBox:
        case AoeTouchPress: [self touchMouse:6 at:pt]; return;
        case AoeTouchGhost: [self touchMouse:5 at:pt]; return;
        case AoeTouchPanel:
            if (slid) T.moved = YES;
            [self touchMouse:5 at:pt];
            return;
        case AoeTouchMenu:
            if (!slid || T.moved) return;
            T.moved = YES;
            if (fabs(pt.y - T.start.y) > fabs(pt.x - T.start.x) * 1.2) [self beginScrolling];
            else [self beginPress];
            return;
        case AoeTouchScroll: [self scrollBy:dy]; return;
        default: return;
    }
}

- (void)endContact:(UITouch *)touch cancelled:(BOOL)cancelled {
    CGPoint pt = [touch locationInView:self.window];
    AoeTouchState was = T.state;
    T.state = AoeTouchIdle;
    AoePrimary = nil;
    switch (was) {
        case AoeTouchPending:
            if (cancelled) return;
            if (AoeBridgeActive() || AoeCurrentMode() != AoeModeNormal) [self tapAt:T.start];
            else [self fallbackTapAt:T.start];
            return;
        case AoeTouchHeld: if (!cancelled) [self orderAt:T.start]; return;
        case AoeTouchBox:
            [self touchMouse:6 at:pt];
            [self touchMouse:2 at:pt];
            [self fallbackSelected:YES];
            return;
        case AoeTouchPress:
            [self touchMouse:6 at:pt];
            [self touchMouse:2 at:pt];
            [self parkPointer];
            return;
        case AoeTouchGhost:
            if (cancelled || [self pointInHUD:pt]) return;
            [self clickAt:pt secondary:NO count:1];
            return;
        case AoeTouchPanel:
            // Resting on a button reads its tooltip; sliding off it cancels, like everywhere on iPad.
            if (!cancelled && !T.peek && [self pointInHUD:pt]) {
                [self clickAt:pt secondary:NO count:1];
                [self fallbackPanelTapped:pt];
            }
            [self parkPointer];
            return;
        case AoeTouchMenu:
            if (cancelled) return;
            [self clickAt:T.start secondary:NO count:MIN(MAX((NSInteger)touch.tapCount, 1), 2)];
            AoeAfter(0.15, ^{ [NSNotificationCenter.defaultCenter postNotificationName:AoeMenuTapped object:nil]; });
            return;
        case AoeTouchScroll:
            if (!cancelled) [self throwScroll];
            return;
        default: return;
    }
}

// --- The game's panels and menus ---

- (void)beginPanel {
    if ([self pointInMinimap:T.start]) { [self beginPress]; return; }
    T.state = AoeTouchPanel;
    [self touchMouse:5 at:T.start];
    NSUInteger gen = T.generation;
    AoeAfter(AoePeekDelay, ^{ if (T.generation == gen && T.state == AoeTouchPanel) T.peek = YES; });
}

- (void)beginMenu:(UITouch *)touch {
    T.state = AoeTouchMenu;
    self.activeClickCount = MIN(MAX((NSInteger)touch.tapCount, 1), 2);
    [self touchMouse:5 at:T.start];
    [self after:AoeMenuHoldDelay ifStill:AoeTouchMenu run:^(AoeGameViewHost *s) { [s beginPress]; }];
}

- (void)beginPress {
    T.state = AoeTouchPress;
    [self touchMouse:5 at:T.start];
    [self touchMouse:1 at:T.start];
    if (!CGPointEqualToPoint(T.start, T.last)) [self touchMouse:6 at:T.last];
}

- (void)beginScrolling {
    T.state = AoeTouchScroll;
    T.scrolled = 0;
    T.scrollSpeed = 0;
    AoeFingerTrail.count = 0;
    [self scrollBy:T.last.y - T.start.y];
}

- (void)scrollBy:(CGFloat)dy {
    if (T.state == AoeTouchScroll) AoeTrailAdd(&AoeFingerTrail, (AoeVec){ T.last.x, T.last.y }, CACurrentMediaTime());
    T.scrolled += dy / AoeScrollNotch;
    CGPoint at = [self convertPoint:T.start fromView:self.window];
    while (fabs(T.scrolled) >= 1) {
        CGFloat step = T.scrolled > 0 ? 1 : -1;
        [self dispatchMouse:22 point:at wheel:step];
        T.scrolled -= step;
    }
}

- (void)throwScroll {
    T.scrollSpeed = AoeTrailVelocity(&AoeFingerTrail, CACurrentMediaTime()).y;
    if (fabs(T.scrollSpeed) < 150) return;
    AoeScrollLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(scrollTick:)];
    [AoeScrollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)scrollTick:(CADisplayLink *)link {
    NSTimeInterval dt = MIN(MAX(link.targetTimestamp - link.timestamp, 0.001), 0.05);
    [self scrollBy:T.scrollSpeed * dt];
    T.scrollSpeed *= exp(-dt / 0.325);
    if (fabs(T.scrollSpeed) < 40) [self stopScrolling];
}

- (void)stopScrolling {
    [AoeScrollLink invalidate];
    AoeScrollLink = nil;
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

- (void)turnBuilding {
    [self dispatchMouse:22 point:[self convertPoint:T.last fromView:self.window] wheel:1];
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
                AoeFlushPendingUp();
                [self flushDecision];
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
    AoeFlushPendingUp();
    [self flushDecision];
    [self stopScrolling];
    if (T.state == AoeTouchPress || T.state == AoeTouchBox) [self touchMouse:2 at:T.last];
    if (T.state == AoeTouchMap) [self letMapRest];
    T.generation++;
    T.state = AoeTouchIdle;
    T.clickCount = 0;
    AoePrimary = nil;
    [AoeContacts removeAllObjects];
}

// A dialog opened or the match ended under the fingers.
- (void)gameStateChanged {
    [self refreshSideStripVisibility];
    if (AoeInMatch() && !AoeInMenu()) return;
    if (T.state == AoeTouchPending || T.state == AoeTouchHeld || T.state == AoeTouchGhost || T.state == AoeTouchMap) {
        if (T.state == AoeTouchMap) [self letMapRest];
        T.generation++;
        T.state = AoeContacts.count ? AoeTouchDone : AoeTouchIdle;
        AoePrimary = nil;
    }
}

@end
