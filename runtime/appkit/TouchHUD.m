// Thumb rails, Pencil palette, gesture guide, touch feedback and touch options. Included by
// WindowViewHost.m. One shared overlay per window; it exists only during a match and hides while
// a mouse or trackpad is in use.
//
// The left rail shows what the current selection can do and is gone when nothing is selected.

static NSString *const AoePrefSwapRails = @"Aoe2PadSwapRails";
static NSString *const AoePrefHotkeys = @"Aoe2PadHotkeyLayout";   // 0 definitive, 1 classic, 2 HD, 3 left-handed
static NSString *const AoePrefDragSelects = @"Aoe2PadDragSelects";
static NSString *const AoePrefGuideSeen = @"Aoe2PadGestureGuideSeen";

static BOOL AoeDragSelects(void) { return [NSUserDefaults.standardUserDefaults boolForKey:AoePrefDragSelects]; }

// --- What the game is doing ---

static NSTimeInterval AoeCommandArmedUntil;     // without the bridge: a command may be waiting for its target
static double AoeZoomEstimate = 1.0;

static BOOL AoeCommandPending(void) { return CACurrentMediaTime() < AoeCommandArmedUntil; }
static void AoeArmCommand(NSTimeInterval seconds) {
    if (!AoeBridgeActive()) AoeCommandArmedUntil = CACurrentMediaTime() + seconds;
}

static BOOL AoeInMatch(void) { return AoeBridgeActive() ? AoeBridgeState().inMatch : AoeMatchActive(); }
static BOOL AoeInMenu(void) { return AoeBridgeActive() ? AoeBridgeState().menu : AoeMenuOpen; }
static AoeGameMode AoeCurrentMode(void) { return AoeBridgeActive() ? AoeBridgeState().mode : AoeModeNormal; }

// --- Virtual keys with modifiers ---

static const NSUInteger AoeFlagShift = 1UL << 17, AoeFlagControl = 1UL << 18;
static BOOL AoeQueueLatched, AoeQueueKeyDown;

static void AoeSyncQueueModifier(void) {
    BOOL on = AoeQueueLatched || AoeQueueKeyDown;
    AoeVirtualModifiers = on ? AoeFlagShift : 0;
    atomic_store(&AoeVirtualKeyHeld[56], on ? 1 : 0);
}

typedef struct { unsigned short key; unichar ch; NSUInteger flags; } AoeHotkey;

static void AoeTapHotkey(AoeHotkey k) {
    static int modifiersDown;       // taps may overlap; the last one lets go
    NSString *s = [NSString stringWithCharacters:&k.ch length:1];
    modifiersDown++;
    if (k.flags & AoeFlagControl) atomic_store(&AoeVirtualKeyHeld[59], 1);
    if (k.flags & AoeFlagShift) atomic_store(&AoeVirtualKeyHeld[56], 1);
    atomic_store(&AoeVirtualKeyHeld[k.key], 1);
    AoePostKeyEvent(k.key, s, s, k.flags, YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        atomic_store(&AoeVirtualKeyHeld[k.key], 0);
        AoePostKeyEvent(k.key, s, s, k.flags, NO);
        if (--modifiersDown == 0) {
            atomic_store(&AoeVirtualKeyHeld[59], 0);
            AoeSyncQueueModifier();
        }
    });
}

typedef NS_ENUM(NSInteger, AoeRailAction) {
    AoeRailAttackMove, AoeRailPatrol, AoeRailGarrison, AoeRailStop, AoeRailQueue, AoeRailRotate, AoeRailBack,
    AoeRailIdle, AoeRailTown, AoeRailArmy, AoeRailGroup1, AoeRailGroup2, AoeRailGroup3, AoeRailMore,
    AoeRailGameMenu
};

// The game's own command behind a key; `all` is its hold variant.
static AoeCommand AoeCommandFor(AoeRailAction a, BOOL all) {
    switch (a) {
        case AoeRailAttackMove: return AoeCmdAttackMove;
        case AoeRailPatrol: return AoeCmdPatrol;
        case AoeRailGarrison: return AoeCmdGarrison;
        case AoeRailStop: return AoeCmdStop;
        case AoeRailRotate: return AoeCmdTurn;
        case AoeRailIdle: return all ? AoeCmdAllIdle : AoeCmdIdle;
        case AoeRailTown: return all ? AoeCmdAllTowns : AoeCmdTown;
        case AoeRailArmy: return all ? AoeCmdWholeArmy : AoeCmdArmy;
        default: return (AoeCommand)((int)(all ? AoeCmdSetGroup : AoeCmdGroup) + (int)(a - AoeRailGroup1) + 1);
    }
}

// Only without the bridge: default bindings of the game's four hotkey layouts
// (resources/_common/dat/hotkeys.json).
static AoeHotkey AoeHotkeyFor(AoeRailAction a, BOOL all) {
    NSInteger l = [NSUserDefaults.standardUserDefaults integerForKey:AoePrefHotkeys];
    if (l < 0 || l > 3) l = 0;
    switch (a) {
        case AoeRailAttackMove: { AoeHotkey k[] = {{15,'r',0},{48,'\t',0},{48,'\t',0},{31,'o',0}}; return k[l]; }
        case AoeRailStop:       { AoeHotkey k[] = {{5,'g',0},{1,'s',0},{3,'f',0},{38,'j',0}}; return k[l]; }
        case AoeRailPatrol:     { AoeHotkey k[] = {{12,'q',0},{6,'z',0},{12,'q',0},{16,'y',0}}; return k[l]; }
        case AoeRailGarrison:   { AoeHotkey k[] = {{17,'t',0},{5,'g',0},{5,'g',0},{35,'p',0}}; return k[l]; }
        case AoeRailIdle:
            if (all) return (AoeHotkey){47,'.',AoeFlagShift};
            return l == 3 ? (AoeHotkey){9,'v',0} : (AoeHotkey){47,'.',0};
        case AoeRailTown:
            if (all) return (AoeHotkey){4,'h',AoeFlagControl | AoeFlagShift};
            return l == 3 ? (AoeHotkey){5,'g',0} : (AoeHotkey){4,'h',0};
        case AoeRailArmy:       return (AoeHotkey){43,',',all ? AoeFlagShift : AoeFlagControl};
        case AoeRailGroup1:     return (AoeHotkey){18,'1',all ? AoeFlagControl : 0};
        case AoeRailGroup2:     return (AoeHotkey){19,'2',all ? AoeFlagControl : 0};
        case AoeRailGroup3:     return (AoeHotkey){20,'3',all ? AoeFlagControl : 0};
        default:                return (AoeHotkey){109,0xF70D,0};
    }
}

// Leaves placement or targeting first, then clears the selection.
static void AoeCancelOrDeselect(void) {
    AoeCommandArmedUntil = 0;
    if (AoeBridgeDirect()) { AoeBridgeAct(AoeActCancel, (AoeVec){0, 0}, 0, 0); return; }
    // Escape with nothing selected would open the game menu.
    if (!AoeMaybeSelected && !AoeMenuOpen) return;
    AoeMaybeSelected = AoeMenuOpen = NO;
    AoeTapHotkey((AoeHotkey){53, 0x1B, 0});
}

// --- Feedback ---

typedef NS_ENUM(NSInteger, AoeFeedback) { AoeFeedbackSelect, AoeFeedbackOrder, AoeFeedbackAim };

// iPads have no haptic motor; this reaches Apple Pencil Pro and the Magic Keyboard trackpad.
static void AoeHaptic(UIView *view, CGPoint pt, UIImpactFeedbackStyle style) {
    if (@available(iOS 17.5, *)) {
        UIImpactFeedbackGenerator *g = [UIImpactFeedbackGenerator feedbackGeneratorWithStyle:style forView:view];
        [g impactOccurredAtLocation:pt];
    }
}

static void AoeRipple(UIWindow *w, CGPoint pt, AoeFeedback kind) {
    if (!w) return;
    UIColor *c = kind == AoeFeedbackOrder ? [UIColor colorWithRed:1 green:0.62 blue:0.18 alpha:1] :
                 kind == AoeFeedbackAim ? [UIColor colorWithRed:0.45 green:0.8 blue:1 alpha:1] :
                 [UIColor colorWithWhite:1 alpha:0.7];
    CGFloat r = kind == AoeFeedbackSelect ? 16 : 34;
    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-r, -r, 2 * r, 2 * r)].CGPath;
    ring.position = pt;
    ring.fillColor = nil;
    ring.strokeColor = c.CGColor;
    ring.lineWidth = kind == AoeFeedbackSelect ? 1.5 : 3;
    ring.opacity = 0;
    [w.layer addSublayer:ring];
    // Orders contract onto the target, selections expand away from it.
    CABasicAnimation *s = [CABasicAnimation animationWithKeyPath:@"transform.scale"];
    s.fromValue = kind == AoeFeedbackOrder ? @1.25 : @0.5;
    s.toValue = kind == AoeFeedbackOrder ? @0.35 : @1.1;
    CABasicAnimation *o = [CABasicAnimation animationWithKeyPath:@"opacity"];
    o.fromValue = @1;
    o.toValue = @0;
    CAAnimationGroup *g = [CAAnimationGroup animation];
    g.animations = @[s, o];
    g.duration = kind == AoeFeedbackAim ? 0.45 : 0.28;
    g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{ [ring removeFromSuperlayer]; }];
    [ring addAnimation:g forKey:@"ripple"];
    [CATransaction commit];
}

// --- Rails ---

static const CGFloat AoeKeySize = 54, AoeKeyGap = 8;
static const NSTimeInterval AoeKeyHold = 0.42;

@interface AoeRailButton : UIButton
@property(nonatomic) AoeRailAction action;
@property(nonatomic) NSTimeInterval downAt;
@property(nonatomic) BOOL pressed;
@property(nonatomic, strong) UILabel *caption;
@end
@implementation AoeRailButton
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e {
    (void)e;
    return CGRectContainsPoint(CGRectInset(self.bounds, -4, -4), p);   // no dead gaps between keys
}
@end

// A row or column of keys; keys that make no sense right now are left out.
@interface AoeRail : UIView
@property(nonatomic, strong) NSArray<AoeRailButton *> *keys;
@property(nonatomic, copy) NSArray<NSNumber *> *shown;
@property(nonatomic) BOOL horizontal;
@end
@implementation AoeRail
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    return v == self ? nil : v;
}
// Returns NO when nothing changed.
- (BOOL)show:(NSArray<NSNumber *> *)actions {
    if ([actions isEqualToArray:self.shown]) return NO;
    self.shown = actions;
    CGFloat pitch = AoeKeySize + AoeKeyGap, length = MAX(actions.count * pitch - AoeKeyGap, 0);
    self.bounds = CGRectMake(0, 0, self.horizontal ? length : AoeKeySize, self.horizontal ? AoeKeySize : length);
    for (AoeRailButton *b in self.keys) {
        NSUInteger i = [actions indexOfObject:@(b.action)];
        b.hidden = i == NSNotFound;
        if (b.hidden) { b.pressed = NO; continue; }
        b.frame = CGRectMake(self.horizontal ? i * pitch : 0, self.horizontal ? 0 : i * pitch, AoeKeySize, AoeKeySize);
    }
    return YES;
}
@end

@interface AoeGuideView : UIView
@end

// A row of what opens beside the More key
@interface AoeMoreRow : UIControl
@property(nonatomic, copy) void (^run)(void);
@property(nonatomic) BOOL keepsOpen, on;
- (instancetype)initWithTitle:(NSString *)title symbol:(NSString *)symbol;
@end
// Covers the window, so that a tap beside it only closes it.
@interface AoeMoreView : UIView
- (void)show:(NSArray *)rows beside:(CGRect)key;    // AoeMoreRow, or a heading
- (void)appear;
- (void)close;
@end

@interface AoeTouchHUD : NSObject
@property(nonatomic, strong) AoeRail *commandRail, *selectRail, *palette;
@property(nonatomic, strong) UILabel *hint;     // what the game waits for; a mouse sees it in the cursor
@property(nonatomic, weak) UIWindow *window;
@property(nonatomic, strong) AoeGuideView *guide;
@property(nonatomic, strong) AoeMoreView *more;
@end

static UIColor *AoeInk(void) { return [UIColor colorWithRed:0.97 green:0.90 blue:0.74 alpha:1]; }
static UIColor *AoeGold(CGFloat alpha) { return [UIColor colorWithRed:0.88 green:0.71 blue:0.40 alpha:alpha]; }

@implementation AoeTouchHUD
+ (instancetype)shared {
    static AoeTouchHUD *hud;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ hud = [self new]; });
    return hud;
}

- (AoeRailButton *)key:(AoeRailAction)a symbol:(NSString *)symbol title:(NSString *)title {
    AoeRailButton *b = [AoeRailButton buttonWithType:UIButtonTypeCustom];
    b.action = a;
    b.accessibilityLabel = title;
    UIImage *img = [UIImage systemImageNamed:symbol
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold]];
    UIImageView *iv = [[UIImageView alloc] initWithImage:img];
    iv.tintColor = AoeInk();
    iv.contentMode = UIViewContentModeCenter;
    iv.frame = CGRectMake(0, 5, AoeKeySize, 27);
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(2, 34, AoeKeySize - 4, 13)];
    l.text = title;
    l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    l.textColor = AoeInk();
    l.adjustsFontSizeToFitWidth = YES;
    l.minimumScaleFactor = 0.8;
    b.caption = l;
    [b addSubview:iv];
    [b addSubview:l];
    b.layer.cornerRadius = 14;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    b.layer.borderWidth = 1;
    [b addTarget:self action:@selector(keyDown:) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(keyUp:) forControlEvents:UIControlEventTouchUpInside];
    [b addTarget:self action:@selector(keyCancelled:) forControlEvents:UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    return b;
}

- (AoeRail *)railWithKeys:(NSArray<AoeRailButton *> *)keys {
    AoeRail *r = [[AoeRail alloc] initWithFrame:CGRectZero];
    r.multipleTouchEnabled = YES;
    r.keys = keys;
    for (AoeRailButton *b in keys) [r addSubview:b];
    return r;
}

- (NSArray<AoeRailButton *> *)commandKeys {
    return @[[self key:AoeRailAttackMove symbol:@"scope" title:@"Attack"],
             [self key:AoeRailPatrol symbol:@"arrow.left.arrow.right" title:@"Patrol"],
             [self key:AoeRailGarrison symbol:@"arrow.down.to.line" title:@"Garrison"],
             [self key:AoeRailStop symbol:@"stop.fill" title:@"Stop"],
             [self key:AoeRailRotate symbol:@"arrow.clockwise" title:@"Turn"],
             [self key:AoeRailQueue symbol:@"plus.square.on.square" title:@"Queue"],
             [self key:AoeRailBack symbol:@"xmark" title:@"Deselect"]];
}

- (void)attachTo:(UIWindow *)w {
    if (!self.commandRail) {
        self.commandRail = [self railWithKeys:[self commandKeys]];
        self.selectRail = [self railWithKeys:@[
            [self key:AoeRailIdle symbol:@"zzz" title:@"Idle"],
            [self key:AoeRailTown symbol:@"house.fill" title:@"Town"],
            [self key:AoeRailArmy symbol:@"shield.fill" title:@"Army"],
            [self key:AoeRailGroup1 symbol:@"1.circle" title:@"Group"],
            [self key:AoeRailGroup2 symbol:@"2.circle" title:@"Group"],
            [self key:AoeRailGroup3 symbol:@"3.circle" title:@"Group"],
            [self key:AoeRailMore symbol:@"ellipsis" title:@"More"]]];
    }
    if (!self.hint) {
        UILabel *l = [UILabel new];
        l.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        l.textColor = AoeInk();
        l.textAlignment = NSTextAlignmentCenter;
        l.backgroundColor = [UIColor colorWithRed:0.10 green:0.09 blue:0.08 alpha:0.78];
        l.layer.cornerRadius = 17;
        l.layer.borderWidth = 1;
        l.layer.borderColor = AoeGold(0.45).CGColor;
        l.clipsToBounds = YES;
        l.hidden = YES;
        self.hint = l;
    }
    if (self.commandRail.superview != w) {
        self.window = w;
        [w addSubview:self.hint];
        [w addSubview:self.commandRail];
        [w addSubview:self.selectRail];
    }
}

// What the selection can do. The way back always comes last, so it never moves under the thumb.
- (NSArray<NSNumber *> *)commandActions {
    if (!AoeBridgeActive()) return @[@(AoeRailAttackMove), @(AoeRailStop), @(AoeRailQueue), @(AoeRailBack)];
    AoeGameState s = AoeBridgeState();
    switch (s.mode) {
        case AoeModePlace:
            return s.rotatable ? @[@(AoeRailRotate), @(AoeRailQueue), @(AoeRailBack)] : @[@(AoeRailQueue), @(AoeRailBack)];
        case AoeModePlaceLine: case AoeModeTarget: return @[@(AoeRailQueue), @(AoeRailBack)];
        default: break;
    }
    switch (s.selection) {
        case AoeSelArmy: return @[@(AoeRailAttackMove), @(AoeRailPatrol), @(AoeRailStop), @(AoeRailQueue), @(AoeRailBack)];
        case AoeSelVillagers: return @[@(AoeRailGarrison), @(AoeRailStop), @(AoeRailQueue), @(AoeRailBack)];
        case AoeSelBuilding: return @[@(AoeRailQueue), @(AoeRailBack)];
        case AoeSelOther: return @[@(AoeRailBack)];
        default: return @[];
    }
}

- (NSString *)hintText {
    if (AoeBridgeActive()) return nil;      // the game says it itself
    switch (AoeCurrentMode()) {
        case AoeModePlace: return @"Drag it into place, lift to build";
        case AoeModePlaceLine: return @"Draw the line";
        case AoeModeTarget: return @"Tap the target";
        default: return nil;
    }
}

- (void)layout {
    UIWindow *w = self.window;
    if (!w) return;
    CGSize text = [self.hint sizeThatFits:w.bounds.size];
    self.hint.bounds = CGRectMake(0, 0, text.width + 36, 34);
    self.hint.center = CGPointMake(CGRectGetMidX(w.bounds), w.bounds.size.height * 0.09);
    BOOL swap = [NSUserDefaults.standardUserDefaults boolForKey:AoePrefSwapRails];
    CGFloat inset = 10 + AoeKeySize / 2;
    CGFloat left = w.safeAreaInsets.left + inset;
    CGFloat right = w.bounds.size.width - w.safeAreaInsets.right - inset;
    CGFloat h = w.bounds.size.height;
    // Both end at the same height, where thumbs rest, clear of the game's panel.
    CGFloat bottom = h * 0.52 + self.selectRail.bounds.size.height / 2, above = bottom;
    AoeRail *atRight = swap ? self.commandRail : self.selectRail, *atLeft = swap ? self.selectRail : self.commandRail;
    AoeGameState s = AoeBridgeState();
    // With many players, the list of scores reaches up to there from the minimap.
    if (AoeBridgeActive() && s.scoreTop > 0 && s.h > 0)
        above = MIN(bottom, MAX(h * s.scoreTop / s.h - AoeKeyGap, h * 0.12 + atRight.bounds.size.height));
    atRight.center = CGPointMake(right, above - atRight.bounds.size.height / 2);
    atLeft.center = CGPointMake(left, bottom - atLeft.bounds.size.height / 2);
    self.guide.frame = self.more.frame = w.bounds;
}

- (void)refreshInWindow:(UIWindow *)w {
    BOOL force = [NSUserDefaults.standardUserDefaults boolForKey:@"Aoe2PadAlwaysShowTouchStrip"];
    BOOL match = AoeInMatch() && !(AoeBridgeActive() && AoeInMenu());
    BOOL show = match && (!AoeHardwarePointerActive || force);
    if (show && w) [self attachTo:w];
    if (!show) {
        AoeQueueLatched = AoeQueueKeyDown = NO;
        AoeSyncQueueModifier();
        if (!AoeInMatch()) AoeZoomEstimate = 1.0;
        [self hidePalette];
        [self.more removeFromSuperview];
    }
    self.commandRail.hidden = self.selectRail.hidden = !show;
    NSString *hint = show ? [self hintText] : nil;
    self.hint.hidden = !hint;
    if (hint) self.hint.text = hint;
    if (!show || !self.window) return;
    NSArray<NSNumber *> *actions = [self commandActions];
    if (!actions.count && AoeQueueLatched) {        // nothing left to queue for
        AoeQueueLatched = NO;
        AoeSyncQueueModifier();
    }
    // The game's own row of groups needs no keys beside it.
    [self.selectRail show:AoeBridgeGroupRow() ? @[@(AoeRailIdle), @(AoeRailTown), @(AoeRailArmy), @(AoeRailMore)] :
        @[@(AoeRailIdle), @(AoeRailTown), @(AoeRailArmy), @(AoeRailGroup1), @(AoeRailGroup2), @(AoeRailGroup3), @(AoeRailMore)]];
    BOOL appears = self.commandRail.shown.count == 0;
    if ([self.commandRail show:actions] && actions.count && appears) {
        self.commandRail.alpha = 0;
        [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionAllowUserInteraction
                         animations:^{ self.commandRail.alpha = 1; } completion:nil];
    }
    [self layout];
    [self.window bringSubviewToFront:self.commandRail];
    [self.window bringSubviewToFront:self.selectRail];
    [self.window bringSubviewToFront:self.hint];
    if (self.more.superview) [self.window bringSubviewToFront:self.more];
    if (self.guide.superview) [self.window bringSubviewToFront:self.guide];
    [self refreshKeys];
    if (![NSUserDefaults.standardUserDefaults boolForKey:AoePrefGuideSeen]) [self showGuide];
}

- (void)refreshKeys {
    AoeGameState s = AoeBridgeState();
    BOOL placing = s.mode == AoeModePlace || s.mode == AoeModePlaceLine;
    BOOL batch = s.mode == AoeModeNormal && s.selection == AoeSelBuilding;
    NSMutableArray<AoeRailButton *> *keys = [NSMutableArray array];
    for (NSArray *k in @[self.commandRail.keys ?: @[], self.selectRail.keys ?: @[], self.palette.keys ?: @[]]) [keys addObjectsFromArray:k];
    for (AoeRailButton *b in keys) {
        if (b.action == AoeRailQueue) b.caption.text = placing ? @"Repeat" : batch ? @"By five" : @"Queue";
        if (b.action == AoeRailBack) b.caption.text = s.mode != AoeModeNormal ? @"Cancel" : @"Deselect";
        b.accessibilityLabel = b.caption.text;
        BOOL on = b.pressed || (b.action == AoeRailQueue && AoeVirtualModifiers != 0);
        // Plain translucent fills: a live blur over a 120 Hz Metal layer costs GPU time.
        b.backgroundColor = on ? [UIColor colorWithRed:0.72 green:0.45 blue:0.12 alpha:0.95]
                               : [UIColor colorWithRed:0.10 green:0.09 blue:0.08 alpha:0.66];
        b.layer.borderColor = AoeGold(on ? 1 : 0.45).CGColor;
    }
}

// Idle, Town, Army: hold for all of them. Groups: hold to assign.
static BOOL AoeHasHoldVariant(AoeRailAction a) { return a >= AoeRailIdle && a <= AoeRailGroup3; }

- (void)perform:(AoeRailButton *)b all:(BOOL)all {
    if (b.action == AoeRailMore) { [self showMore]; return; }
    AoeCommandArmedUntil = 0;
    if (b.action != AoeRailBack && AoeBridgeDirect()) {
        AoeBridgeAct(AoeActCommand, (AoeVec){0, 0}, AoeCommandFor(b.action, all), 0);
        return;
    }
    switch (b.action) {
        case AoeRailBack: AoeCancelOrDeselect(); break;
        default:
            AoeTapHotkey(AoeHotkeyFor(b.action, all));
            if (b.action == AoeRailAttackMove || b.action == AoeRailPatrol || b.action == AoeRailGarrison) AoeArmCommand(8);
            else AoeMaybeSelected = YES;
            break;
    }
}

- (void)keyDown:(AoeRailButton *)b {
    b.pressed = YES;
    b.downAt = CACurrentMediaTime();
    if (b.action == AoeRailQueue) { AoeQueueKeyDown = YES; AoeSyncQueueModifier(); }
    if (AoeHasHoldVariant(b.action)) {
        NSTimeInterval at = b.downAt;           // decided on a timer, so it needs no lift
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(AoeKeyHold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!b.pressed || b.downAt != at) return;
            b.pressed = NO;
            [self perform:b all:YES];
            AoeRipple(self.window, [b convertPoint:CGPointMake(AoeKeySize / 2, AoeKeySize / 2) toView:self.window], AoeFeedbackOrder);
            [self refreshKeys];
        });
    }
    [self refreshKeys];
}

- (void)keyUp:(AoeRailButton *)b {
    BOOL quick = CACurrentMediaTime() - b.downAt < 0.25, wasPressed = b.pressed;
    b.pressed = NO;
    if (b.action == AoeRailQueue) {
        // Quick tap stays on, a hold lasts as long as the thumb.
        AoeQueueKeyDown = NO;
        AoeQueueLatched = quick && !AoeQueueLatched;
        AoeSyncQueueModifier();
    } else if (wasPressed) [self perform:b all:NO];
    if (b.superview == self.palette && b.action != AoeRailQueue) [self hidePalette];
    [self refreshKeys];
}

- (void)keyCancelled:(AoeRailButton *)b {
    b.pressed = NO;
    if (b.action == AoeRailQueue) { AoeQueueKeyDown = NO; AoeSyncQueueModifier(); }
    [self refreshKeys];
}

// --- Pencil palette: the same commands at the tip ---

- (void)togglePaletteAt:(CGPoint)pt inWindow:(UIWindow *)w {
    if (self.palette && !self.palette.hidden) { [self hidePalette]; return; }
    if (!AoeInMatch() || AoeInMenu()) return;
    if (!self.palette) {
        NSMutableArray *keys = [[self commandKeys] mutableCopy];
        [keys addObject:[self key:AoeRailIdle symbol:@"zzz" title:@"Idle"]];
        [keys addObject:[self key:AoeRailTown symbol:@"house.fill" title:@"Town"]];
        [keys addObject:[self key:AoeRailArmy symbol:@"shield.fill" title:@"Army"]];
        self.palette = [self railWithKeys:keys];
        self.palette.horizontal = YES;
    }
    NSArray *actions = [self commandActions];
    [self.palette show:actions.count ? actions : @[@(AoeRailIdle), @(AoeRailTown), @(AoeRailArmy)]];
    if (self.palette.superview != w) [w addSubview:self.palette];
    CGSize s = self.palette.bounds.size;
    CGRect area = CGRectInset(UIEdgeInsetsInsetRect(w.bounds, w.safeAreaInsets), 12 + s.width / 2, 12 + s.height / 2);
    CGFloat y = pt.y - 64 < CGRectGetMinY(area) ? pt.y + 64 : pt.y - 64;     // above the hand
    self.palette.center = CGPointMake(MIN(MAX(pt.x, CGRectGetMinX(area)), CGRectGetMaxX(area)),
                                      MIN(MAX(y, CGRectGetMinY(area)), CGRectGetMaxY(area)));
    self.palette.hidden = NO;
    self.palette.alpha = 0;
    self.palette.transform = CGAffineTransformMakeScale(0.9, 0.9);
    [w bringSubviewToFront:self.palette];
    [self refreshKeys];
    [UIView animateWithDuration:0.16 delay:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        self.palette.alpha = 1;
        self.palette.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)hidePalette { self.palette.hidden = YES; }

// --- More ---

- (AoeMoreRow *)row:(NSString *)title symbol:(NSString *)symbol run:(void (^)(void))run {
    AoeMoreRow *r = [[AoeMoreRow alloc] initWithTitle:title symbol:symbol];
    r.run = run;
    return r;
}
// A choice stays open, so its effect can be seen and taken back.
- (AoeMoreRow *)choice:(NSString *)title symbol:(NSString *)symbol on:(BOOL)on set:(void (^)(void))set {
    __weak AoeTouchHUD *ws = self;
    AoeMoreRow *r = [self row:title symbol:symbol run:^{ set(); [ws layout]; [ws fillMore]; }];
    r.keepsOpen = YES;
    r.on = on;
    return r;
}

- (void)fillMore {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL swap = [d boolForKey:AoePrefSwapRails], selects = AoeDragSelects(), bridge = AoeBridgeEnabled();
    __weak AoeTouchHUD *ws = self;
    NSMutableArray *rows = [NSMutableArray arrayWithObjects:
        [self row:@"Game menu" symbol:@"gearshape" run:^{
            if (AoeBridgeDirect()) { AoeBridgeAct(AoeActGameMenu, (AoeVec){0, 0}, 0, 0); return; }
            AoeMenuOpen = YES;
            AoeTapHotkey(AoeHotkeyFor(AoeRailGameMenu, NO));
        }],
        [self row:@"Gestures" symbol:@"hand.draw" run:^{ [ws showGuide]; }],
        @"Dragging one finger",
        [self choice:@"Moves the map" symbol:@"arrow.up.and.down.and.arrow.left.and.right" on:!selects set:^{ [d setBool:NO forKey:AoePrefDragSelects]; }],
        [self choice:@"Draws a selection box" symbol:@"rectangle.dashed" on:selects set:^{ [d setBool:YES forKey:AoePrefDragSelects]; }],
        @"Keys",
        [self choice:@"Swap left and right" symbol:@"arrow.left.arrow.right" on:swap set:^{ [d setBool:!swap forKey:AoePrefSwapRails]; }], nil];
    // Without the bridge the keys press the game's hotkeys and have to know them.
    if (!AoeBridgeActive()) {
        [rows addObject:[self choice:@"Direct control after restart" symbol:@"bolt" on:bridge set:^{ AoeBridgeSetEnabled(!bridge); }]];
        [rows addObject:@"Hotkey layout in the game"];
        [@[@"Definitive", @"Classic", @"HD", @"Left-handed"] enumerateObjectsUsingBlock:^(NSString *n, NSUInteger i, BOOL *stop) {
            (void)stop;
            [rows addObject:[self choice:n symbol:@"keyboard" on:[d integerForKey:AoePrefHotkeys] == (NSInteger)i set:^{
                [d setInteger:(NSInteger)i forKey:AoePrefHotkeys];
            }]];
        }];
    }
    UIView *key = self.selectRail.keys.lastObject;
    [self.more show:rows beside:[key convertRect:key.bounds toView:self.window]];
}

- (void)showMore {
    UIWindow *w = self.window;
    if (!w || self.more.superview) return;
    self.more = [[AoeMoreView alloc] initWithFrame:w.bounds];
    [w addSubview:self.more];
    [self fillMore];
    [self.more appear];
}

// --- Gesture guide ---

- (void)showGuide {
    UIWindow *w = self.window;
    if (!w || self.guide.superview) return;
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:AoePrefGuideSeen];
    self.guide = [[AoeGuideView alloc] initWithFrame:w.bounds];
    self.guide.alpha = 0;
    [w addSubview:self.guide];
    [UIView animateWithDuration:0.2 animations:^{ self.guide.alpha = 1; }];
}
@end

static UIView *AoeCard(void) {
    UIView *card = [UIView new];
    card.backgroundColor = [UIColor colorWithRed:0.09 green:0.08 blue:0.07 alpha:0.96];
    card.layer.cornerRadius = 22;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.borderWidth = 1;
    card.layer.borderColor = AoeGold(0.5).CGColor;
    return card;
}

static const CGFloat AoeRowHeight = 52, AoeRowWide = 304;

@implementation AoeMoreRow {
    UIImageView *_check;
}
- (instancetype)initWithTitle:(NSString *)title symbol:(NSString *)symbol {
    if (!(self = [super initWithFrame:CGRectMake(0, 0, AoeRowWide, AoeRowHeight)])) return nil;
    UIImageSymbolConfiguration *size = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightMedium];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:size]];
    icon.tintColor = AoeGold(1);
    icon.contentMode = UIViewContentModeCenter;
    icon.frame = CGRectMake(12, 0, 34, AoeRowHeight);
    UILabel *text = [[UILabel alloc] initWithFrame:CGRectMake(58, 0, AoeRowWide - 58 - 46, AoeRowHeight)];
    text.text = title;
    text.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    text.textColor = AoeInk();
    text.adjustsFontSizeToFitWidth = YES;
    text.minimumScaleFactor = 0.8;
    _check = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark" withConfiguration:size]];
    _check.tintColor = AoeGold(1);
    _check.contentMode = UIViewContentModeCenter;
    _check.frame = CGRectMake(AoeRowWide - 46, 0, 34, AoeRowHeight);
    _check.hidden = YES;
    for (UIView *v in @[icon, text, _check]) { v.userInteractionEnabled = NO; [self addSubview:v]; }
    self.layer.cornerRadius = 14;
    self.layer.cornerCurve = kCACornerCurveContinuous;
    self.isAccessibilityElement = YES;
    self.accessibilityLabel = title;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    return self;
}
- (void)setOn:(BOOL)on {
    _on = on;
    _check.hidden = !on;
    self.accessibilityTraits = UIAccessibilityTraitButton | (on ? UIAccessibilityTraitSelected : 0);
}
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor = highlighted ? AoeGold(0.28) : nil;
}
@end

@implementation AoeMoreView {
    UIView *_card;
}
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.accessibilityViewIsModal = YES;
    _card = AoeCard();
    [self addSubview:_card];
    return self;
}
- (void)show:(NSArray *)rows beside:(CGRect)key {
    [_card.subviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    const CGFloat pad = 8;
    CGFloat y = pad;
    for (id r in rows) {
        if ([r isKindOfClass:NSString.class]) {
            UILabel *head = [[UILabel alloc] initWithFrame:CGRectMake(pad + 14, y + 10, AoeRowWide - 28, 18)];
            head.text = r;
            head.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
            head.textColor = [UIColor colorWithWhite:1 alpha:0.55];
            [_card addSubview:head];
            y += 32;
            continue;
        }
        AoeMoreRow *row = r;
        row.frame = CGRectMake(pad, y, AoeRowWide, AoeRowHeight);
        [row addTarget:self action:@selector(chosen:) forControlEvents:UIControlEventTouchUpInside];
        [_card addSubview:row];
        y += AoeRowHeight;
    }
    CGSize size = CGSizeMake(AoeRowWide + 2 * pad, y + pad);
    CGRect area = CGRectInset(UIEdgeInsetsInsetRect(self.bounds, self.superview.safeAreaInsets), 10, 10);
    BOOL right = CGRectGetMidX(key) > CGRectGetMidX(self.bounds);
    CGFloat x = right ? CGRectGetMinX(key) - 12 - size.width : CGRectGetMaxX(key) + 12;
    // Ends beside the key, and grows out of it.
    _card.bounds = (CGRect){ CGPointZero, size };
    _card.layer.anchorPoint = CGPointMake(right ? 1 : 0, 1);
    _card.layer.position = CGPointMake(right ? x + size.width : x, MAX(MIN(CGRectGetMaxY(key), CGRectGetMaxY(area)), CGRectGetMinY(area) + size.height));
}
- (void)chosen:(AoeMoreRow *)row {
    void (^run)(void) = row.run;
    if (!row.keepsOpen) [self close];
    if (run) run();
}
- (void)appear {
    _card.alpha = 0;
    _card.transform = CGAffineTransformMakeScale(0.85, 0.85);
    [UIView animateWithDuration:0.18 delay:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseOut animations:^{
        self->_card.alpha = 1;
        self->_card.transform = CGAffineTransformIdentity;
    } completion:nil];
}
- (void)close {
    self.userInteractionEnabled = NO;
    [UIView animateWithDuration:0.12 animations:^{ self->_card.alpha = 0; } completion:^(BOOL done) { (void)done; [self removeFromSuperview]; }];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    for (UITouch *t in touches) if (!CGRectContainsPoint(_card.frame, [t locationInView:self])) { [self close]; return; }
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { (void)touches; (void)event; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { (void)touches; (void)event; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { (void)touches; (void)event; }
@end

// Covers the window until it is tapped away, so nothing is ordered by accident while reading.
@implementation AoeGuideView
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    self.accessibilityViewIsModal = YES;
    BOOL selects = AoeDragSelects();
    NSArray<NSArray<NSString *> *> *rows = @[
        @[@"hand.tap", @"Tap", @"Select. With units selected: move, attack, gather, build."],
        selects ? @[@"rectangle.dashed", @"Drag", @"Draw a selection box."]
                : @[@"hand.draw", @"Drag", @"Move the map."],
        @[@"hand.pinch", @"Two fingers", @"Move and zoom the map. A tap cancels or deselects."],
        selects ? @[@"hand.point.up.left", @"Hold", @"Always an order, never a selection: gather point, garrison."]
                : @[@"rectangle.dashed", @"Hold, then drag", @"Draw a selection box."],
        selects ? @[] : @[@"hand.point.up.left", @"Hold, then lift", @"Always an order, never a selection: gather point, garrison."],
        @[@"person.3", @"Tap twice", @"All units of this kind on screen."],
        @[@"questionmark.circle", @"Rest on a button", @"Read what it does without pressing it."],
        @[@"applepencil", @"Apple Pencil", @"Tap to select or order, drag for a box, squeeze for commands."]];
    UIStackView *list = [UIStackView new];
    list.axis = UILayoutConstraintAxisVertical;
    list.spacing = 14;
    UILabel *head = [UILabel new];
    head.text = @"Touch controls";
    head.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    head.textColor = AoeInk();
    [list addArrangedSubview:head];
    for (NSArray<NSString *> *r in rows) {
        if (!r.count) continue;
        UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:r[0]
            withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightMedium]]];
        icon.tintColor = AoeGold(1);
        icon.contentMode = UIViewContentModeCenter;
        [icon.widthAnchor constraintEqualToConstant:34].active = YES;
        UILabel *text = [UILabel new];
        text.numberOfLines = 0;
        NSMutableAttributedString *s = [[NSMutableAttributedString alloc] initWithString:[r[1] stringByAppendingString:@"\n"]
            attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold], NSForegroundColorAttributeName: AoeInk()}];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:r[2]
            attributes:@{NSFontAttributeName: [UIFont systemFontOfSize:15], NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.78]}]];
        text.attributedText = s;
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[icon, text]];
        row.spacing = 14;
        row.alignment = UIStackViewAlignmentCenter;
        [list addArrangedSubview:row];
    }
    UILabel *foot = [UILabel new];
    foot.text = @"Tap anywhere to play. This is always there under More.";
    foot.font = [UIFont systemFontOfSize:13];
    foot.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    [list addArrangedSubview:foot];

    UIView *card = AoeCard();
    card.translatesAutoresizingMaskIntoConstraints = NO;
    list.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:list];
    [self addSubview:card];
    [NSLayoutConstraint activateConstraints:@[
        [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:MIN(520, frame.size.width - 40)],
        [list.topAnchor constraintEqualToAnchor:card.topAnchor constant:26],
        [list.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-24],
        [list.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:26],
        [list.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-26]]];
    return self;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    [UIView animateWithDuration:0.15 animations:^{ self.alpha = 0; } completion:^(BOOL done) { (void)done; [self removeFromSuperview]; }];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { (void)touches; (void)event; }
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { (void)touches; (void)event; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { (void)touches; (void)event; }
@end
