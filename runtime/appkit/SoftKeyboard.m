// Brings up the iPad keyboard when a text field of the game gets the focus and no hardware
// keyboard is attached. Included by WindowViewHost.m.

@interface AoeSoftKeyboard : UIView <UIKeyInput>
@property(nonatomic) BOOL wanted;
@property(nonatomic) CGRect field;          // 0..1 of the game's view, null when not known
@property(nonatomic) CGRect keyboard;       // of the screen
@property(nonatomic, weak) UIView *shifted;
@end

@implementation AoeSoftKeyboard
@synthesize autocorrectionType, spellCheckingType, autocapitalizationType, smartQuotesType, smartDashesType;

+ (void)install {
    static AoeSoftKeyboard *kb;
    if (kb) return;
    kb = [[self alloc] initWithFrame:CGRectZero];
    kb.autocorrectionType = UITextAutocorrectionTypeNo;
    kb.spellCheckingType = UITextSpellCheckingTypeNo;
    kb.autocapitalizationType = UITextAutocapitalizationTypeNone;
    kb.smartQuotesType = UITextSmartQuotesTypeNo;
    kb.smartDashesType = UITextSmartDashesTypeNo;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:kb selector:@selector(focusChanged:) name:AoeTextFocusDidChange object:nil];
    // A tap into a field that still has the focus while the keyboard was put away.
    [nc addObserver:kb selector:@selector(tapped) name:AoeMenuTapped object:nil];
    [nc addObserver:kb selector:@selector(frameChanged:) name:UIKeyboardWillChangeFrameNotification object:nil];
}

- (void)focusChanged:(NSNotification *)n {
    self.wanted = n.object != nil;
    BOOL known = self.wanted && ![n.object isKindOfClass:NSNumber.class];
    self.field = known ? [n.object CGRectValue] : CGRectNull;
    if (!self.wanted) { [self resignFirstResponder]; return; }
    if (self.isFirstResponder) [self makeRoom:0.25];
    else if (!n.userInfo[AoeTextFocusWaits]) [self raise];
}

- (void)tapped {
    AoeGameViewHost *host = (AoeGameViewHost *)AoeKeyWindow.contentView.deHost;
    if (!CGRectIsNull(self.field) && [host isKindOfClass:AoeGameViewHost.class]) {
        AoeVec f = [host fraction:T.start];
        if (!CGRectContainsPoint(CGRectInset(self.field, -0.01, -0.01), CGPointMake(f.x, f.y))) return;
    }
    [self raise];
}

- (void)raise {
    if (!self.wanted || self.isFirstResponder || AoeHardwarePointerActive || GCKeyboard.coalescedKeyboard) return;
    UIView *host = AoeKeyWindow.contentView.deHost;
    if (!host.window) return;
    if (self.superview != host.window) [host.window addSubview:self];
    [self becomeFirstResponder];
}

// Keeps the field above the keyboard. Where it is not known it was just tapped, so it is near the last touch.
- (void)frameChanged:(NSNotification *)n {
    self.keyboard = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    [self makeRoom:[n.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue]];
}

- (void)makeRoom:(NSTimeInterval)duration {
    UIView *host = self.shifted ?: AoeKeyWindow.contentView.deHost;
    UIWindow *w = host.window;
    if (!w) return;
    CGRect kb = [w convertRect:self.keyboard fromCoordinateSpace:w.screen.coordinateSpace];
    CGFloat up = 0;
    if (self.isFirstResponder && kb.size.height > 120 && CGRectIntersectsRect(kb, w.bounds)) {
        CGFloat low = CGRectIsNull(self.field) ? T.start.y - host.transform.ty + 70 : CGRectGetMaxY(self.field) * host.bounds.size.height + 20;
        up = MAX(0, low - CGRectGetMinY(kb));
        up = MIN(up, kb.size.height);
    }
    self.shifted = up > 0 ? host : nil;
    [UIView animateWithDuration:duration
                     animations:^{ host.transform = up > 0 ? CGAffineTransformMakeTranslation(0, -up) : CGAffineTransformIdentity; }];
}

- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }

// Return, Tab and Delete do something, everything else is text.
- (void)pressKey:(unsigned short)key character:(NSString *)s {
    AoePostKeyEvent(key, s, s, 0, YES);
    AoePostKeyEvent(key, s, s, 0, NO);
}
- (void)insertText:(NSString *)text {
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *c, NSRange r, NSRange e, BOOL *stop) {
        (void)r; (void)e; (void)stop;
        if ([c isEqualToString:@"\n"]) [self pressKey:36 character:@"\r"];
        else if ([c isEqualToString:@"\t"]) [self pressKey:48 character:@"\t"];
        else if ([c rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound) AoePostText(c);
    }];
}
- (void)deleteBackward { [self pressKey:51 character:@"\177"]; }
@end
