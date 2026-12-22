// Hardware-first CoreGraphics display & pointer shim for iPadOS.
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <GameController/GameController.h>
#include <stdint.h>
#include <dlfcn.h>
#include "AoeCompat.h"
#include "HardwareKeyMapping.h"

extern uint32_t AoeUIKitDisplayIdentifier(UIScreen *screen);
extern CGRect AoeUIKitScreenBounds(UIScreen *screen);
extern CGPoint AoeUIKitPointerPosition(void);
extern void AoeUIKitSetPointerPosition(CGPoint point);

// --- Display Topology & Modes ---

static UIScreen *AoeScreenForDisplay(uint32_t display) {
    for (UIScreen *screen in UIScreen.screens) {
        if (AoeUIKitDisplayIdentifier(screen) == display) return screen;
    }
    return UIScreen.mainScreen;
}

Boolean AoeCGDisplayIsInMirrorSet(uint32_t display) __asm__("_CGDisplayIsInMirrorSet");
Boolean AoeCGDisplayIsInMirrorSet(uint32_t display) {
    (void)display;
    return false;
}

int32_t AoeCGGetOnlineDisplayList(uint32_t maxDisplays, uint32_t *displays, uint32_t *count)
    __asm__("_CGGetOnlineDisplayList");
int32_t AoeCGGetOnlineDisplayList(uint32_t maxDisplays, uint32_t *displays, uint32_t *count) {
    uint32_t found = 0;
    for (UIScreen *screen in UIScreen.screens) {
        if (displays && found < maxDisplays) displays[found] = AoeUIKitDisplayIdentifier(screen);
        found++;
    }
    if (count) *count = displays ? MIN(found, maxDisplays) : found;
    return 0;
}

CGRect CGDisplayBounds(uint32_t display) {
    UIScreen *screen = AoeScreenForDisplay(display);
    return screen ? AoeUIKitScreenBounds(screen) : CGRectZero;
}

const void *CGDisplayCopyDisplayMode(uint32_t display) {
    UIScreen *screen = AoeScreenForDisplay(display);
    if (!screen) return NULL;
    CGSize pts = AoeUIKitScreenBounds(screen).size;
    NSDictionary *mode = @{
        @"AoeUIKitMode": @YES,
        @"width": @(pts.width),
        @"height": @(pts.height),
        @"refreshRate": @(screen.maximumFramesPerSecond ?: 120),
    };
    return CFBridgingRetain(mode);
}

static NSDictionary *AoeModeDict(const void *mode) {
    if (!mode) return nil;
    id obj = (__bridge id)mode;
    return ([obj isKindOfClass:NSDictionary.class] && [obj[@"AoeUIKitMode"] boolValue]) ? obj : nil;
}

size_t CGDisplayModeGetWidth(const void *mode) { return [AoeModeDict(mode)[@"width"] unsignedLongValue]; }
size_t CGDisplayModeGetHeight(const void *mode) { return [AoeModeDict(mode)[@"height"] unsignedLongValue]; }
double CGDisplayModeGetRefreshRate(const void *mode) { return [AoeModeDict(mode)[@"refreshRate"] doubleValue]; }
uint32_t CGDisplayModeGetIOFlags(const void *mode) { return AoeModeDict(mode) ? 0x3 : 0; } // Valid | Safe
void CGDisplayModeRelease(const void *mode) { if (mode && AoeModeDict(mode)) CFRelease(mode); }

CFArrayRef CGDisplayCopyAllDisplayModes(uint32_t display, CFDictionaryRef options) {
    (void)options;
    const void *mode = CGDisplayCopyDisplayMode(display);
    if (!mode) return NULL;
    CFArrayRef modes = CFArrayCreate(NULL, &mode, 1, &kCFTypeArrayCallBacks);
    CGDisplayModeRelease(mode);
    return modes;
}

// --- Display Reconfiguration Callbacks ---

typedef void (*AoeDisplayReconfigCB)(uint32_t, uint32_t, void *);

@interface AoeDisplayCBRecord : NSObject
@property(nonatomic) AoeDisplayReconfigCB callback;
@property(nonatomic) void *context;
@end
@implementation AoeDisplayCBRecord @end

static NSMutableArray<AoeDisplayCBRecord *> *AoeDisplayCallbacks;

static void AoeEnsureDisplayCallbacks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        AoeDisplayCallbacks = [NSMutableArray array];
        NSArray *events = @[
            @[UIScreenDidConnectNotification, @((1 << 4) | (1 << 8) | (1 << 12))],
            @[UIScreenDidDisconnectNotification, @((1 << 5) | (1 << 9) | (1 << 12))],
            @[UIScreenModeDidChangeNotification, @((1 << 3) | (1 << 12))],
            @[@"AoeUIKitDisplayGeometryDidChange", @((1 << 3) | (1 << 12))],
        ];
        for (NSArray *ev in events) {
            [NSNotificationCenter.defaultCenter addObserverForName:ev[0] object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
                    if (![note.object isKindOfClass:UIScreen.class]) return;
                    uint32_t disp = AoeUIKitDisplayIdentifier(note.object);
                    NSArray *snap;
                    @synchronized(AoeDisplayCallbacks) { snap = AoeDisplayCallbacks.copy; }
                    for (AoeDisplayCBRecord *rec in snap) rec.callback(disp, [ev[1] unsignedIntValue], rec.context);
                }];
        }
    });
}

int32_t CGDisplayRegisterReconfigurationCallback(AoeDisplayReconfigCB cb, void *ctx) {
    if (!cb) return 1001;
    AoeEnsureDisplayCallbacks();
    @synchronized(AoeDisplayCallbacks) {
        for (AoeDisplayCBRecord *r in AoeDisplayCallbacks) {
            if (r.callback == cb && r.context == ctx) return 0;
        }
        AoeDisplayCBRecord *rec = [AoeDisplayCBRecord new];
        rec.callback = cb;
        rec.context = ctx;
        [AoeDisplayCallbacks addObject:rec];
    }
    return 0;
}

int32_t CGDisplayRemoveReconfigurationCallback(AoeDisplayReconfigCB cb, void *ctx) {
    if (!cb) return 1001;
    AoeEnsureDisplayCallbacks();
    @synchronized(AoeDisplayCallbacks) {
        NSIndexSet *idx = [AoeDisplayCallbacks indexesOfObjectsPassingTest:^BOOL(AoeDisplayCBRecord *r, NSUInteger i, BOOL *stop) {
            (void)i; (void)stop;
            return r.callback == cb && r.context == ctx;
        }];
        [AoeDisplayCallbacks removeObjectsAtIndexes:idx];
    }
    return 0;
}

// --- Display Gamma (not supported on UIKit) ---

uint32_t CGDisplayGammaTableCapacity(uint32_t display) { (void)display; return 0; }
int32_t CGGetDisplayTransferByTable(uint32_t d, uint32_t cap, float *r, float *g, float *b, uint32_t *cnt) {
    (void)d; (void)cap; (void)r; (void)g; (void)b;
    if (cnt) *cnt = 0;
    return 1006; // kCGErrorNotImplemented
}
int32_t CGSetDisplayTransferByTable(uint32_t d, uint32_t cnt, const float *r, const float *g, const float *b) {
    (void)d; (void)cnt; (void)r; (void)g; (void)b;
    return 1006;
}

// --- Pointer & Keyboard Event Source ---

@interface AoeEventSource : NSObject
@property(nonatomic) int32_t stateID;
@end
@implementation AoeEventSource @end

const void *CGEventSourceCreate(int32_t stateID) {
    if (stateID < -1 || stateID > 1) return NULL;
    AoeEventSource *src = [AoeEventSource new];
    src.stateID = stateID;
    return CFBridgingRetain(src);
}

void CGEventSourceSetLocalEventsSuppressionInterval(const void *source, double seconds) {
    (void)source; (void)seconds;
}

const void *CGEventCreate(const void *source) {
    (void)source;
    CGPoint pt = AoeUIKitPointerPosition();
    NSDictionary *snap = @{@"AoePointerSnap": @YES, @"x": @(pt.x), @"y": @(pt.y)};
    return CFBridgingRetain(snap);
}

CGPoint CGEventGetLocation(const void *event) {
    id obj = (__bridge id)event;
    if (![obj isKindOfClass:NSDictionary.class] || ![obj[@"AoePointerSnap"] boolValue]) return CGPointZero;
    return CGPointMake([obj[@"x"] doubleValue], [obj[@"y"] doubleValue]);
}

bool CGEventSourceKeyState(int32_t source, uint16_t key) {
    (void)source;
    static bool (*virtualHeld)(uint16_t);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ virtualHeld = dlsym(RTLD_DEFAULT, "AoeVirtualKeyIsHeld"); });
    if (virtualHeld && virtualHeld(key)) return true;
    GCKeyboardInput *kb = GCKeyboard.coalescedKeyboard.keyboardInput;
    if (!kb) return false;
    NSInteger hid = AoeHardwareUsageForMac(key);
    if (hid < 0) return false;
    return [kb buttonForKeyCode:hid].isPressed;
}

int32_t CGWarpMouseCursorPosition(CGPoint point) {
    if (!isfinite(point.x) || !isfinite(point.y)) return 1001;
    AoeUIKitSetPointerPosition(point);
    return 0;
}

int32_t CGAssociateMouseAndMouseCursorPosition(boolean_t connected) {
    (void)connected;
    return 0;
}

const void *CGDirectDisplayCopyCurrentMetalDevice(uint32_t display) {
    (void)display;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    return dev ? CFBridgingRetain(dev) : NULL;
}

CGSize CGDisplayScreenSize(uint32_t display) {
    UIScreen *screen = AoeScreenForDisplay(display);
    CGRect b = screen ? AoeUIKitScreenBounds(screen) : CGRectMake(0, 0, 1376, 1032);
    // Approximate physical mm for 13-inch iPad Pro M4 (~132 pt/inch -> 0.1924 mm/pt).
    return CGSizeMake(b.size.width * 0.1924, b.size.height * 0.1924);
}

size_t CGDisplayBitsPerPixel(uint32_t display) {
    (void)display;
    return 32;
}

bool CGEventSourceButtonState(int32_t stateID, uint32_t button) {
    (void)stateID; (void)button;
    return false;
}

CFDictionaryRef CGSessionCopyCurrentDictionary(void) {
    return NULL;
}
