// Touch without the game bridge: the map moves by holding the right mouse button (TouchModel.h)
// and the game's cursor tells what a tap would do. Included by InputGestures.m.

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
