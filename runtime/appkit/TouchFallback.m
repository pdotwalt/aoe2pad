// Touch without the game bridge, and in the scenario editor: a mouse is imitated. The map moves by
// holding the right mouse button (TouchModel.h), and the game's cursor, which is not shown, tells
// what a tap would do. Included by InputGestures.m.

extern NSString *AoeCurrentCursorName(void);
extern NSInteger AoeCurrentCursorKind(void);
extern void AoeUIKitSetPointerOwned(BOOL owned);

static const NSTimeInterval AoeClickHold = 0.020;       // two 120 Hz frames between down and up
static const NSTimeInterval AoeMenuHoldDelay = 0.25;
static const CGFloat AoeScrollNotch = 36;

static dispatch_block_t AoePendingUp;
static CADisplayLink *AoeScrollLink;
static CGFloat AoeScrolled, AoeScrollSpeed;

static void AoeFlushPendingUp(void) {
    dispatch_block_t up = AoePendingUp;
    AoePendingUp = nil;
    if (up) up();
}

static AoePan AoeMapPan;
static CGPoint AoePanAnchor;
static CADisplayLink *AoePanLink;
static NSMutableArray<dispatch_block_t> *AoeDeferredMouse;  // waits until the right button is up
static dispatch_block_t AoeTapDecision;
static NSTimeInterval AoeHoverSentAt;
static CGFloat AoeNotches;
static BOOL AoeFallbackZoom;

static const NSTimeInterval AoeHoverSettle = 0.040;

static BOOL AoeFingersBusy(void) { return AoeContacts.count || AoeMapPan.pressed; }

@implementation AoeGameViewHost (Fallback)

// --- Mouse events ---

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

- (void)fallbackBegin {
    AoeFlushPendingUp();
    [self flushDecision];
    [self stopScrolling];
    self.activeClickCount = 1;
}

- (void)fallbackBeginBox {
    self.activeClickCount = 1;
    [self touchMouse:5 at:T.start];
    [self touchMouse:1 at:T.start];
    [self touchMouse:6 at:T.last];
}

- (BOOL)fallbackMoveTo:(CGPoint)pt by:(CGFloat)dy slid:(BOOL)slid {
    switch (T.state) {
        case AoeTouchBox:
        case AoeTouchPress: [self touchMouse:6 at:pt]; return YES;
        case AoeTouchGhost: [self touchMouse:5 at:pt]; return YES;
        case AoeTouchPanel:
            if (slid) T.moved = YES;
            [self touchMouse:5 at:pt];
            return YES;
        case AoeTouchMenu:
            if (!slid || T.moved) return YES;
            T.moved = YES;
            if (fabs(pt.y - T.start.y) > fabs(pt.x - T.start.x) * 1.2) [self beginScrolling];
            else [self beginPress];
            return YES;
        case AoeTouchScroll: [self scrollBy:dy]; return YES;
        default: return NO;
    }
}

- (BOOL)fallbackEnd:(AoeTouchState)was at:(CGPoint)pt touch:(UITouch *)touch cancelled:(BOOL)cancelled {
    switch (was) {
        case AoeTouchPending:
            if (cancelled) return YES;
            if (AoeBridgeActive() || AoeCurrentMode() != AoeModeNormal) [self tapAt:T.start];
            else [self fallbackTapAt:T.start];
            return YES;
        case AoeTouchBox:
        case AoeTouchPress:
            [self touchMouse:6 at:pt];
            [self touchMouse:2 at:pt];
            if (was == AoeTouchBox) [self fallbackSelected:YES];
            else [self parkPointer];
            return YES;
        case AoeTouchGhost:
            if (!cancelled && ![self pointInHUD:pt]) [self clickAt:pt secondary:NO count:1];
            return YES;
        case AoeTouchPanel:
            if (!cancelled && !T.peek && [self pointInHUD:pt]) {
                [self clickAt:pt secondary:NO count:1];
                [self fallbackPanelTapped:pt];
            }
            [self parkPointer];
            return YES;
        case AoeTouchMenu:
            if (cancelled) return YES;
            [self clickAt:T.start secondary:NO count:MIN(MAX((NSInteger)touch.tapCount, 1), 2)];
            AoeAfter(0.15, ^{ [NSNotificationCenter.defaultCenter postNotificationName:AoeMenuTapped object:nil]; });
            return YES;
        case AoeTouchScroll:
            if (!cancelled) [self throwScroll];
            return YES;
        default: return NO;
    }
}

- (void)fallbackAbort {
    AoeFlushPendingUp();
    [self flushDecision];
    [self stopScrolling];
    if (T.state == AoeTouchPress || T.state == AoeTouchBox) [self touchMouse:2 at:T.last];
}

// --- Panels and menus ---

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
    AoeScrolled = AoeScrollSpeed = 0;
    AoeFingerTrail.count = 0;
    [self scrollBy:T.last.y - T.start.y];
}

- (void)scrollBy:(CGFloat)dy {
    if (T.state == AoeTouchScroll) AoeTrailAdd(&AoeFingerTrail, (AoeVec){ T.last.x, T.last.y }, CACurrentMediaTime());
    AoeScrolled += dy / AoeScrollNotch;
    CGPoint at = [self convertPoint:T.start fromView:self.window];
    while (fabs(AoeScrolled) >= 1) {
        CGFloat step = AoeScrolled > 0 ? 1 : -1;
        [self dispatchMouse:22 point:at wheel:step];
        AoeScrolled -= step;
    }
}

- (void)throwScroll {
    AoeScrollSpeed = AoeTrailVelocity(&AoeFingerTrail, CACurrentMediaTime()).y;
    if (fabs(AoeScrollSpeed) < 150) return;
    AoeScrollLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(scrollTick:)];
    [AoeScrollLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)scrollTick:(CADisplayLink *)link {
    NSTimeInterval dt = MIN(MAX(link.targetTimestamp - link.timestamp, 0.001), 0.05);
    [self scrollBy:AoeScrollSpeed * dt];
    AoeScrollSpeed *= exp(-dt / 0.325);
    if (fabs(AoeScrollSpeed) < 40) [self stopScrolling];
}

- (void)stopScrolling {
    [AoeScrollLink invalidate];
    AoeScrollLink = nil;
}

// --- Momentum ---

- (double)fallbackGlide {
    return AoeMapPan.pressed ? AoeVecLen(AoeMapPan.fling) : 0;
}

// Everything sent while the map pan still holds the right button follows once it is up, in order.
- (BOOL)deferMouse:(NSUInteger)type at:(CGPoint)pt {
    if (!AoeMapPan.pressed || [self finishPan]) return NO;
    if (!AoeDeferredMouse) AoeDeferredMouse = [NSMutableArray array];
    NSInteger clicks = self.activeClickCount;
    __weak AoeGameViewHost *ws = self;
    [AoeDeferredMouse addObject:^{
        AoeGameViewHost *s = ws;
        s.activeClickCount = clicks;
        if (type == 5) AoeHoverSentAt = CACurrentMediaTime();
        [s dispatchMouse:type point:[s convertPoint:pt fromView:s.window] wheel:0];
    }];
    return YES;
}

// --- Taps ---

- (void)fallbackHover:(CGPoint)pt {
    AoeHoverSentAt = CACurrentMediaTime();
    [self touchMouse:5 at:pt];          // the game picks its cursor now
}

- (void)flushDecision {
    dispatch_block_t d = AoeTapDecision;
    AoeTapDecision = nil;
    if (d) d();
}

- (void)fallbackTapAt:(CGPoint)pt {
    __weak AoeGameViewHost *ws = self;
    AoeTapDecision = ^{
        AoeTapInput in = { .cursor = (AoeCursorKind)AoeCurrentCursorKind(), .commandPending = AoeCommandPending() };
        BOOL order = AoeTapIsOrder(in);
        AoeCommandArmedUntil = 0;
        if (order) {
            [ws clickAt:pt secondary:YES count:1];
            AoeRipple(ws.window, pt, AoeFeedbackOrder);
        } else {
            [ws tapAt:pt];
            [ws fallbackSelected:YES];
        }
    };
    [self waitForCursor:AoeTapDecision];
}

- (void)waitForCursor:(dispatch_block_t)decision {
    if (AoeTapDecision != decision) return;
    if (!AoeMapPan.pressed && CACurrentMediaTime() - AoeHoverSentAt >= AoeHoverSettle) { [self flushDecision]; return; }
    [self finishPan];
    __weak AoeGameViewHost *ws = self;
    AoeAfter(0.008, ^{ [ws waitForCursor:decision]; });
}

- (void)fallbackSelected:(BOOL)selected {
    AoeMaybeSelected = selected;
    AoeMenuOpen = NO;
}

- (void)fallbackPanelTapped:(CGPoint)pt {
    // The command buttons sit bottom left; the next tap may place a building.
    AoeVec f = [self fraction:pt];
    if (!AoeBridgeActive() && f.x < 0.25 && f.y > 0.8) AoeArmCommand(8);
}

// --- Map ---

- (void)fallbackHoldMap {
    AoeNotches = 0;
    if (AoeFallbackZoom && AoeContacts.count < 2) AoeFallbackZoom = NO;
    if (!AoeFallbackZoom) [self beginPan];
}

- (void)fallbackMoveMap:(CGPoint)c spread:(CGFloat)s {
    if (T.zooming && !AoeFallbackZoom) {
        AoeFallbackZoom = YES;          // one button cannot scroll and zoom at the same time
        AoePanLift(&AoeMapPan, (AoeVec){0, 0});
    }
    if (!AoeFallbackZoom) {
        AoePanDrag(&AoeMapPan, c.x - T.mapPrev.x, c.y - T.mapPrev.y);
        return;
    }
    if (AoeMapPan.pressed) { T.spread = s; return; }
    AoeNotches += AoeZoomNotches(AoeZoomEstimate, s / T.spread);
    T.spread = s;
    CGPoint local = [self convertPoint:c fromView:self.window];
    while (fabs(AoeNotches) >= 1) {
        CGFloat step = AoeNotches > 0 ? 1 : -1;
        [self dispatchMouse:22 point:local wheel:step];
        AoeNotches -= step;
        AoeZoomEstimate = MIN(MAX(AoeZoomEstimate + step * AOE_ZOOM_STEP, 0.5), 2.0);
    }
}

- (void)fallbackLiftMap:(AoeVec)v {
    AoeFallbackZoom = NO;
    CGSize s = self.bounds.size;
    if (AoeMapPan.pressed) AoePanLift(&AoeMapPan, (AoeVec){ v.x * s.width, v.y * s.height });
}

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
    NSArray<dispatch_block_t> *waiting = AoeDeferredMouse.copy;
    [AoeDeferredMouse removeAllObjects];
    for (dispatch_block_t b in waiting) b();
}

// Ends a pan so another button can go down. NO while the game would still read the release as an
// order at the anchor; the pan then ends by itself.
- (BOOL)finishPan {
    if (!AoeMapPan.pressed) return YES;
    AoePanCatch(&AoeMapPan);
    AoeMapPan.tracking = NO;
    if (CACurrentMediaTime() - AoeMapPan.pressedAt < AOE_SCROLL_GATE) return NO;
    [self releasePan];
    return YES;
}

@end
