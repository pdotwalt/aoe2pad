// Thumb rails, touch feedback and touch options. Included by WindowViewHost.m.
// One shared overlay per window; rails exist only during a match and hide while a hardware
// mouse or keyboard is in use.

static NSString *const AoePrefSmartTap = @"Aoe2PadSmartTap";
static NSString *const AoePrefSwapRails = @"Aoe2PadSwapRails";
static NSString *const AoePrefHotkeys = @"Aoe2PadHotkeyLayout";   // 0 definitive, 1 classic, 2 HD, 3 left-handed
static NSString *const AoePrefPanGain = @"Aoe2PadPanGain";

static BOOL AoeSmartTapOn(void) {
    id v = [NSUserDefaults.standardUserDefaults objectForKey:AoePrefSmartTap];
    return v ? [v boolValue] : YES;
}
static CGFloat AoePanGain(void) {
    double v = [NSUserDefaults.standardUserDefaults doubleForKey:AoePrefPanGain];
    return v > 0 ? v : 1.2;
}

// --- Virtual keys with modifiers ---

static const NSUInteger AoeFlagShift = 1UL << 17, AoeFlagControl = 1UL << 18;

typedef struct { unsigned short key; unichar ch; NSUInteger flags; } AoeHotkey;

static void AoeTapHotkey(AoeHotkey k) {
    NSString *s = [NSString stringWithCharacters:&k.ch length:1];
    BOOL ctrl = (k.flags & AoeFlagControl) != 0;
    if (ctrl) atomic_store(&AoeVirtualKeyHeld[59], 1);
    atomic_store(&AoeVirtualKeyHeld[k.key], 1);
    AoePostKeyEvent(k.key, s, s, k.flags, YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        atomic_store(&AoeVirtualKeyHeld[k.key], 0);
        AoePostKeyEvent(k.key, s, s, k.flags, NO);
        if (ctrl) atomic_store(&AoeVirtualKeyHeld[59], 0);
    });
}

typedef NS_ENUM(NSInteger, AoeRailAction) {
    AoeRailOrder, AoeRailQueue, AoeRailAttackMove, AoeRailStop,
    AoeRailIdle, AoeRailTown, AoeRailArmy, AoeRailGroup1, AoeRailGroup2, AoeRailGroup3, AoeRailMore,
    AoeRailPatrol, AoeRailIdleArmy, AoeRailGameMenu
};

// Default bindings of the game's four hotkey layouts (resources/_common/dat/hotkeys.json).
static AoeHotkey AoeHotkeyFor(AoeRailAction a) {
    NSInteger l = [NSUserDefaults.standardUserDefaults integerForKey:AoePrefHotkeys];
    if (l < 0 || l > 3) l = 0;
    switch (a) {
        case AoeRailAttackMove: { AoeHotkey k[] = {{15,'r',0},{48,'\t',0},{48,'\t',0},{31,'o',0}}; return k[l]; }
        case AoeRailStop:       { AoeHotkey k[] = {{5,'g',0},{1,'s',0},{3,'f',0},{38,'j',0}}; return k[l]; }
        case AoeRailPatrol:     { AoeHotkey k[] = {{12,'q',0},{6,'z',0},{12,'q',0},{16,'y',0}}; return k[l]; }
        case AoeRailIdle:       return l == 3 ? (AoeHotkey){9,'v',0} : (AoeHotkey){47,'.',0};
        case AoeRailTown:       return l == 3 ? (AoeHotkey){5,'g',0} : (AoeHotkey){4,'h',0};
        case AoeRailArmy:       return (AoeHotkey){43,',',AoeFlagControl};
        case AoeRailIdleArmy:   return (AoeHotkey){43,',',AoeFlagShift};
        case AoeRailGroup1:     return (AoeHotkey){18,'1',0};
        case AoeRailGroup2:     return (AoeHotkey){19,'2',0};
        case AoeRailGroup3:     return (AoeHotkey){20,'3',0};
        default:                return (AoeHotkey){109,0xF70D,0};
    }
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
                 [UIColor colorWithWhite:1 alpha:0.85];
    CGFloat r = kind == AoeFeedbackSelect ? 18 : 28;
    CAShapeLayer *ring = [CAShapeLayer layer];
    ring.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-r, -r, 2 * r, 2 * r)].CGPath;
    ring.position = pt;
    ring.fillColor = nil;
    ring.strokeColor = c.CGColor;
    ring.lineWidth = kind == AoeFeedbackSelect ? 2 : 3;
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
    g.duration = 0.28;
    g.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [CATransaction begin];
    [CATransaction setCompletionBlock:^{ [ring removeFromSuperlayer]; }];
    [ring addAnimation:g forKey:@"ripple"];
    [CATransaction commit];
}

// --- Rails ---

static BOOL AoeOrderLatched, AoeOrderKeyDown, AoeQueueLatched, AoeQueueKeyDown;
static NSTimeInterval AoeCommandArmedUntil;
static BOOL AoeCommandIsTargeted;       // from a rail key that always wants a target
static double AoeZoomEstimate = 1.0;

static BOOL AoeOrderActive(void) { return AoeOrderLatched || AoeOrderKeyDown; }
static BOOL AoeCommandPending(void) { return CACurrentMediaTime() < AoeCommandArmedUntil; }
static BOOL AoeCommandNeedsTarget(void) { return AoeCommandIsTargeted && AoeCommandPending(); }
static void AoeArmCommand(NSTimeInterval seconds, BOOL targeted) {
    AoeCommandArmedUntil = CACurrentMediaTime() + seconds;
    AoeCommandIsTargeted = targeted;
}

static void AoeSyncQueueModifier(void) {
    BOOL on = AoeQueueLatched || AoeQueueKeyDown;
    AoeVirtualModifiers = on ? AoeFlagShift : 0;
    atomic_store(&AoeVirtualKeyHeld[56], on ? 1 : 0);
}

@interface AoeRailButton : UIButton
@property(nonatomic) AoeRailAction action;
@property(nonatomic) NSTimeInterval downAt;
@property(nonatomic) BOOL held;
@end
@implementation AoeRailButton
- (BOOL)pointInside:(CGPoint)p withEvent:(UIEvent *)e {
    (void)e;
    return CGRectContainsPoint(CGRectInset(self.bounds, -4, -4), p);   // no dead gaps between keys
}
@end

@interface AoeRail : UIView
@property(nonatomic, strong) NSArray<AoeRailButton *> *keys;
@end
@implementation AoeRail
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    UIView *v = [super hitTest:p withEvent:e];
    return v == self ? nil : v;
}
@end

@interface AoeTouchHUD : NSObject
@property(nonatomic, strong) AoeRail *commandRail, *selectRail;
@property(nonatomic, weak) UIWindow *window;
@end

static const CGFloat AoeKeySize = 54, AoeKeyGap = 8;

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
    UIColor *ink = [UIColor colorWithRed:0.97 green:0.90 blue:0.74 alpha:1];
    UIImage *img = [UIImage systemImageNamed:symbol
        withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold]];
    UIImageView *iv = [[UIImageView alloc] initWithImage:img];
    iv.tintColor = ink;
    iv.contentMode = UIViewContentModeCenter;
    iv.frame = CGRectMake(0, 5, AoeKeySize, 27);
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(1, 34, AoeKeySize - 2, 13)];
    l.text = title;
    l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    l.textColor = ink;
    l.adjustsFontSizeToFitWidth = YES;
    [b addSubview:iv];
    [b addSubview:l];
    b.layer.cornerRadius = 14;
    b.layer.cornerCurve = kCACornerCurveContinuous;
    b.layer.borderWidth = 1;
    if (a == AoeRailMore) {
        b.menu = [self moreMenu];
        b.showsMenuAsPrimaryAction = YES;
    } else {
        [b addTarget:self action:@selector(keyDown:) forControlEvents:UIControlEventTouchDown];
        [b addTarget:self action:@selector(keyUp:)
            forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    }
    return b;
}

- (AoeRail *)railWithKeys:(NSArray<AoeRailButton *> *)keys {
    CGFloat h = keys.count * AoeKeySize + (keys.count - 1) * AoeKeyGap;
    AoeRail *r = [[AoeRail alloc] initWithFrame:CGRectMake(0, 0, AoeKeySize, h)];
    r.multipleTouchEnabled = YES;
    r.keys = keys;
    [keys enumerateObjectsUsingBlock:^(AoeRailButton *b, NSUInteger i, BOOL *stop) {
        (void)stop;
        b.frame = CGRectMake(0, i * (AoeKeySize + AoeKeyGap), AoeKeySize, AoeKeySize);
        [r addSubview:b];
    }];
    return r;
}

- (void)attachTo:(UIWindow *)w {
    if (!self.commandRail) {
        self.commandRail = [self railWithKeys:@[
            [self key:AoeRailOrder symbol:@"hand.tap.fill" title:@"Order"],
            [self key:AoeRailQueue symbol:@"plus.square.on.square" title:@"Queue"],
            [self key:AoeRailAttackMove symbol:@"scope" title:@"Attack"],
            [self key:AoeRailStop symbol:@"stop.fill" title:@"Stop"]]];
        self.selectRail = [self railWithKeys:@[
            [self key:AoeRailIdle symbol:@"zzz" title:@"Idle"],
            [self key:AoeRailTown symbol:@"house.fill" title:@"Town"],
            [self key:AoeRailArmy symbol:@"shield.fill" title:@"Army"],
            [self key:AoeRailGroup1 symbol:@"1.circle" title:@"Group"],
            [self key:AoeRailGroup2 symbol:@"2.circle" title:@"Group"],
            [self key:AoeRailGroup3 symbol:@"3.circle" title:@"Group"],
            [self key:AoeRailMore symbol:@"ellipsis" title:@"More"]]];
    }
    if (self.commandRail.superview != w) {
        self.window = w;
        [w addSubview:self.commandRail];
        [w addSubview:self.selectRail];
    }
}

- (void)layout {
    UIWindow *w = self.window;
    if (!w) return;
    BOOL swap = [NSUserDefaults.standardUserDefaults boolForKey:AoePrefSwapRails];
    CGFloat inset = 10 + AoeKeySize / 2;
    CGFloat left = w.safeAreaInsets.left + inset;
    CGFloat right = w.bounds.size.width - w.safeAreaInsets.right - inset;
    CGFloat y = w.bounds.size.height * 0.52;        // where thumbs rest, clear of the HUD
    self.commandRail.center = CGPointMake(swap ? right : left, y);
    self.selectRail.center = CGPointMake(swap ? left : right, y);
}

- (void)refreshInWindow:(UIWindow *)w {
    BOOL force = [NSUserDefaults.standardUserDefaults boolForKey:@"Aoe2PadAlwaysShowTouchStrip"];
    BOOL show = AoeMatchActive() && (!AoeHardwarePointerActive || force);
    if (show && w) [self attachTo:w];
    if (!show) {
        AoeOrderLatched = AoeOrderKeyDown = AoeQueueLatched = AoeQueueKeyDown = NO;
        AoeSyncQueueModifier();
        if (!AoeMatchActive()) AoeZoomEstimate = 1.0;
    }
    self.commandRail.hidden = self.selectRail.hidden = !show;
    if (!show || !self.window) return;
    [self layout];
    [self.window bringSubviewToFront:self.commandRail];
    [self.window bringSubviewToFront:self.selectRail];
    [self refreshKeys];
}

- (void)refreshKeys {
    for (AoeRailButton *b in [self.commandRail.keys arrayByAddingObjectsFromArray:self.selectRail.keys]) {
        BOOL on = b.held || (b.action == AoeRailOrder && AoeOrderActive()) ||
                  (b.action == AoeRailQueue && AoeVirtualModifiers != 0);
        // Plain translucent fills: a live blur over a 120 Hz Metal layer costs GPU time.
        b.backgroundColor = on ? [UIColor colorWithRed:0.72 green:0.45 blue:0.12 alpha:0.95]
                               : [UIColor colorWithRed:0.10 green:0.09 blue:0.08 alpha:0.66];
        b.layer.borderColor = [UIColor colorWithRed:0.88 green:0.71 blue:0.40 alpha:on ? 1 : 0.45].CGColor;
    }
}

- (void)keyDown:(AoeRailButton *)b {
    b.held = YES;
    b.downAt = CACurrentMediaTime();
    switch (b.action) {
        case AoeRailOrder: AoeOrderKeyDown = YES; break;
        case AoeRailQueue: AoeQueueKeyDown = YES; AoeSyncQueueModifier(); break;
        case AoeRailGroup1: case AoeRailGroup2: case AoeRailGroup3: {
            NSTimeInterval at = b.downAt;       // hold assigns; decided on a timer so it needs no lift
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (!b.held || b.downAt != at) return;
                b.held = NO;
                AoeHotkey k = AoeHotkeyFor(b.action);
                k.flags |= AoeFlagControl;
                AoeTapHotkey(k);
                AoeRipple(self.window, [b convertPoint:CGPointMake(AoeKeySize / 2, AoeKeySize / 2) toView:self.window],
                          AoeFeedbackOrder);
                [self refreshKeys];
            });
            break;
        }
        case AoeRailMore: break;
        default:
            AoeTapHotkey(AoeHotkeyFor(b.action));      // fire on touch-down
            if (b.action == AoeRailAttackMove) AoeArmCommand(8, YES);
            else if (b.action != AoeRailStop) { AoeMaybeSelected = YES; AoePencilOrderArmed = YES; AoeCommandArmedUntil = 0; }
            break;
    }
    [self refreshKeys];
}

- (void)keyUp:(AoeRailButton *)b {
    BOOL quick = CACurrentMediaTime() - b.downAt < 0.25;
    BOOL wasHeld = b.held;
    b.held = NO;
    switch (b.action) {
        case AoeRailOrder:
            AoeOrderKeyDown = NO;
            // Quick tap latches for one order; a hold lasts as long as the thumb.
            AoeOrderLatched = quick && !AoeOrderLatched;
            break;
        case AoeRailQueue:
            AoeQueueKeyDown = NO;
            AoeQueueLatched = quick && !AoeQueueLatched;
            AoeSyncQueueModifier();
            break;
        case AoeRailGroup1: case AoeRailGroup2: case AoeRailGroup3:
            if (wasHeld) {
                AoeTapHotkey(AoeHotkeyFor(b.action));
                AoeMaybeSelected = AoePencilOrderArmed = YES;
                AoeCommandArmedUntil = 0;
            }
            break;
        default: break;
    }
    [self refreshKeys];
}

- (void)orderIssued {
    if (!AoeOrderLatched) return;
    AoeOrderLatched = NO;
    [self refreshKeys];
}

- (UIAction *)option:(NSString *)title on:(BOOL)on set:(void (^)(void))set {
    __weak AoeTouchHUD *ws = self;
    UIAction *a = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(UIAction *x) {
        (void)x;
        set();
        AoeTouchHUD *s = ws;
        s.selectRail.keys.lastObject.menu = [s moreMenu];
        [s layout];
    }];
    a.state = on ? UIMenuElementStateOn : UIMenuElementStateOff;
    return a;
}

- (UIAction *)command:(NSString *)title symbol:(NSString *)symbol action:(AoeRailAction)action {
    return [UIAction actionWithTitle:title image:[UIImage systemImageNamed:symbol] identifier:nil handler:^(UIAction *x) {
        (void)x;
        if (action == AoeRailGameMenu) AoeMenuOpen = YES;
        if (action == AoeRailPatrol) AoeArmCommand(8, YES);
        AoeTapHotkey(AoeHotkeyFor(action));
    }];
}

- (UIMenu *)moreMenu {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    BOOL smart = AoeSmartTapOn(), swap = [d boolForKey:AoePrefSwapRails];
    NSMutableArray *speeds = [NSMutableArray array], *layouts = [NSMutableArray array];
    for (NSArray *s in @[@[@"Slow", @0.8], @[@"Normal", @1.2], @[@"Fast", @1.8]]) {
        [speeds addObject:[self option:s[0] on:fabs(AoePanGain() - [s[1] doubleValue]) < 0.01 set:^{
            [d setDouble:[s[1] doubleValue] forKey:AoePrefPanGain];
        }]];
    }
    [@[@"Definitive", @"Classic", @"HD", @"Left-handed"] enumerateObjectsUsingBlock:^(NSString *n, NSUInteger i, BOOL *stop) {
        (void)stop;
        [layouts addObject:[self option:n on:[d integerForKey:AoePrefHotkeys] == (NSInteger)i set:^{
            [d setInteger:(NSInteger)i forKey:AoePrefHotkeys];
        }]];
    }];
    UIMenu *options = [UIMenu menuWithTitle:@"Touch options" image:[UIImage systemImageNamed:@"slider.horizontal.3"]
                                 identifier:nil options:0 children:@[
        [self option:@"Smart tap" on:smart set:^{ [d setBool:!smart forKey:AoePrefSmartTap]; }],
        [self option:@"Swap sides" on:swap set:^{ [d setBool:!swap forKey:AoePrefSwapRails]; }],
        [UIMenu menuWithTitle:@"Pan speed" children:speeds],
        [UIMenu menuWithTitle:@"Hotkey layout in game" children:layouts]]];
    return [UIMenu menuWithTitle:@"" children:@[
        [self command:@"Patrol" symbol:@"arrow.left.arrow.right" action:AoeRailPatrol],
        [self command:@"Idle army" symbol:@"shield" action:AoeRailIdleArmy],
        options,
        [self command:@"Game menu" symbol:@"gearshape" action:AoeRailGameMenu]]];
}
@end
