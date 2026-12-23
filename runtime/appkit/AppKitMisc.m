// Consolidated AppKit supporting classes:
// NSAlert, NSColor (aliased from AoeNSColor to avoid UIKit's private NSColor),
// NSCursor, NSImage, NSMenu/NSMenuItem, NSPasteboard, NSTrackingArea.
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include "AoeCompat.h"

extern CGPoint AoeUIKitPointerPosition(void);

// --- NSColor (aliased via linker -alias to _OBJC_CLASS_$_NSColor) ---

@interface AoeNSColor : NSObject
@property(nonatomic, strong) UIColor *uiColor;
@end

@implementation AoeNSColor
+ (instancetype)colorWithDeviceRed:(CGFloat)r green:(CGFloat)g blue:(CGFloat)b alpha:(CGFloat)a {
    CGFloat vals[] = {r, g, b, a};
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGColorRef cg = CGColorCreate(cs, vals);
    AoeNSColor *c = [self new];
    c.uiColor = [UIColor colorWithCGColor:cg];
    CGColorRelease(cg);
    CGColorSpaceRelease(cs);
    return c;
}
+ (instancetype)blackColor { return [self colorWithDeviceRed:0 green:0 blue:0 alpha:1]; }
+ (instancetype)whiteColor { return [self colorWithDeviceRed:1 green:1 blue:1 alpha:1]; }
+ (instancetype)clearColor { return [self colorWithDeviceRed:0 green:0 blue:0 alpha:0]; }
- (CGColorRef)CGColor { return self.uiColor.CGColor; }
- (CGFloat)alphaComponent { return CGColorGetAlpha(self.CGColor); }
@end

// --- NSImage ---

@interface NSImage : NSObject <NSCopying> {
    CGImageRef _pixels;
    CGSize _size;
}
- (instancetype)initWithCGImage:(CGImageRef)image size:(CGSize)size;
@property CGSize size;
- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(id)ctx hints:(NSDictionary *)hints CF_RETURNS_NOT_RETAINED;
@end

@implementation NSImage
- (instancetype)initWithCGImage:(CGImageRef)image size:(CGSize)size {
    if (!image) return nil;
    if ((self = [super init])) {
        _pixels = CGImageRetain(image);
        _size = CGSizeEqualToSize(size, CGSizeZero)
            ? CGSizeMake(CGImageGetWidth(image), CGImageGetHeight(image))
            : size;
    }
    return self;
}
- (void)dealloc { if (_pixels) CGImageRelease(_pixels); }
- (CGSize)size { return _size; }
- (void)setSize:(CGSize)size { _size = size; }
- (id)copyWithZone:(NSZone *)zone {
    return [[NSImage allocWithZone:zone] initWithCGImage:_pixels size:_size];
}
- (CGImageRef)CGImageForProposedRect:(CGRect *)rect context:(id)ctx hints:(NSDictionary *)hints {
    (void)rect; (void)ctx; (void)hints;
    return _pixels ? (CGImageRef)CFAutorelease(CGImageRetain(_pixels)) : NULL;
}
@end

#include "CursorContext.h"

// --- NSCursor (renders custom game bitmap cursor when mouse/trackpad is active) ---

@interface NSCursor : NSObject {
    NSImage *_image;
    CGPoint _hotSpot;
    NSString *_gameName;     // lazily identified, see CursorContext.h
}
+ (NSCursor *)arrowCursor;
+ (NSCursor *)currentCursor;
- (instancetype)initWithImage:(NSImage *)image hotSpot:(CGPoint)point;
@property(nonatomic, readonly) NSImage *image;
@property(nonatomic, readonly) CGPoint hotSpot;
- (void)set;
@end

static NSCursor *AoeCurrentCursor;
static UIImageView *AoeCursorView;
static CADisplayLink *AoeCursorLink;
static BOOL AoeShowBitmapCursor;        // only a mouse or trackpad brings the cursor

void AoeSetHardwareCursorVisible(BOOL visible) {
    AoeShowBitmapCursor = visible;
    if (AoeCursorView) AoeCursorView.hidden = !visible;
}

@implementation NSCursor
+ (NSCursor *)currentCursor {
    @synchronized(self) { return AoeCurrentCursor ?: [self arrowCursor]; }
}
+ (NSCursor *)arrowCursor {
    static NSCursor *arrow;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ arrow = [NSCursor new]; });
    return arrow;
}
- (instancetype)initWithImage:(NSImage *)image hotSpot:(CGPoint)point {
    if (!image) return nil;
    if ((self = [super init])) {
        _image = image;
        _hotSpot = point;
    }
    return self;
}
- (NSString *)gameName {
    if (!_gameName) {
        _gameName = AoeIdentifyCursor([_image CGImageForProposedRect:NULL context:nil hints:nil]);
        AOE_LOG("cursor identified: %s", _gameName.UTF8String);
    }
    return _gameName;
}
- (NSImage *)image { return _image; }
- (CGPoint)hotSpot { return _hotSpot; }
- (void)updateCursor:(CADisplayLink *)link {
    (void)link;
    NSCursor *c = [NSCursor currentCursor];
    if (!c->_image || !AoeCursorView.superview || !AoeShowBitmapCursor) return;
    UIWindow *w = AoeCursorView.window;
    if (!w) return;
    CGPoint p = [w convertPoint:AoeUIKitPointerPosition() fromCoordinateSpace:w.screen.coordinateSpace];
    CGRect f = AoeCursorView.frame;
    f.origin = CGPointMake(p.x - c->_hotSpot.x, p.y - c->_hotSpot.y);
    AoeCursorView.frame = f;
    [AoeCursorView.superview bringSubviewToFront:AoeCursorView];
}
- (void)set {
    @synchronized(NSCursor.class) { AoeCurrentCursor = self; }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self->_image) { AoeCursorView.hidden = YES; return; }
        UIWindow *w = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *cand in ((UIWindowScene *)s).windows) if (cand.isKeyWindow) { w = cand; break; }
            if (w) break;
        }
        if (!w) return;
        CGImageRef cg = [self->_image CGImageForProposedRect:NULL context:nil hints:nil];
        CGSize sz = self->_image.size;
        if (!cg || sz.width <= 0 || sz.height <= 0) return;
        if (!AoeCursorView) {
            AoeCursorView = [UIImageView new];
            AoeCursorView.userInteractionEnabled = NO;
            AoeCursorView.accessibilityElementsHidden = YES;
        }
        AoeCursorView.image = [UIImage imageWithCGImage:cg];
        AoeCursorView.frame = (CGRect){CGPointZero, sz};
        AoeCursorView.hidden = !AoeShowBitmapCursor;
        if (AoeCursorView.superview != w) [w addSubview:AoeCursorView];
        if (!AoeCursorLink) {
            AoeCursorLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(updateCursor:)];
            [AoeCursorLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        }
        [self updateCursor:nil];
    });
}
@end

NSString *AoeCurrentCursorName(void) { return NSCursor.currentCursor.gameName; }
NSInteger AoeCurrentCursorKind(void) { return AoeKindForCursorName(AoeCurrentCursorName()); }

void NSBeep(void) {}

// --- NSAlert ---

@interface AoeAlertButton : NSObject
@property(nonatomic, copy) NSString *title, *keyEquivalent;
@property(nonatomic) NSUInteger keyEquivalentModifierMask;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@end
@implementation AoeAlertButton @end

@interface NSAlert : NSObject
@property(nonatomic, copy) NSString *messageText, *informativeText;
@property(nonatomic) NSInteger alertStyle;
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) NSMutableArray<AoeAlertButton *> *deButtons;
@end

@implementation NSAlert
- (id)init {
    if ((self = [super init])) {
        _messageText = @"";
        _informativeText = @"";
        _deButtons = [NSMutableArray array];
    }
    return self;
}
- (id)initWithError:(NSError *)err {
    if ((self = [self init])) {
        self.messageText = err.localizedDescription ?: @"";
        self.informativeText = err.localizedRecoverySuggestion ?: err.localizedFailureReason ?: @"";
    }
    return self;
}
+ (id)alertWithError:(NSError *)err { return [[self alloc] initWithError:err]; }
- (void)setAccessoryView:(id)view { (void)view; }
- (NSArray *)buttons { return self.deButtons.copy; }
- (id)addButtonWithTitle:(NSString *)title {
    AoeAlertButton *b = [AoeAlertButton new];
    b.title = title;
    b.enabled = YES;
    b.keyEquivalent = self.deButtons.count == 0 ? @"\r" : @"";
    [self.deButtons addObject:b];
    return b;
}
- (void)setShowsSuppressionButton:(BOOL)show { (void)show; }
- (BOOL)showsSuppressionButton { return NO; }
- (NSInteger)runModal {
    UIWindow *w = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *cand in ((UIWindowScene *)s).windows) if (cand.isKeyWindow) { w = cand; break; }
        if (w) break;
    }
    UIViewController *vc = w.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    if (!vc) return 1000;
    if (!self.deButtons.count) [self addButtonWithTitle:@"OK"];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:self.messageText
                                                                   message:self.informativeText
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __block BOOL done = NO;
    __block NSInteger resp = 1000;
    for (NSUInteger i = 0; i < self.deButtons.count; i++) {
        AoeAlertButton *b = self.deButtons[i];
        UIAlertAction *act = [UIAlertAction actionWithTitle:b.title style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            (void)a;
            resp = 1000 + (NSInteger)i;
            done = YES;
        }];
        act.enabled = b.enabled;
        [alert addAction:act];
    }
    [vc presentViewController:alert animated:NO completion:nil];
    while (!done) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
    return resp;
}
@end

// --- NSMenu / NSMenuItem ---

@class NSMenu;
@interface NSMenuItem : NSObject
@property(nonatomic, copy) NSString *title, *keyEquivalent;
@property(nonatomic) NSUInteger keyEquivalentModifierMask;
@property(nonatomic) SEL action;
@property(nonatomic, weak) id target;
@property(nonatomic, strong) NSMenu *submenu;
@property(nonatomic, weak) NSMenu *menu;
@property(nonatomic) NSInteger tag, state;
@property(nonatomic, getter=isEnabled) BOOL enabled;
@property(nonatomic, getter=isHidden) BOOL hidden;
@property(nonatomic, getter=isSeparatorItem) BOOL separatorItem;
- (instancetype)initWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key;
@end

@implementation NSMenuItem
- (instancetype)initWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key {
    if ((self = [super init])) {
        _title = [title copy];
        _action = action;
        _keyEquivalent = [key copy];
        _enabled = YES;
        _keyEquivalentModifierMask = 1UL << 20;
    }
    return self;
}
+ (instancetype)separatorItem {
    NSMenuItem *i = [[self alloc] initWithTitle:@"" action:NULL keyEquivalent:@""];
    i.separatorItem = YES;
    return i;
}
@end

@interface NSMenu : NSObject
@property(nonatomic, copy) NSString *title;
@property(nonatomic, weak) id delegate;
@property(nonatomic) BOOL autoenablesItems;
@property(nonatomic, strong) NSMutableArray<NSMenuItem *> *deItems;
- (instancetype)initWithTitle:(NSString *)title;
- (void)addItem:(NSMenuItem *)item;
@end

@implementation NSMenu
+ (void)setMenuBarVisible:(BOOL)visible { (void)visible; }
+ (BOOL)isMenuBarVisible { return NO; }
- (instancetype)initWithTitle:(NSString *)title {
    if ((self = [super init])) {
        _title = [title copy];
        _deItems = [NSMutableArray array];
        _autoenablesItems = YES;
    }
    return self;
}
- (NSArray *)itemArray { return self.deItems.copy; }
- (NSInteger)numberOfItems { return self.deItems.count; }
- (NSInteger)indexOfItem:(NSMenuItem *)item {
    NSUInteger i = [self.deItems indexOfObjectIdenticalTo:item];
    return i == NSNotFound ? -1 : (NSInteger)i;
}
- (NSInteger)indexOfItemWithTitle:(NSString *)title { return [self indexOfItem:[self itemWithTitle:title]]; }
- (NSMenuItem *)itemAtIndex:(NSInteger)index { return self.deItems[index]; }
- (NSMenuItem *)itemWithTag:(NSInteger)tag {
    for (NSMenuItem *i in self.deItems) if (i.tag == tag) return i;
    return nil;
}
- (NSMenuItem *)itemWithTitle:(NSString *)title {
    for (NSMenuItem *i in self.deItems) if ([i.title isEqualToString:title]) return i;
    return nil;
}
- (void)insertItem:(NSMenuItem *)item atIndex:(NSInteger)index {
    if (!item || item.menu) return;
    [self.deItems insertObject:item atIndex:index];
    item.menu = self;
}
- (void)addItem:(NSMenuItem *)item { [self insertItem:item atIndex:self.deItems.count]; }
- (NSMenuItem *)addItemWithTitle:(NSString *)title action:(SEL)action keyEquivalent:(NSString *)key {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key];
    [self addItem:i];
    return i;
}
- (void)removeItem:(NSMenuItem *)item {
    if (item.menu == self) { [self.deItems removeObjectIdenticalTo:item]; item.menu = nil; }
}
- (void)removeItemAtIndex:(NSInteger)index { [self removeItem:self.deItems[index]]; }
- (void)removeAllItems { for (NSMenuItem *i in self.deItems) i.menu = nil; [self.deItems removeAllObjects]; }
- (void)setSubmenu:(NSMenu *)sub forItem:(NSMenuItem *)item { item.submenu = sub; }
@end

// --- NSPasteboard (avoids spurious iOS paste permission prompt at startup) ---

static CFTimeInterval AoePasteAllowedUntil;
void AoeArmUserPaste(void) { AoePasteAllowedUntil = CACurrentMediaTime() + 2.0; }

@interface NSPasteboard : NSObject
@property(nonatomic, strong) UIPasteboard *uiPasteboard;
@end

@implementation NSPasteboard
+ (instancetype)generalPasteboard {
    static NSPasteboard *board;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        board = [self new];
        board.uiPasteboard = UIPasteboard.generalPasteboard;
    });
    return board;
}
- (NSInteger)changeCount { return self.uiPasteboard.changeCount; }
- (NSArray *)types { return self.uiPasteboard.hasStrings ? @[@"public.utf8-plain-text"] : @[]; }
- (NSString *)stringForType:(NSString *)type {
    if (![type isEqualToString:@"public.utf8-plain-text"]) return nil;
    if (CACurrentMediaTime() > AoePasteAllowedUntil) return nil;
    return self.uiPasteboard.string;
}
- (NSString *)availableTypeFromArray:(NSArray<NSString *> *)types {
    for (NSString *t in types) {
        if ([t isEqualToString:@"public.utf8-plain-text"] && self.uiPasteboard.hasStrings) return t;
    }
    return nil;
}
@end

// --- NSTrackingArea ---

@interface NSTrackingArea : NSObject
@property(nonatomic, readonly) CGRect rect;
@property(nonatomic, readonly) NSUInteger options;
@property(nonatomic, weak, readonly) id owner;
@property(nonatomic, copy, readonly) NSDictionary *userInfo;
@end

@implementation NSTrackingArea
- (id)initWithRect:(CGRect)rect options:(NSUInteger)options owner:(id)owner userInfo:(NSDictionary *)info {
    if ((self = [super init])) {
        _rect = rect;
        _options = options;
        _owner = owner;
        _userInfo = [info copy];
    }
    return self;
}
@end
