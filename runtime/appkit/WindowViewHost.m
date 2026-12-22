// Hardware-first NSWindow / NSView -> UIKit UIView + CAMetalLayer host.
// Dual first-class input:
//   1. Hardware Mouse + Trackpad + Keyboard (GCMouse + UIKit indirect pointer + GCKeyboard)
//      with ZERO artificial click delay and auto-hiding touch HUD strip.
//   2. Direct Touch + Apple Pencil (two-finger tap right-click, calibrated 2/3-finger
//      map drag, pinch zoom, sticky Pencil orders + double-tap/squeeze deselect).
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include "AoeCompat.h"
#include "RenderScale.h"
#include "HardwareKeyMapping.h"

@class NSWindow, AoeTrackingController;
extern id AoeUIKitScreenObject(UIScreen *screen);
extern void AoeUIKitSetPointerPosition(CGPoint point);
extern CGPoint AoeUIKitPointerPosition(void);
extern void AoeUIKitPinPointer(CGPoint windowPoint, NSTimeInterval seconds);
extern void AoeArmUserPaste(void);
extern void AoeSetHardwareCursorVisible(BOOL visible);

@protocol AoeMouseEventProto
@property(nonatomic) NSUInteger type, modifierFlags;
@property(nonatomic) CGPoint locationInWindow;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic) NSInteger windowNumber, buttonNumber, clickCount, eventNumber;
@property(nonatomic) CGFloat deltaX, deltaY, scrollingDeltaY;
@property(nonatomic) float pressure;
@property(nonatomic, weak) id window;
@property(nonatomic) unsigned short keyCode;
@property(nonatomic, copy) NSString *characters, *charactersIgnoringModifiers;
@property(nonatomic, getter=isARepeat) BOOL ARepeat;
@property(nonatomic, strong) id trackingArea;
@end

static BOOL AoeMatchActive(void) {
    static int (*fn)(void);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = dlsym(RTLD_DEFAULT, "AoeGameMatchActive"); });
    return fn && fn();
}

static BOOL AoeHasHandler(Class cls, SEL sel) {
    for (; cls; cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        BOOL found = NO;
        for (unsigned i = 0; i < count; i++) {
            if (method_getName(methods[i]) == sel) { found = YES; break; }
        }
        free(methods);
        if (found) return YES;
    }
    return NO;
}

// --- Key & Virtual Key State ---

static __weak NSWindow *AoeKeyWindow, *AoeMainWindow;
static NSHashTable<NSWindow *> *AoeWindows;
static NSInteger AoeNextWindowNumber = 1;
_Atomic unsigned char AoeVirtualKeyHeld[128];

__attribute__((visibility("default")))
bool AoeVirtualKeyIsHeld(uint16_t key) {
    return key < 128 && atomic_load(&AoeVirtualKeyHeld[key]);
}

static void AoePostKeyEvent(unsigned short macKey, NSString *chars, NSString *plain, NSUInteger flags, BOOL pressed) {
    NSTimeInterval ts = NSProcessInfo.processInfo.systemUptime;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *w = AoeKeyWindow;
        if (!w) return;
        id<AoeMouseEventProto> ev = [NSClassFromString(@"NSEvent") new];
        ev.type = pressed ? 10 : 11;
        ev.keyCode = macKey;
        ev.characters = chars;
        ev.charactersIgnoringModifiers = plain;
        ev.modifierFlags = flags | ((chars.length && [chars characterAtIndex:0] >= 0xF700) ? (1UL << 23) : 0);
        ev.timestamp = ts;
        ev.window = w;
        id app = ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"NSApplication"), sel_registerName("sharedApplication"));
        ((void (*)(id, SEL, id, BOOL))objc_msgSend)(app, sel_registerName("postEvent:atStart:"), ev, NO);
    });
}

static void AoePostVirtualKey(unsigned short macKey, NSString *chars, BOOL pressed) {
    if (macKey < 128) atomic_store(&AoeVirtualKeyHeld[macKey], pressed ? 1 : 0);
    AoePostKeyEvent(macKey, chars, chars, 0, pressed);
}

// --- Shared Touch/Overlay State ---

static BOOL AoeGlobalOrderMode;
static BOOL AoePencilOrderArmed;
static BOOL AoeMenuOpen;
static BOOL AoeMaybeSelected;
static BOOL AoeHardwarePointerActive;
static const NSTimeInterval AoeTwoFingerWindow = 0.40;

@interface AoeGameViewHost : UIView <UIGestureRecognizerDelegate>
@property(nonatomic, strong) CALayer *gameLayer;
@property(nonatomic, weak) id originalView;
@property(nonatomic, strong) UITouch *activeTouch;
@property(nonatomic) NSInteger activeClickCount;
@property(nonatomic) UIEventButtonMask activeButtonMask;
@property(nonatomic) CGPoint prevPoint;
@property(nonatomic, strong) UIButton *orderButton;
@property(nonatomic, strong) NSArray<UIButton *> *shortcutButtons;
@property(nonatomic) BOOL pendingDefer, pendingIsPencil, dragging, forceSecondary, overrideActive;
@property(nonatomic) CGPoint startPoint, overridePoint;
@property(nonatomic) NSTimeInterval startTime, lastDragSent, lastClickTime;
@property(nonatomic) CGPoint lastClickPoint;
@property(nonatomic) NSInteger lastClickCount;
@property(nonatomic, strong) NSTimer *zoomTimer;
@property(nonatomic, weak) UIGestureRecognizer *zoomPinch, *mapPan;
@property(nonatomic) BOOL twoFingerCandidate, twoFingerFailed;
@property(nonatomic) CGPoint twoFingerPoint;
@property(nonatomic) NSTimeInterval twoFingerStart;
@property(nonatomic) NSUInteger twoFingerCount;
@property(nonatomic, strong) NSMutableDictionary<NSValue *, NSValue *> *twoFingerStarts;
- (void)refreshSideStripVisibility;
- (void)refreshOrderButton;
- (void)dispatchMouse:(NSUInteger)type point:(CGPoint)point wheel:(CGFloat)wheel;
@end

@interface AoeGameViewHost (Gestures)
- (void)installGestures;
@end

static NSHashTable<AoeGameViewHost *> *AoeHosts;

static void AoeRefreshAllOrderButtons(void) {
    for (AoeGameViewHost *h in AoeHosts.allObjects) [h refreshOrderButton];
}

static void AoeSetHardwareInputMode(BOOL hwActive) {
    if (AoeHardwarePointerActive == hwActive) return;
    AoeHardwarePointerActive = hwActive;
    AoeSetHardwareCursorVisible(hwActive);
    for (AoeGameViewHost *h in AoeHosts.allObjects) [h refreshSideStripVisibility];
}

// --- GCKeyboard & GCMouse (Middle Button / Auxiliary Mouse Buttons) ---

static void AoeConnectKeyboard(void) {
    GCKeyboardInput *kb = GCKeyboard.coalescedKeyboard.keyboardInput;
    if (!kb) return;
    kb.keyChangedHandler = ^(GCKeyboardInput *input, GCControllerButtonInput *btn, GCKeyCode code, BOOL pressed) {
        (void)btn;
        if (pressed) dispatch_async(dispatch_get_main_queue(), ^{ AoeSetHardwareInputMode(YES); });
        NSUInteger flags = 0;
        if ([input buttonForKeyCode:225].isPressed || [input buttonForKeyCode:229].isPressed) flags |= 1UL << 17;
        if ([input buttonForKeyCode:224].isPressed || [input buttonForKeyCode:228].isPressed) flags |= 1UL << 18;
        if ([input buttonForKeyCode:226].isPressed || [input buttonForKeyCode:230].isPressed) flags |= 1UL << 19;
        if ([input buttonForKeyCode:227].isPressed || [input buttonForKeyCode:231].isPressed) flags |= 1UL << 20;
        unsigned short macKey;
        NSString *plain, *chars;
        if (!AoeMapHardwareKey(code, (flags & (1UL << 17)) != 0, &macKey, &plain, &chars)) return;
        if (pressed && (flags & (1UL << 20)) && [plain isEqualToString:@"v"]) AoeArmUserPaste();
        AoePostKeyEvent(macKey, chars, plain, flags, pressed);
    };
}

static void AoeConnectMouse(void) {
    GCMouseInput *mouse = GCMouse.current.mouseInput;
    if (!mouse) return;
    // UIKit delivers left/right clicks & pointer position cleanly via indirect touches;
    // GCMouse fills the missing middle-mouse button (map drag/pan in RTS).
    mouse.middleButton.pressedChangedHandler = ^(GCControllerButtonInput *btn, float value, BOOL pressed) {
        (void)btn; (void)value;
        dispatch_async(dispatch_get_main_queue(), ^{
            AoeSetHardwareInputMode(YES);
            AoeGameViewHost *host = AoeHosts.allObjects.lastObject;
            if (!host || !host.window) return;
            CGPoint global = AoeUIKitPointerPosition();
            CGPoint pt = [host.window convertPoint:global fromCoordinateSpace:host.window.screen.coordinateSpace];
            [host dispatchMouse:(pressed ? 25 : 26) point:pt wheel:0];
        });
    };
}

static void AoeInstallHardwareControllers(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:GCKeyboardDidConnectNotification object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) { (void)n; AoeConnectKeyboard(); }];
        [NSNotificationCenter.defaultCenter addObserverForName:GCMouseDidConnectNotification object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) { (void)n; AoeConnectMouse(); }];
        AoeConnectKeyboard();
        AoeConnectMouse();
    });
}

// --- AoeGameViewHost ---

@implementation AoeGameViewHost
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        if (!AoeHosts) AoeHosts = [NSHashTable weakObjectsHashTable];
        [AoeHosts addObject:self];
        [self buildSideStrip];
        [self installGestures];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(refreshSideStripVisibility)
                                                   name:@"AoeMatchActiveDidChange" object:nil];
    }
    return self;
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)buildSideStrip {
    _orderButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [_orderButton addTarget:self action:@selector(toggleOrderMode:) forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_orderButton];

    NSArray *titles = @[@"IDLE", @"TOWN", @"ZOOM +", @"ZOOM −", @"MENU"];
    NSMutableArray<UIButton *> *arr = [NSMutableArray array];
    for (NSUInteger i = 0; i < titles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.tag = (NSInteger)i;
        [b setTitle:titles[i] forState:UIControlStateNormal];
        [b addTarget:self action:@selector(tapShortcut:) forControlEvents:UIControlEventTouchUpInside];
        if (i == 2 || i == 3) {
            [b addTarget:self action:@selector(zoomHoldBegan:) forControlEvents:UIControlEventTouchDown];
            [b addTarget:self action:@selector(zoomHoldEnded:)
                forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        }
        [self addSubview:b];
        [arr addObject:b];
    }
    _shortcutButtons = arr;

    for (UIButton *b in [@[_orderButton] arrayByAddingObjectsFromArray:arr]) {
        [b setTitleColor:[UIColor colorWithRed:0.98 green:0.85 blue:0.56 alpha:1] forState:UIControlStateNormal];
        b.backgroundColor = [UIColor colorWithRed:0.38 green:0.055 blue:0.035 alpha:0.92];
        b.layer.borderColor = [UIColor colorWithRed:0.75 green:0.55 blue:0.23 alpha:1].CGColor;
        b.layer.borderWidth = 1.5;
        b.layer.cornerRadius = 3;
        b.titleLabel.font = [UIFont fontWithName:@"Georgia-Bold" size:13] ?: [UIFont boldSystemFontOfSize:13];
    }
    [self refreshOrderButton];
    [self refreshSideStripVisibility];
}

- (void)refreshSideStripVisibility {
    // Only show touch shortcuts inside an active match (never on boot/loading or main menu),
    // and auto-hide when using hardware mouse/keyboard unless forced on in Settings.
    BOOL forceShow = [NSUserDefaults.standardUserDefaults boolForKey:@"Aoe2PadAlwaysShowTouchStrip"];
    BOOL inMatch = AoeMatchActive();
    BOOL hide = !inMatch || (AoeHardwarePointerActive && !forceShow);
    self.orderButton.hidden = hide;
    for (UIButton *b in self.shortcutButtons) b.hidden = hide;
}

- (void)refreshOrderButton {
    [self.orderButton setTitle:(AoeGlobalOrderMode ? @"CANCEL" : @"R-CLICK") forState:UIControlStateNormal];
}

- (void)toggleOrderMode:(UIButton *)sender {
    (void)sender;
    AoeGlobalOrderMode = !AoeGlobalOrderMode;
    AoeRefreshAllOrderButtons();
}

- (void)zoomHoldBegan:(UIButton *)b {
    CGFloat wheel = (b.tag == 2) ? 1 : -1;
    CGPoint c = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
    [self dispatchMouse:22 point:c wheel:wheel];
    [self.zoomTimer invalidate];
    __weak AoeGameViewHost *weakSelf = self;
    self.zoomTimer = [[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:0.30]
                                              interval:0.10 repeats:YES block:^(NSTimer *t) {
        AoeGameViewHost *h = weakSelf;
        if (!h) { [t invalidate]; return; }
        [h dispatchMouse:22 point:c wheel:wheel];
    }];
    [NSRunLoop.mainRunLoop addTimer:self.zoomTimer forMode:NSRunLoopCommonModes];
}
- (void)zoomHoldEnded:(UIButton *)b { (void)b; [self.zoomTimer invalidate]; self.zoomTimer = nil; }

- (void)tapShortcut:(UIButton *)b {
    if (b.tag == 2 || b.tag == 3) return;
    if (b.tag == 4 && AoeMenuOpen) {
        AoeMenuOpen = NO;
        AoeGlobalOrderMode = NO;
        AoeRefreshAllOrderButtons();
        AoePostVirtualKey(53, @"\e", YES);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            AoePostVirtualKey(53, @"\e", NO);
        });
        return;
    }
    if (b.tag == 4) AoeMenuOpen = YES;
    unsigned short key = (b.tag == 0) ? 47 : (b.tag == 1) ? 4 : 109; // '.' / 'h' / F10
    NSString *ch = (b.tag == 0) ? @"." : (b.tag == 1) ? @"h" : @"\uF70D";
    AoeGlobalOrderMode = NO;
    AoeRefreshAllOrderButtons();
    AoePencilOrderArmed = (b.tag == 0 || b.tag == 1);
    if (b.tag == 0 || b.tag == 1) AoeMaybeSelected = YES;
    AoePostVirtualKey(key, ch, YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        AoePostVirtualKey(key, ch, NO);
    });
}

- (BOOL)canBecomeFirstResponder { return YES; }

- (void)dispatchMouse:(NSUInteger)type point:(CGPoint)point wheel:(CGFloat)wheel {
    id owner = self.originalView;
    if (!owner) return;
    id window = ((id (*)(id, SEL))objc_msgSend)(owner, sel_registerName("window"));
    if (!window) return;
    id content = ((id (*)(id, SEL))objc_msgSend)(window, sel_registerName("contentView"));
    UIView *contentHost = ((id (*)(id, SEL))objc_msgSend)(content, sel_registerName("deHost"));
    CGPoint local = [self convertPoint:point toView:contentHost];

    id<AoeMouseEventProto> ev = [NSClassFromString(@"NSEvent") new];
    ev.type = type;
    ev.window = window;
    ev.windowNumber = ((NSInteger (*)(id, SEL))objc_msgSend)(window, sel_registerName("windowNumber"));
    ev.timestamp = NSProcessInfo.processInfo.systemUptime;
    ev.clickCount = (type == 5) ? 0 : MAX(self.activeClickCount, 1);
    BOOL secondary = (type == 3 || type == 4 || type == 7);
    BOOL other = (type == 25 || type == 26 || type == 27);
    ev.buttonNumber = secondary ? 1 : other ? 2 : 0;
    ev.pressure = (type == 1 || type == 3 || type == 6 || type == 7 || type == 25 || type == 27) ? 1.0f : 0.0f;
    ev.locationInWindow = CGPointMake(local.x - contentHost.bounds.origin.x,
                                      CGRectGetMaxY(contentHost.bounds) - local.y);
    if (type == 6 || type == 7 || type == 27) {
        ev.deltaX = point.x - self.prevPoint.x;
        ev.deltaY = point.y - self.prevPoint.y;
    }
    self.prevPoint = point;
    if (type == 22) {
        ev.deltaY = wheel;
        ev.scrollingDeltaY = wheel;
    }
    static NSInteger seq = 0;
    ev.eventNumber = ++seq;

    id app = ((id (*)(id, SEL))objc_msgSend)(NSClassFromString(@"NSApplication"), sel_registerName("sharedApplication"));
    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(app, sel_registerName("postEvent:atStart:"), ev, NO);
}

- (void)sendTouchMouse:(NSUInteger)type touch:(UITouch *)touch cancelled:(BOOL)cancelled {
    BOOL secondary = (self.forceSecondary || AoeGlobalOrderMode ||
                      (self.activeButtonMask & UIEventButtonMaskSecondary)) &&
                     (type == 1 || type == 2 || type == 6);
    NSUInteger evType = (type == 1) ? (secondary ? 3 : 1) :
                        (type == 2) ? (secondary ? 4 : 2) :
                        (type == 6) ? (secondary ? 7 : 6) : type;
    CGPoint pt = cancelled ? CGPointMake(-100, -100) :
                 self.overrideActive ? [self convertPoint:self.overridePoint fromView:self.window] :
                 [touch locationInView:self];
    [self dispatchMouse:evType point:pt wheel:0];
}

- (NSSet<UITouch *> *)mapTouches:(UIEvent *)event {
    return [event.allTouches objectsPassingTest:^BOOL(UITouch *t, BOOL *stop) {
        (void)stop;
        return t.view && [t.view isDescendantOfView:self] && ![t.view isKindOfClass:UIControl.class];
    }];
}

- (BOOL)mapTouchesAllUp:(UIEvent *)event {
    for (UITouch *t in [self mapTouches:event]) {
        if (t.phase != UITouchPhaseEnded && t.phase != UITouchPhaseCancelled) return NO;
    }
    return YES;
}

- (BOOL)pointInHUD:(CGPoint)windowPoint {
    CGPoint local = [self convertPoint:windowPoint fromView:self.window];
    CGFloat h = self.bounds.size.height;
    return local.y < h * 0.05 || local.y > h * 0.83;
}

- (void)commitDeferredPress {
    self.pendingDefer = NO;
    self.dragging = YES;
    self.activeClickCount = 1;
    self.overrideActive = YES;
    self.overridePoint = self.startPoint;
    [self sendTouchMouse:5 touch:self.activeTouch cancelled:NO];
    [self sendTouchMouse:1 touch:self.activeTouch cancelled:NO];
    self.overrideActive = NO;
}

- (void)sendDeferredClick:(BOOL)secondary {
    UITouch *touch = self.activeTouch;
    CGPoint pt = self.startPoint;
    AoeUIKitPinPointer(pt, 0.15);
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL repeat = !secondary && self.lastClickCount > 0 && (now - self.lastClickTime) <= 0.3 &&
                  hypot(pt.x - self.lastClickPoint.x, pt.y - self.lastClickPoint.y) < 10.0;
    NSInteger clicks = repeat ? (self.lastClickCount + 1) : 1;
    self.lastClickCount = secondary ? 0 : clicks;
    self.lastClickTime = now;
    self.lastClickPoint = pt;

    self.activeClickCount = clicks;
    self.overrideActive = YES;
    self.overridePoint = pt;
    self.forceSecondary = secondary;
    [self sendTouchMouse:5 touch:touch cancelled:NO];
    [self sendTouchMouse:1 touch:touch cancelled:NO];
    self.overrideActive = NO;
    self.forceSecondary = NO;
    // Brief 35ms release so polled engine frames always observe the synthetic tap.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 35 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        self.activeClickCount = clicks;
        self.overrideActive = YES;
        self.overridePoint = pt;
        self.forceSecondary = secondary;
        [self sendTouchMouse:2 touch:touch cancelled:NO];
        self.overrideActive = NO;
        self.forceSecondary = NO;
    });
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *first = touches.anyObject;
    // --- ZERO-LATENCY HARDWARE MOUSE / TRACKPAD PATH ---
    if (first.type == UITouchTypeIndirectPointer) {
        AoeSetHardwareInputMode(YES);
        self.activeTouch = first;
        self.activeClickCount = MAX((NSInteger)first.tapCount, 1);
        self.activeButtonMask = event.buttonMask;
        self.pendingDefer = NO;
        self.dragging = NO;
        [self sendTouchMouse:5 touch:first cancelled:NO];
        [self sendTouchMouse:1 touch:first cancelled:NO];
        return;
    }

    // --- DIRECT TOUCH & APPLE PENCIL PATH ---
    AoeSetHardwareInputMode(NO);
    NSSet<UITouch *> *mapT = [self mapTouches:event];
    BOOL allFingers = YES;
    for (UITouch *t in mapT) if (t.type != UITouchTypeDirect) allFingers = NO;

    if (allFingers && mapT.count >= 2 && !self.twoFingerCandidate &&
        (event.timestamp - (self.activeTouch ? self.startTime : event.timestamp)) < AoeTwoFingerWindow &&
        (!self.activeTouch || self.pendingDefer || !AoeMatchActive())) {
        self.twoFingerCandidate = YES;
        self.twoFingerFailed = NO;
        self.twoFingerCount = mapT.count;
        self.twoFingerStart = self.activeTouch ? self.startTime : event.timestamp;
        self.twoFingerPoint = [(self.activeTouch ?: first) locationInView:self.window];
        self.twoFingerStarts = [NSMutableDictionary dictionary];
        for (UITouch *t in mapT) {
            self.twoFingerStarts[[NSValue valueWithNonretainedObject:t]] = [NSValue valueWithCGPoint:[t locationInView:self.window]];
        }
        if (self.activeTouch && self.pendingDefer) {
            self.pendingDefer = NO;
        } else if (self.activeTouch) {
            [self sendTouchMouse:6 touch:self.activeTouch cancelled:YES];
            [self sendTouchMouse:2 touch:self.activeTouch cancelled:YES];
        }
        self.dragging = NO;
        self.activeTouch = nil;
        return;
    }
    if (self.twoFingerCandidate) {
        self.twoFingerCount = MAX(self.twoFingerCount, mapT.count);
        return;
    }
    if (self.activeTouch) return;

    self.activeTouch = first;
    self.startTime = first.timestamp;
    self.activeClickCount = MAX((NSInteger)first.tapCount, 1);
    self.activeButtonMask = event.buttonMask;
    self.pendingDefer = NO;
    self.dragging = NO;

    BOOL pencil = (first.type == UITouchTypePencil);
    if (!AoeGlobalOrderMode && AoeMatchActive()) {
        self.pendingDefer = YES;
        self.pendingIsPencil = pencil;
        self.startPoint = [first locationInView:self.window];
        [self sendTouchMouse:5 touch:first cancelled:NO];
        if (!pencil) {
            UITouch *t = first;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(AoeTwoFingerWindow * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (self.pendingDefer && self.activeTouch == t) [self commitDeferredPress];
            });
        }
        return;
    }
    [self sendTouchMouse:5 touch:first cancelled:NO];
    [self sendTouchMouse:1 touch:first cancelled:NO];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.twoFingerCandidate) {
        for (UITouch *t in touches) {
            NSValue *s = self.twoFingerStarts[[NSValue valueWithNonretainedObject:t]];
            CGPoint a = s.CGPointValue, b = [t locationInView:self.window];
            if (s && hypot(b.x - a.x, b.y - a.y) > 28) self.twoFingerFailed = YES;
        }
        return;
    }
    if (self.pendingDefer && self.activeTouch && [touches containsObject:self.activeTouch]) {
        CGPoint now = [self.activeTouch locationInView:self.window];
        if (hypot(now.x - self.startPoint.x, now.y - self.startPoint.y) < 8.0) {
            [self sendTouchMouse:5 touch:self.activeTouch cancelled:NO];
            return;
        }
        [self commitDeferredPress];
    }
    if (!self.activeTouch || ![touches containsObject:self.activeTouch]) return;
    // Coalesce high-rate Pencil/touch drags to 120 Hz (never lag behind M4 display).
    NSTimeInterval now = self.activeTouch.timestamp;
    if (self.activeTouch.type != UITouchTypeIndirectPointer && (now - self.lastDragSent) < (1.0 / 120.0)) return;
    self.lastDragSent = now;
    [self sendTouchMouse:6 touch:self.activeTouch cancelled:NO];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.twoFingerCandidate) {
        if (![self mapTouchesAllUp:event]) return;
        NSTimeInterval held = event.timestamp - self.twoFingerStart;
        BOOL order = !self.twoFingerFailed && self.twoFingerCount == 2 && held < 0.9;
        self.twoFingerCandidate = NO;
        self.twoFingerStarts = nil;
        if (order) {
            AoeMenuOpen = NO;
            self.startPoint = self.twoFingerPoint;
            self.activeTouch = touches.anyObject;
            [self sendDeferredClick:YES];
            self.activeTouch = nil;
            AoeGlobalOrderMode = NO;
            AoeRefreshAllOrderButtons();
        }
        return;
    }
    if (self.pendingDefer && self.activeTouch && [touches containsObject:self.activeTouch]) {
        BOOL hud = [self pointInHUD:self.startPoint];
        NSTimeInterval held = self.activeTouch.timestamp - self.startTime;
        BOOL order = NO;
        if (!self.pendingIsPencil) {
            AoePencilOrderArmed = NO;
        } else if (hud || held >= 0.45) {
            AoePencilOrderArmed = NO;
        } else if (AoePencilOrderArmed) {
            order = YES;
        } else {
            AoePencilOrderArmed = YES;
        }
        if (order) AoeMenuOpen = NO;
        else if (!hud) AoeMaybeSelected = YES;
        [self sendDeferredClick:order];
        self.pendingDefer = NO;
        self.activeTouch = nil;
        return;
    }
    if (self.dragging && self.activeTouch && [touches containsObject:self.activeTouch]) {
        self.dragging = NO;
        NSTimeInterval held = self.activeTouch.timestamp - self.startTime;
        CGPoint end = [self.activeTouch locationInView:self.window];
        BOOL box = hypot(end.x - self.startPoint.x, end.y - self.startPoint.y) >= 8.0;
        AoePencilOrderArmed = box ? (self.pendingIsPencil && ![self pointInHUD:self.startPoint])
                                  : (held < 0.45 && AoePencilOrderArmed);
        if (box) { AoeMenuOpen = NO; AoeMaybeSelected = YES; }
    }
    if (self.activeTouch && [touches containsObject:self.activeTouch]) {
        CGPoint finalPt = [self.activeTouch locationInView:self];
        if (hypot(finalPt.x - self.prevPoint.x, finalPt.y - self.prevPoint.y) > 1.0) {
            [self sendTouchMouse:6 touch:self.activeTouch cancelled:NO];
        }
        [self sendTouchMouse:2 touch:self.activeTouch cancelled:NO];
        self.activeTouch = nil;
        if (AoeGlobalOrderMode) {
            AoeGlobalOrderMode = NO;
            AoeRefreshAllOrderButtons();
        }
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.twoFingerCandidate) {
        if ([self mapTouchesAllUp:event]) { self.twoFingerCandidate = NO; self.twoFingerStarts = nil; }
        return;
    }
    if (self.pendingDefer && self.activeTouch && [touches containsObject:self.activeTouch]) {
        self.pendingDefer = NO;
        self.activeTouch = nil;
        return;
    }
    self.dragging = NO;
    if (self.activeTouch && [touches containsObject:self.activeTouch]) {
        [self sendTouchMouse:6 touch:self.activeTouch cancelled:YES];
        [self sendTouchMouse:2 touch:self.activeTouch cancelled:YES];
        self.activeTouch = nil;
        if (AoeGlobalOrderMode) { AoeGlobalOrderMode = NO; AoeRefreshAllOrderButtons(); }
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (self.gameLayer) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.gameLayer.frame = self.bounds;
        self.gameLayer.contentsScale = AoeRenderScale(self.window.screen);
        self.gameLayer.contentsGravity = kCAGravityResizeAspect;
        if ([self.gameLayer isKindOfClass:CAMetalLayer.class]) {
            CAMetalLayer *ml = (CAMetalLayer *)self.gameLayer;
            ml.presentsWithTransaction = NO;
            ml.allowsNextDrawableTimeout = YES;
            NSInteger maxD = (NSInteger)AoeReadTuningDouble("max_drawables", 0.0);
            if (maxD != 2 && maxD != 3) maxD = [NSUserDefaults.standardUserDefaults integerForKey:@"Aoe2PadMaxDrawables"];
            ml.maximumDrawableCount = (maxD == 2 || maxD == 3) ? (NSUInteger)maxD : 3;
        }
        [CATransaction commit];
    }
    if (self.orderButton) {
        CGFloat w = 74, h = 42, gap = 8;
        CGFloat x = CGRectGetMaxX(self.bounds) - self.safeAreaInsets.right - w - 12;
        CGFloat y = CGRectGetMidY(self.bounds) - (6 * h + 5 * gap) / 2.0;
        NSArray *btns = [@[self.orderButton] arrayByAddingObjectsFromArray:self.shortcutButtons];
        for (NSUInteger i = 0; i < btns.count; i++) {
            UIButton *b = btns[i];
            b.frame = CGRectMake(x, y + i * (h + gap), w, h);
            [self bringSubviewToFront:b];
        }
    }
}
@end

// --- Hover Tracking Controller ---

@interface AoeTrackingRec : NSObject
@property(nonatomic, strong) id area;
@property(nonatomic) BOOL inside;
@end
@implementation AoeTrackingRec @end

@interface AoeTrackingController : NSObject
@property(nonatomic, weak) UIView *host;
@property(nonatomic, strong) NSMutableArray<AoeTrackingRec *> *records;
@end

@implementation AoeTrackingController
- (void)hover:(UIHoverGestureRecognizer *)g {
    UIView *host = self.host;
    if (!host) return;
    CGPoint pt = [g locationInView:host];
    BOOL ended = (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled);
    // Indirect mouse/trackpad hover feeds live mouseMoved: events at 120 Hz for tooltips & edge scroll.
    if (!ended && [host isKindOfClass:AoeGameViewHost.class]) {
        if (g.state == UIGestureRecognizerStateChanged) AoeSetHardwareInputMode(YES);
        [(AoeGameViewHost *)host dispatchMouse:5 point:pt wheel:0];
    }
    for (AoeTrackingRec *rec in self.records.copy) {
        CGRect rect = ((CGRect (*)(id, SEL))objc_msgSend)(rec.area, sel_registerName("rect"));
        BOOL inside = !ended && CGRectContainsPoint(rect, pt);
        if (inside == rec.inside) continue;
        rec.inside = inside;
        SEL action = inside ? @selector(mouseEntered:) : @selector(mouseExited:);
        id owner = ((id (*)(id, SEL))objc_msgSend)(rec.area, sel_registerName("owner"));
        if (![owner respondsToSelector:action]) continue;
        id<AoeMouseEventProto> ev = [NSClassFromString(@"NSEvent") new];
        ev.type = inside ? 8 : 9;
        ev.locationInWindow = [g locationInView:host.window];
        ev.timestamp = NSProcessInfo.processInfo.systemUptime;
        ev.trackingArea = rec.area;
        ((void (*)(id, SEL, id))objc_msgSend)(owner, action, ev);
    }
}
@end

// --- NSView ---

@interface NSView : UIResponder
@property(nonatomic, strong) AoeGameViewHost *deHost;
@property(nonatomic, strong) AoeTrackingController *deTracking;
@property(nonatomic, weak) NSView *superview;
@property(nonatomic, weak) NSWindow *deWindow;
@property(nonatomic, strong) NSMutableArray<NSView *> *deSubviews;
@property(nonatomic) BOOL wantsLayer;
@property(nonatomic, weak) UIResponder *deNextResponder;
- (instancetype)initWithFrame:(CGRect)frame;
- (CGRect)frame;
- (void)setFrame:(CGRect)frame;
- (CGRect)bounds;
- (NSView *)hitTest:(CGPoint)point;
- (NSWindow *)window;
- (CALayer *)layer;
- (void)resetCursorRects;
@end

// --- Legacy WebKit (CFeralNSWebView / WAKView) Host ---

@protocol AoeWAKWindowAPI
- (id)initWithLayer:(CALayer *)layer;
- (void)setContentView:(id)view;
- (id)contentView;
- (void)close;
- (void)sendEventSynchronously:(id)event;
- (void)setVisible:(BOOL)visible;
- (void)setContentRect:(CGRect)rect;
- (void)setScreenSize:(CGSize)size;
- (void)setAvailableScreenSize:(CGSize)size;
- (void)setScreenScale:(CGFloat)scale;
- (void)setExposedScrollViewRect:(CGRect)rect;
- (void)layoutTiles;
- (void)setTilingMode:(NSInteger)mode;
- (void)removeAllTiles;
@end

@protocol AoeWebPrefsAPI
- (void)setAcceleratedCompositingEnabled:(BOOL)enabled;
@optional
- (void)setAcceleratedDrawingEnabled:(BOOL)enabled;
@end

@protocol AoeWAKViewAPI
- (id<AoeWebPrefsAPI>)preferences;
- (CGRect)frame;
- (void)displayRectIgnoringOpacity:(CGRect)rect inContext:(CGContextRef)context;
@end

@protocol AoeWebMouseEventAPI
- (id)initWithMouseEventType:(int)type timeStamp:(CFTimeInterval)ts location:(CGPoint)pt modifiers:(unsigned)mods;
@end

static void AoeWebLock(void) {
    static void (*lockFn)(void);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/WebCore.framework/WebCore", RTLD_NOW);
        lockFn = h ? (void (*)(void))dlsym(h, "WebThreadLock") : NULL;
    });
    if (lockFn) lockFn();
}

@interface AoeLegacyWebHost : UIView
@property(nonatomic, strong) id<AoeWAKWindowAPI> wakWindow;
@property(nonatomic, strong) NSTimer *paintTimer;
@property(nonatomic, weak) UITouch *activeTouch;
@end

@implementation AoeLegacyWebHost
- (void)sendWebMouse:(int)type touch:(UITouch *)touch cancelled:(BOOL)cancelled {
    AoeWebLock();
    CGPoint pt = cancelled ? CGPointMake(-100, -100) : [touch locationInView:self];
    Class cls = NSClassFromString(@"WebEvent");
    if (!cls) return;
    id ev = [(id<AoeWebMouseEventAPI>)[cls alloc] initWithMouseEventType:type timeStamp:touch.timestamp location:pt modifiers:0];
    if (ev) [self.wakWindow sendEventSynchronously:ev];
    [self setNeedsDisplay];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.activeTouch) return;
    self.activeTouch = touches.anyObject;
    [self sendWebMouse:0 touch:self.activeTouch cancelled:NO];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.activeTouch && [touches containsObject:self.activeTouch]) [self sendWebMouse:2 touch:self.activeTouch cancelled:NO];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.activeTouch && [touches containsObject:self.activeTouch]) {
        [self sendWebMouse:1 touch:self.activeTouch cancelled:NO];
        self.activeTouch = nil;
    }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    if (self.activeTouch && [touches containsObject:self.activeTouch]) {
        [self sendWebMouse:2 touch:self.activeTouch cancelled:YES];
        [self sendWebMouse:1 touch:self.activeTouch cancelled:YES];
        self.activeTouch = nil;
    }
}
- (void)drawRect:(CGRect)rect {
    self.layer.drawsAsynchronously = NO;
    AoeWebLock();
    id<AoeWAKViewAPI> web = [self.wakWindow contentView];
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (ctx && web) [web displayRectIgnoringOpacity:rect inContext:ctx];
}
- (void)didMoveToWindow {
    [super didMoveToWindow];
    AoeWebLock();
    [self.wakWindow setVisible:self.window != nil];
    [self setNeedsLayout];
    [self.paintTimer invalidate];
    self.paintTimer = nil;
    if (self.window) {
        __weak AoeLegacyWebHost *ws = self;
        self.paintTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) { (void)t; [ws setNeedsDisplay]; }];
        [self setNeedsDisplay];
    }
}
- (void)layoutSubviews {
    [super layoutSubviews];
    AoeWebLock();
    [self.wakWindow setContentRect:self.bounds];
    UIScreen *sc = self.window.screen ?: UIScreen.mainScreen;
    [self.wakWindow setScreenSize:sc.bounds.size];
    [self.wakWindow setAvailableScreenSize:sc.bounds.size];
    [self.wakWindow setScreenScale:sc.scale];
    [self.wakWindow setExposedScrollViewRect:self.bounds];
    [self.wakWindow layoutTiles];
}
- (void)dealloc { [_paintTimer invalidate]; AoeWebLock(); [_wakWindow close]; }
@end

@interface AoeWeakWebBox : NSObject
@property(nonatomic, weak) AoeLegacyWebHost *host;
@end
@implementation AoeWeakWebBox @end

static char AoeWebHostKey;
static UIView *AoeLegacyHost(id<AoeWAKViewAPI> view) {
    AoeWeakWebBox *box = objc_getAssociatedObject(view, &AoeWebHostKey);
    if (box.host) return box.host;
    AoeWebLock();
    id<AoeWebPrefsAPI> prefs = [(id)view respondsToSelector:@selector(preferences)] ? [view preferences] : nil;
    if ([(id)prefs respondsToSelector:@selector(setAcceleratedCompositingEnabled:)]) [prefs setAcceleratedCompositingEnabled:NO];
    if ([(id)prefs respondsToSelector:@selector(setAcceleratedDrawingEnabled:)]) [prefs setAcceleratedDrawingEnabled:NO];
    AoeLegacyWebHost *host = [[AoeLegacyWebHost alloc] initWithFrame:[view frame]];
    host.layer.drawsAsynchronously = NO;
    host.contentMode = UIViewContentModeRedraw;
    Class wcls = NSClassFromString(@"WAKWindow");
    if (wcls) {
        host.wakWindow = [(id<AoeWAKWindowAPI>)[wcls alloc] initWithLayer:host.layer];
        [host.wakWindow setContentView:view];
        [host.wakWindow setTilingMode:4];
        [host.wakWindow removeAllTiles];
    }
    box = [AoeWeakWebBox new];
    box.host = host;
    objc_setAssociatedObject(view, &AoeWebHostKey, box, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return host;
}

static void AoeWAKWantsLayer(id view, SEL sel, BOOL wants) { (void)view; (void)sel; (void)wants; }
static void AoeWAKAddTracking(id view, SEL sel, id area) { (void)view; (void)sel; (void)area; }
static void AoeWAKRemoveTracking(id view, SEL sel, id area) { (void)view; (void)sel; (void)area; }
static IMP AoeOrigWebSetFrame;
static void AoeWAKSetFrame(id view, SEL sel, CGRect frame) {
    if (AoeOrigWebSetFrame) ((void (*)(id, SEL, CGRect))AoeOrigWebSetFrame)(view, sel, frame);
    AoeWeakWebBox *box = objc_getAssociatedObject(view, &AoeWebHostKey);
    box.host.frame = frame;
    [box.host setNeedsLayout];
}

__attribute__((visibility("default")))
void AoeInstallNativeViewCompatibility(void) {
    Class cls = NSClassFromString(@"CFeralNSWebView");
    Class wak = NSClassFromString(@"WAKView");
    if (!cls) return;
    if (!class_getInstanceMethod(cls, @selector(setWantsLayer:))) {
        class_addMethod(cls, @selector(setWantsLayer:), (IMP)AoeWAKWantsLayer, "v@:B");
    }
    if (wak && [cls isSubclassOfClass:wak]) {
        if (!class_getInstanceMethod(cls, @selector(addTrackingArea:))) {
            class_addMethod(cls, @selector(addTrackingArea:), (IMP)AoeWAKAddTracking, "v@:@");
        }
        if (!class_getInstanceMethod(cls, @selector(removeTrackingArea:))) {
            class_addMethod(cls, @selector(removeTrackingArea:), (IMP)AoeWAKRemoveTracking, "v@:@");
        }
        if (!AoeOrigWebSetFrame) {
            Method m = class_getInstanceMethod(cls, @selector(setFrame:));
            if (m) {
                AoeOrigWebSetFrame = method_getImplementation(m);
                class_replaceMethod(cls, @selector(setFrame:), (IMP)AoeWAKSetFrame, method_getTypeEncoding(m));
            }
        }
    }
}

static UIView *AoeHostForView(id v) {
    if (!v) return nil;
    if ([v isKindOfClass:UIView.class]) return v;
    if ([v isKindOfClass:NSView.class]) return ((NSView *)v).deHost;
    Class wak = NSClassFromString(@"WAKView");
    if (wak && [v isKindOfClass:wak]) return AoeLegacyHost(v);
    return nil;
}

@implementation NSView
- (instancetype)init { return [self initWithFrame:CGRectZero]; }
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super init])) {
        _deHost = [[AoeGameViewHost alloc] initWithFrame:frame];
        _deHost.backgroundColor = UIColor.clearColor;
        _deHost.originalView = self;
        _deSubviews = [NSMutableArray array];
    }
    return self;
}
- (CGRect)frame { return self.deHost.frame; }
- (void)setFrame:(CGRect)frame {
    self.deHost.frame = frame;
    [self.deHost setNeedsLayout];
    [self.deHost layoutIfNeeded];
}
- (void)setFrameOrigin:(CGPoint)origin { CGRect f = self.frame; f.origin = origin; self.frame = f; }
- (void)setFrameSize:(CGSize)size { CGRect f = self.frame; f.size = size; self.frame = f; }
- (CGRect)bounds { return self.deHost.bounds; }
- (void)setBounds:(CGRect)bounds { self.deHost.bounds = bounds; [self.deHost setNeedsLayout]; }
- (BOOL)isFlipped { return YES; }
- (void)resetCursorRects {}
- (BOOL)isHidden { return self.deHost.hidden; }
- (void)setHidden:(BOOL)hidden { self.deHost.hidden = hidden; }
- (BOOL)acceptsFirstResponder { return YES; }
- (void)setNextResponder:(UIResponder *)r { self.deNextResponder = r; }
- (UIResponder *)nextResponder { return self.deNextResponder ?: self.superview ?: (UIResponder *)self.window; }
- (BOOL)becomeFirstResponder { return [self.deHost becomeFirstResponder]; }

- (NSView *)hitTest:(CGPoint)point {
    if (self.deHost.hidden) return nil;
    CGPoint local = [self.deHost convertPoint:point fromView:self.deHost.superview];
    if (!CGRectContainsPoint(self.deHost.bounds, local)) return nil;
    for (id child in self.deSubviews.reverseObjectEnumerator) {
        if ([child isKindOfClass:NSView.class]) {
            NSView *hit = [(NSView *)child hitTest:local];
            if (hit) return hit;
        }
    }
    return self;
}

- (void)keyDown:(id)ev {
    id next = self.nextResponder;
    if (next) ((void (*)(id, SEL, id))objc_msgSend)(next, sel_registerName("keyDown:"), ev);
}
- (void)keyUp:(id)ev {
    id next = self.nextResponder;
    if (next) ((void (*)(id, SEL, id))objc_msgSend)(next, sel_registerName("keyUp:"), ev);
}
- (void)interpretKeyEvents:(NSArray<id<AoeMouseEventProto>> *)events {
    for (id<AoeMouseEventProto> ev in events) {
        if (ev.type != 10) continue;
        const char *cmd = (ev.keyCode == 51) ? "deleteBackward:" :
                          (ev.keyCode == 36) ? "insertNewline:" :
                          (ev.keyCode == 48) ? "insertTab:" :
                          (ev.keyCode == 123) ? "moveLeft:" :
                          (ev.keyCode == 124) ? "moveRight:" :
                          (ev.keyCode == 125) ? "moveDown:" :
                          (ev.keyCode == 126) ? "moveUp:" :
                          (ev.keyCode == 53) ? "cancelOperation:" : NULL;
        if (cmd) {
            ((void (*)(id, SEL, SEL))objc_msgSend)(self, sel_registerName("doCommandBySelector:"), sel_registerName(cmd));
            continue;
        }
        if (ev.modifierFlags & (1UL << 23)) continue;
        NSString *text = ev.characters;
        if (!text.length || [text rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) continue;
        SEL modern = sel_registerName("insertText:replacementRange:");
        if (AoeHasHandler(object_getClass(self), modern)) {
            ((void (*)(id, SEL, id, NSRange))objc_msgSend)(self, modern, text, NSMakeRange(NSNotFound, 0));
        } else {
            ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("insertText:"), text);
        }
    }
}
- (BOOL)respondsToSelector:(SEL)selector {
    for (NSString *n in @[@"cancelOperation:", @"deleteBackward:", @"insertNewline:", @"insertTab:",
                          @"moveLeft:", @"moveRight:", @"moveDown:", @"moveUp:"]) {
        if (selector == NSSelectorFromString(n)) return AoeHasHandler(object_getClass(self), selector);
    }
    return [super respondsToSelector:selector];
}
- (void)setAutoresizingMask:(NSUInteger)mask {
    NSUInteger t = (mask & 7) | ((mask & 8) << 2) | (mask & 16) | ((mask & 32) >> 2);
    self.deHost.autoresizingMask = (UIViewAutoresizing)t;
}
- (void)addTrackingArea:(id)area {
    if (!self.deTracking) {
        self.deTracking = [AoeTrackingController new];
        self.deTracking.host = self.deHost;
        self.deTracking.records = [NSMutableArray array];
        UIHoverGestureRecognizer *hover = [[UIHoverGestureRecognizer alloc] initWithTarget:self.deTracking action:@selector(hover:)];
        hover.cancelsTouchesInView = NO;
        [self.deHost addGestureRecognizer:hover];
    }
    for (AoeTrackingRec *r in self.deTracking.records) if (r.area == area) return;
    AoeTrackingRec *rec = [AoeTrackingRec new];
    rec.area = area;
    [self.deTracking.records addObject:rec];
}
- (void)removeTrackingArea:(id)area {
    for (AoeTrackingRec *r in self.deTracking.records.copy) {
        if (r.area == area) [self.deTracking.records removeObjectIdenticalTo:r];
    }
}
- (NSArray *)trackingAreas {
    NSMutableArray *out = [NSMutableArray array];
    for (AoeTrackingRec *r in self.deTracking.records) [out addObject:r.area];
    return out;
}
- (NSArray *)subviews { return self.deSubviews.copy; }
- (void)setSubviews:(NSArray *)views {
    for (id old in self.deSubviews.copy) {
        if ([old isKindOfClass:NSView.class]) [old removeFromSuperview];
        else [AoeHostForView(old) removeFromSuperview];
    }
    [self.deSubviews removeAllObjects];
    for (id v in views) [self addSubview:v];
}
- (void)addSubview:(NSView *)v {
    if ([v isKindOfClass:NSView.class]) {
        if (v.superview) [v removeFromSuperview];
        v.superview = self;
    }
    [self.deSubviews addObject:v];
    UIView *h = AoeHostForView(v);
    if (h) [self.deHost addSubview:h];
    if (self.deHost.orderButton) [self.deHost bringSubviewToFront:self.deHost.orderButton];
}
- (void)removeFromSuperview {
    [self.superview.deSubviews removeObjectIdenticalTo:self];
    self.superview = nil;
    [self.deHost removeFromSuperview];
}
- (NSWindow *)window { return self.deWindow ?: self.superview.window; }
- (CALayer *)layer { return self.deHost.gameLayer ?: self.deHost.layer; }
- (void)setLayer:(CALayer *)layer {
    [self.deHost.gameLayer removeFromSuperlayer];
    self.deHost.gameLayer = layer;
    if (layer) [self.deHost.layer addSublayer:layer];
    [self.deHost setNeedsLayout];
    [self.deHost layoutIfNeeded];
}
- (void)setNeedsDisplay:(BOOL)needs { if (needs) [self.deHost setNeedsDisplay]; }
- (void)displayIfNeeded { [self.deHost.layer displayIfNeeded]; }
- (CGPoint)convertPoint:(CGPoint)pt fromView:(NSView *)v {
    if (v) return [self.deHost convertPoint:pt fromView:AoeHostForView(v)];
    UIView *root = ((NSView *)((id (*)(id, SEL))objc_msgSend)(self.window, sel_registerName("contentView"))).deHost;
    CGPoint local = CGPointMake(pt.x + root.bounds.origin.x, CGRectGetMaxY(root.bounds) - pt.y);
    return [self.deHost convertPoint:local fromView:root];
}
- (CGPoint)convertPoint:(CGPoint)pt toView:(NSView *)v {
    if (v) return [self.deHost convertPoint:pt toView:AoeHostForView(v)];
    UIView *root = ((NSView *)((id (*)(id, SEL))objc_msgSend)(self.window, sel_registerName("contentView"))).deHost;
    CGPoint local = [self.deHost convertPoint:pt toView:root];
    return CGPointMake(local.x - root.bounds.origin.x, CGRectGetMaxY(root.bounds) - local.y);
}
- (CGRect)convertRectToBacking:(CGRect)r {
    CGFloat s = AoeRenderScale(self.deHost.window.screen);
    return CGRectMake(r.origin.x * s, r.origin.y * s, r.size.width * s, r.size.height * s);
}
- (CGRect)convertRectFromBacking:(CGRect)r {
    CGFloat s = AoeRenderScale(self.deHost.window.screen);
    return CGRectMake(r.origin.x / s, r.origin.y / s, r.size.width / s, r.size.height / s);
}
@end

// --- NSWindow ---

@interface NSWindow : UIResponder
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) NSView *contentView;
@property(nonatomic, weak) UIWindow *deUIKitWindow;
@property(nonatomic, copy) NSString *title;
@property(nonatomic) NSUInteger styleMask;
@property(nonatomic) BOOL releasedWhenClosed, acceptsMouseMovedEvents;
@property(nonatomic, getter=isMovable) BOOL movable;
@property(nonatomic) NSInteger level, collectionBehavior, windowNumber;
@property(nonatomic) CGSize minSize, maxSize;
@property(nonatomic) CGRect deFrame, deWindowedFrame;
@property(nonatomic) BOOL deVisible, deClosed, deFullScreenTransition;
@property(nonatomic, strong) id backgroundColor;
@property(nonatomic, weak) NSView *initialFirstResponder, *firstResponder;
@property(nonatomic, weak) id deMouseDownTarget;
- (void)update;
@end

static void AoePostWindowNotif(NSWindow *w, NSString *name, SEL action) {
    NSNotification *n = [NSNotification notificationWithName:name object:w];
    [NSNotificationCenter.defaultCenter postNotification:n];
    id del = w.delegate;
    if (del && AoeHasHandler(object_getClass(del), action)) {
        ((void (*)(id, SEL, id))objc_msgSend)(del, action, n);
    }
}

void AoeUpdateVisibleGameWindows(void) {
    for (NSWindow *w in AoeWindows.allObjects) if (w.deVisible) [w update];
}

@implementation NSWindow
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)defer {
    (void)backing; (void)defer;
    if ((self = [super init])) {
        _deFrame = rect;
        _styleMask = style;
        _title = @"";
        _windowNumber = AoeNextWindowNumber++;
        if (!AoeWindows) AoeWindows = [NSHashTable weakObjectsHashTable];
        [AoeWindows addObject:self];
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) { _deUIKitWindow = w; break; }
            if (_deUIKitWindow) break;
        }
        self.contentView = [[NSView alloc] initWithFrame:CGRectMake(0, 0, rect.size.width, rect.size.height)];
    }
    return self;
}
- (void)setContentView:(NSView *)v {
    [_contentView.deHost removeFromSuperview];
    _contentView.deWindow = nil;
    _contentView = v;
    v.deWindow = self;
    if (self.deVisible) [self makeKeyAndOrderFront:nil];
}
- (void)setBackgroundColor:(id)color {
    _backgroundColor = color;
    CGColorRef cg = color ? ((CGColorRef (*)(id, SEL))objc_msgSend)(color, sel_registerName("CGColor")) : NULL;
    self.contentView.deHost.backgroundColor = cg ? [UIColor colorWithCGColor:cg] : nil;
}
- (BOOL)makeFirstResponder:(NSView *)v {
    if (!v) {
        BOOL ok = [AoeHostForView(self.firstResponder) resignFirstResponder];
        self.firstResponder = nil;
        return ok;
    }
    BOOL ok = [v becomeFirstResponder];
    if (ok) self.firstResponder = v;
    return ok;
}
- (void)setTouchBar:(id)bar { (void)bar; }
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (void)invalidateCursorRectsForView:(NSView *)v { [v resetCursorRects]; }
- (id)standardWindowButton:(NSUInteger)b { (void)b; return nil; }
- (CGRect)frame { return self.deFrame; }
- (id)screen { return AoeUIKitScreenObject(self.deUIKitWindow.screen); }
- (CGFloat)backingScaleFactor { return AoeRenderScale(self.deUIKitWindow.screen); }
- (CGRect)frameRectForContentRect:(CGRect)r { return r; }
- (CGRect)contentRectForFrameRect:(CGRect)r { return r; }
+ (CGRect)contentRectForFrameRect:(CGRect)r styleMask:(NSUInteger)s { (void)s; return r; }
+ (CGRect)frameRectForContentRect:(CGRect)r styleMask:(NSUInteger)s { (void)s; return r; }
- (BOOL)isVisible { return self.deVisible && !self.deUIKitWindow.hidden; }
- (BOOL)isKeyWindow { return AoeKeyWindow == self && self.deVisible; }
- (BOOL)isMainWindow { return AoeMainWindow == self && self.deVisible; }
- (BOOL)isMiniaturized { return NO; }
- (BOOL)inLiveResize { return NO; }
- (BOOL)isOnActiveSpace { return UIApplication.sharedApplication.applicationState != UIApplicationStateBackground; }

- (void)update {
    [self.contentView.deHost layoutIfNeeded];
    [NSNotificationCenter.defaultCenter postNotificationName:@"NSWindowDidUpdateNotification" object:self];
}
- (void)resignKeyWindow {
    if (AoeKeyWindow != self) return;
    AoeKeyWindow = nil;
    AoePostWindowNotif(self, @"NSWindowDidResignKeyNotification", sel_registerName("windowDidResignKey:"));
}
- (void)resignMainWindow {
    if (AoeMainWindow != self) return;
    AoeMainWindow = nil;
    AoePostWindowNotif(self, @"NSWindowDidResignMainNotification", sel_registerName("windowDidResignMain:"));
}
- (void)makeKeyWindow {
    AoeInstallHardwareControllers();
    if (!self.deVisible || AoeKeyWindow == self) return;
    [AoeKeyWindow resignKeyWindow];
    AoeKeyWindow = self;
    AoePostWindowNotif(self, @"NSWindowDidBecomeKeyNotification", sel_registerName("windowDidBecomeKey:"));
}
- (void)makeMainWindow {
    if (!self.deVisible || AoeMainWindow == self) return;
    [AoeMainWindow resignMainWindow];
    AoeMainWindow = self;
    AoePostWindowNotif(self, @"NSWindowDidBecomeMainNotification", sel_registerName("windowDidBecomeMain:"));
}
- (void)center {
    CGRect b = self.deUIKitWindow.rootViewController.view.bounds;
    CGRect f = self.deFrame;
    f.origin = CGPointMake(CGRectGetMidX(b) - f.size.width / 2, CGRectGetMidY(b) - f.size.height / 2);
    self.deFrame = f;
    if (self.deVisible) self.contentView.deHost.frame = f;
}
- (void)makeKeyAndOrderFront:(id)sender {
    [self orderFront:sender];
    [self makeKeyWindow];
    [self makeMainWindow];
}
- (void)orderFront:(id)sender {
    (void)sender;
    UIView *root = self.deUIKitWindow.rootViewController.view;
    // Any non-launcher window (or fullscreen styleMask) fills 100% of the M4 iPad screen edge-to-edge.
    BOOL isSmallLauncher = (self.deFrame.size.width > 0 && self.deFrame.size.width <= 960 &&
                            self.deFrame.size.height > 0 && self.deFrame.size.height <= 700 &&
                            (self.styleMask & (1UL << 14)) == 0);
    if (!isSmallLauncher && root.bounds.size.width > 0 && root.bounds.size.height > 0) {
        self.deFrame = root.bounds;
        self.contentView.deHost.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    } else if (isSmallLauncher && root.bounds.size.width > 0) {
        CGRect f = self.deFrame;
        f.origin = CGPointMake(CGRectGetMidX(root.bounds) - f.size.width / 2.0,
                               CGRectGetMidY(root.bounds) - f.size.height / 2.0);
        self.deFrame = f;
    }
    self.contentView.deHost.frame = self.deFrame;
    [root addSubview:self.contentView.deHost];
    [self.deUIKitWindow makeKeyAndVisible];
    self.deVisible = YES;
    self.deClosed = NO;
    if (self.initialFirstResponder) [self makeFirstResponder:self.initialFirstResponder];
}
- (void)toggleFullScreen:(id)sender {
    (void)sender;
    if (!self.deVisible || self.deFullScreenTransition) return;
    BOOL entering = (self.styleMask & (1UL << 14)) == 0;
    self.deFullScreenTransition = YES;
    AoePostWindowNotif(self, entering ? @"NSWindowWillEnterFullScreenNotification" : @"NSWindowWillExitFullScreenNotification",
                       sel_registerName(entering ? "windowWillEnterFullScreen:" : "windowWillExitFullScreen:"));
    UIView *root = self.deUIKitWindow.rootViewController.view;
    if (entering) {
        self.deWindowedFrame = self.deFrame;
        self.deFrame = root.bounds;
        self.styleMask |= (1UL << 14);
    } else {
        self.deFrame = self.deWindowedFrame;
        self.styleMask &= ~(1UL << 14);
    }
    self.contentView.frame = self.deFrame;
    self.contentView.deHost.autoresizingMask = entering ? (UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight) : UIViewAutoresizingNone;
    [root layoutIfNeeded];
    dispatch_async(dispatch_get_main_queue(), ^{
        self.deFullScreenTransition = NO;
        AoePostWindowNotif(self, entering ? @"NSWindowDidEnterFullScreenNotification" : @"NSWindowDidExitFullScreenNotification",
                           sel_registerName(entering ? "windowDidEnterFullScreen:" : "windowDidExitFullScreen:"));
    });
}
- (void)setFrame:(CGRect)f display:(BOOL)d {
    (void)d;
    self.deFrame = f;
    self.contentView.frame = CGRectMake(0, 0, f.size.width, f.size.height);
}
- (void)setContentSize:(CGSize)s {
    CGRect f = self.deFrame;
    f.size = s;
    [self setFrame:f display:YES];
}
- (void)orderOut:(id)sender {
    (void)sender;
    [self.contentView.deHost removeFromSuperview];
    self.deVisible = NO;
    [self resignKeyWindow];
    [self resignMainWindow];
}
- (void)close {
    if (self.deClosed) return;
    self.deClosed = YES;
    AoePostWindowNotif(self, @"NSWindowWillCloseNotification", sel_registerName("windowWillClose:"));
    [self orderOut:nil];
}
- (CGPoint)convertPointFromScreen:(CGPoint)pt {
    UIView *root = self.contentView.deHost;
    UIScreen *s = self.deUIKitWindow.screen;
    CGPoint ui = CGPointMake(pt.x, CGRectGetMaxY(s.bounds) - pt.y);
    CGPoint local = [root convertPoint:ui fromCoordinateSpace:s.coordinateSpace];
    return CGPointMake(local.x - root.bounds.origin.x, CGRectGetMaxY(root.bounds) - local.y);
}
- (CGPoint)convertPointToScreen:(CGPoint)pt {
    UIView *root = self.contentView.deHost;
    UIScreen *s = self.deUIKitWindow.screen;
    CGPoint local = CGPointMake(pt.x + root.bounds.origin.x, CGRectGetMaxY(root.bounds) - pt.y);
    CGPoint ui = [root convertPoint:local toCoordinateSpace:s.coordinateSpace];
    return CGPointMake(ui.x, CGRectGetMaxY(s.bounds) - ui.y);
}
- (CGRect)convertRectToScreen:(CGRect)r {
    CGPoint a = [self convertPointToScreen:r.origin];
    CGPoint b = [self convertPointToScreen:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))];
    return CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
}
- (CGRect)convertRectFromScreen:(CGRect)r {
    CGPoint a = [self convertPointFromScreen:r.origin];
    CGPoint b = [self convertPointFromScreen:CGPointMake(CGRectGetMaxX(r), CGRectGetMaxY(r))];
    return CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
}
- (void)mouseMoved:(id)event {
    id next = self.nextResponder;
    SEL sel = sel_registerName("mouseMoved:");
    while (next && !AoeHasHandler(object_getClass(next), sel)) {
        next = ((id (*)(id, SEL))objc_msgSend)(next, sel_registerName("nextResponder"));
        if (next == self) return;
    }
    if (next) ((void (*)(id, SEL, id))objc_msgSend)(next, sel, event);
}
- (void)sendEvent:(id<AoeMouseEventProto>)ev {
    NSUInteger type = ev.type;
    if ((type >= 1 && type <= 7) || type == 22 || (type >= 25 && type <= 27)) {
        UIView *host = self.contentView.deHost;
        CGPoint local = CGPointMake(ev.locationInWindow.x + host.bounds.origin.x,
                                    CGRectGetMaxY(host.bounds) - ev.locationInWindow.y);
        if (CGRectContainsPoint(host.bounds, local) && host.window) {
            CGPoint inWin = [host convertPoint:local toView:host.window];
            CGPoint global = [host.window convertPoint:inWin toCoordinateSpace:host.window.screen.coordinateSpace];
            AoeUIKitSetPointerPosition(global);
        }
    }
    if (type == 10 || type == 11) {
        SEL sel = sel_registerName(type == 10 ? "keyDown:" : "keyUp:");
        id target = self.firstResponder ?: self;
        while (target && !AoeHasHandler(object_getClass(target), sel)) {
            id next = ((id (*)(id, SEL))objc_msgSend)(target, sel_registerName("nextResponder"));
            if (next == target) break;
            target = next;
        }
        if (target) ((void (*)(id, SEL, id))objc_msgSend)(target, sel, ev);
        return;
    }
    BOOL down = (type == 1 || type == 3 || type == 25);
    BOOL up = (type == 2 || type == 4 || type == 26);
    BOOL dragged = (type == 6 || type == 7 || type == 27);
    BOOL moved = (type == 5), scroll = (type == 22);
    if (!down && !up && !dragged && !moved && !scroll) return;
    BOOL sec = (type == 3 || type == 4 || type == 7);
    BOOL oth = (type == 25 || type == 26 || type == 27);
    SEL action = sel_registerName(
        scroll ? "scrollWheel:" :
        oth ? (down ? "otherMouseDown:" : up ? "otherMouseUp:" : "otherMouseDragged:") :
        sec ? (down ? "rightMouseDown:" : up ? "rightMouseUp:" : "rightMouseDragged:") :
              (down ? "mouseDown:" : up ? "mouseUp:" : moved ? "mouseMoved:" : "mouseDragged:"));

    id target = self.deMouseDownTarget;
    if (down || moved || scroll) {
        UIView *root = self.contentView.deHost;
        CGPoint local = CGPointMake(ev.locationInWindow.x + root.bounds.origin.x,
                                    CGRectGetMaxY(root.bounds) - ev.locationInWindow.y);
        CGPoint pt = [root.superview convertPoint:local fromView:root];
        target = [self.contentView hitTest:pt];
        if (down) self.deMouseDownTarget = target;
    }
    while (target && !AoeHasHandler(object_getClass(target), action)) {
        id next = ((id (*)(id, SEL))objc_msgSend)(target, sel_registerName("nextResponder"));
        if (next == target) break;
        target = next;
    }
    if (target) ((void (*)(id, SEL, id))objc_msgSend)(target, action, ev);
    if (up) self.deMouseDownTarget = nil;
}
@end

#include "InputGestures.m"
