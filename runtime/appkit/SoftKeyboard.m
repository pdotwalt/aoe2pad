// Brings up the iPad keyboard when a text field of the game gets the focus and no hardware
// keyboard is attached. Included by WindowViewHost.m.

@interface AoeSoftKeyboard : UIView <UIKeyInput>
@property(nonatomic) BOOL wanted;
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
    [nc addObserver:kb selector:@selector(raise) name:AoeMenuTapped object:nil];
    [nc addObserver:kb selector:@selector(frameChanged:) name:UIKeyboardWillChangeFrameNotification object:nil];
}

- (void)focusChanged:(NSNotification *)n {
    self.wanted = n.object != nil;
    if (!self.wanted) { [self resignFirstResponder]; return; }
    [self raise];
}

- (void)raise {
    if (!self.wanted || self.isFirstResponder || AoeHardwarePointerActive || GCKeyboard.coalescedKeyboard) return;
    UIView *host = AoeKeyWindow.contentView.deHost;
    if (!host.window) return;
    if (self.superview != host.window) [host.window addSubview:self];
    [self becomeFirstResponder];
}

// The field was just tapped, so it is near the last touch: keep that spot above the keyboard.
- (void)frameChanged:(NSNotification *)n {
    UIView *host = self.shifted ?: AoeKeyWindow.contentView.deHost;
    UIWindow *w = host.window;
    if (!w) return;
    CGRect kb = [w convertRect:[n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue] fromCoordinateSpace:w.screen.coordinateSpace];
    CGFloat up = 0;
    if (self.isFirstResponder && kb.size.height > 120 && CGRectIntersectsRect(kb, w.bounds)) {
        up = MAX(0, T.start.y - host.transform.ty + 70 - CGRectGetMinY(kb));
        up = MIN(up, kb.size.height);
    }
    self.shifted = up > 0 ? host : nil;
    [UIView animateWithDuration:[n.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue]
                     animations:^{ host.transform = up > 0 ? CGAffineTransformMakeTranslation(0, -up) : CGAffineTransformIdentity; }];
}

- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }

static NSDictionary<NSString *, NSNumber *> *AoeKeysByCharacter(void) {     // value: Mac key, +256 with Shift
    static NSMutableDictionary *map;
    if (map) return map;
    map = [NSMutableDictionary dictionary];
    for (NSInteger hid = 4; hid <= 56; hid++) for (int shift = 1; shift >= 0; shift--) {
        unsigned short key;
        NSString *plain, *text;
        if (AoeMapHardwareKey(hid, shift, &key, &plain, &text)) map[text] = @(key + (shift && ![text isEqualToString:plain] ? 256 : 0));
    }
    return map;
}

- (void)type:(NSString *)s {
    NSNumber *k = AoeKeysByCharacter()[s];
    unsigned short key = k ? k.unsignedShortValue & 255 : 127;      // no such key: the text counts
    NSUInteger flags = k && k.integerValue >= 256 ? 1UL << 17 : 0;
    AoePostKeyEvent(key, s, s.lowercaseString, flags, YES);
    AoePostKeyEvent(key, s, s.lowercaseString, flags, NO);
}
- (void)insertText:(NSString *)text {
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *c, NSRange r, NSRange e, BOOL *stop) {
        (void)r; (void)e; (void)stop;
        [self type:[c isEqualToString:@"\n"] ? @"\r" : c];
    }];
}
- (void)deleteBackward { [self type:@"\177"]; }
@end
