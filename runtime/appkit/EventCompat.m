// Zero-latency NSEvent, event queue, and UIKit pointer state tracker.
// Unlike Simulator-era bridges, mouse/trackpad clicks dispatch immediately
// without an artificial 100 ms hold or 2-frame composition stall.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include "AoeCompat.h"

// --- Pointer State Tracker ---

@interface AoePointerTracker : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic) CGPoint position;
@property(nonatomic) BOOL owned;     // a touch map pan drives the pointer
@property(nonatomic) BOOL parked;    // fingers are in use: there is no pointer
@property(nonatomic, weak) UIWindow *window;
@end

// A hovering Pencil reports a height; a mouse never does. The height may be 0 for a moment.
BOOL AoeHoverIsPencil(UIHoverGestureRecognizer *g) {
    static NSTimeInterval seen;
    NSTimeInterval now = CACurrentMediaTime();
    if (@available(iOS 16.1, *)) if (g.zOffset > 0) seen = now;
    return seen > 0 && now - seen < 0.15;
}

// Outside of every window, so the game lights up nothing and shows no tooltip.
static const CGPoint AoeParkedPointer = { -1000, -1000 };

@implementation AoePointerTracker
- (void)track:(UIGestureRecognizer *)gesture {
    if (gesture.state == UIGestureRecognizerStateCancelled || gesture.state == UIGestureRecognizerStateFailed) return;
    // Ignore Apple Pencil hover-end (UIKit reports 0,0 when tip lifts out of range).
    if ([gesture isKindOfClass:UIHoverGestureRecognizer.class] && gesture.state == UIGestureRecognizerStateEnded) return;
    if ([gesture isKindOfClass:UIHoverGestureRecognizer.class] && AoeHoverIsPencil((UIHoverGestureRecognizer *)gesture)) return;
    if (self.owned) return;
    CGPoint local = [gesture locationInView:self.window];
    CGPoint global = [self.window convertPoint:local toCoordinateSpace:self.window.screen.coordinateSpace];
    @synchronized(self) {
        self.position = global;
        self.parked = NO;
    }
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    (void)a; (void)b;
    return YES;
}
@end

static AoePointerTracker *AoePointer;

void AoeInstallTouchPointer(void) {
    if (AoePointer) return;
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) { window = w; break; }
        }
        if (window) break;
    }
    if (!window) return;
    AoePointer = [AoePointerTracker new];
    AoePointer.window = window;
    AoePointer.position = AoeParkedPointer;
    AoePointer.parked = YES;

    UILongPressGestureRecognizer *touch = [[UILongPressGestureRecognizer alloc] initWithTarget:AoePointer action:@selector(track:)];
    // Fingers and Pencil set the pointer through their own mouse events; tracking them here as well
    // would overwrite the pan anchor and the pinch midpoint.
    touch.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
    touch.minimumPressDuration = 0;
    touch.allowableMovement = CGFLOAT_MAX;
    touch.cancelsTouchesInView = NO;
    touch.delaysTouchesBegan = NO;
    touch.delaysTouchesEnded = NO;
    touch.delegate = AoePointer;
    [window addGestureRecognizer:touch];

    UIHoverGestureRecognizer *hover = [[UIHoverGestureRecognizer alloc] initWithTarget:AoePointer action:@selector(track:)];
    hover.allowedTouchTypes = @[@(UITouchTypeIndirectPointer)];
    hover.cancelsTouchesInView = NO;
    hover.delegate = AoePointer;
    [window addGestureRecognizer:hover];
}

CGPoint AoeUIKitPointerPosition(void) {
    if (!AoePointer) return CGPointZero;
    @synchronized(AoePointer) { return AoePointer.position; }
}

CGFloat AoeUIKitPointerScreenMaxY(void) {
    if (!AoePointer || !AoePointer.window.screen) return UIScreen.mainScreen.bounds.size.height;
    return CGRectGetMaxY(AoePointer.window.screen.bounds);
}

void AoeUIKitSetPointerPosition(CGPoint point) {
    if (!AoePointer) return;
    @synchronized(AoePointer) { AoePointer.position = point; AoePointer.parked = NO; }
}

void AoeUIKitParkPointer(void) {
    if (!AoePointer) return;
    @synchronized(AoePointer) { AoePointer.position = AoeParkedPointer; AoePointer.parked = YES; }
}

BOOL AoeUIKitPointerParked(void) {
    if (!AoePointer) return YES;
    @synchronized(AoePointer) { return AoePointer.parked; }
}

// The game moves the pointer itself, to keep it inside its window. Not while there is none.
void AoeUIKitWarpPointer(CGPoint point) {
    if (!AoePointer) return;
    @synchronized(AoePointer) { if (!AoePointer.parked) AoePointer.position = point; }
}

void AoeUIKitSetPointerOwned(BOOL owned) { AoePointer.owned = owned; }

// --- NSEvent ---

@interface NSEvent : NSObject
@property(nonatomic) NSUInteger type, modifierFlags;
@property(nonatomic) CGPoint locationInWindow;
@property(nonatomic) NSTimeInterval timestamp;
@property(nonatomic) NSInteger windowNumber, data1, data2;
@property(nonatomic) int16_t subtype;
@property(nonatomic) NSInteger buttonNumber, clickCount, eventNumber;
@property(nonatomic) CGFloat deltaX, deltaY, deltaZ;
@property(nonatomic) CGFloat scrollingDeltaX, scrollingDeltaY;
@property(nonatomic) BOOL hasPreciseScrollingDeltas, isDirectionInvertedFromDevice;
@property(nonatomic) NSUInteger phase, momentumPhase;
@property(nonatomic) float pressure;
@property(nonatomic, weak) id window;
@property(nonatomic) unsigned short keyCode;
@property(nonatomic, copy) NSString *characters, *charactersIgnoringModifiers;
@property(nonatomic, getter=isARepeat) BOOL ARepeat;
@property(nonatomic, strong) id context, trackingArea;
@property(nonatomic) BOOL deFromTouch;
@end

@implementation NSEvent
+ (CGPoint)mouseLocation {
    CGPoint pt = AoeUIKitPointerPosition();
    return CGPointMake(pt.x, AoeUIKitPointerScreenMaxY() - pt.y);
}
+ (NSTimeInterval)doubleClickInterval {
    return 0.3;
}
+ (NSEvent *)otherEventWithType:(NSUInteger)type location:(CGPoint)location modifierFlags:(NSUInteger)flags
                      timestamp:(NSTimeInterval)timestamp windowNumber:(NSInteger)number context:(id)context
                        subtype:(int16_t)subtype data1:(NSInteger)data1 data2:(NSInteger)data2 {
    NSEvent *ev = [self new];
    ev.type = type;
    ev.locationInWindow = location;
    ev.modifierFlags = flags;
    ev.timestamp = timestamp;
    ev.windowNumber = number;
    ev.context = context;
    ev.subtype = subtype;
    ev.data1 = data1;
    ev.data2 = data2;
    return ev;
}
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    AOE_LOG("UNSUPPORTED_SELECTOR -[NSEvent %s]", sel_getName(sel));
    AoeUnsupported("NSEvent");
}
+ (BOOL)resolveClassMethod:(SEL)sel {
    AOE_LOG("UNSUPPORTED_SELECTOR +[NSEvent %s]", sel_getName(sel));
    AoeUnsupported("NSEvent");
}
@end

// --- Event Queue ---

@interface AoeEventQueue : NSObject
@property(nonatomic, strong) NSMutableArray<NSEvent *> *events;
- (void)post:(NSEvent *)event atStart:(BOOL)atStart;
- (NSEvent *)next:(NSUInteger)mask until:(NSDate *)date mode:(NSString *)mode dequeue:(BOOL)dequeue;
@end

@implementation AoeEventQueue
- (instancetype)init {
    if ((self = [super init])) _events = [NSMutableArray array];
    return self;
}
- (void)post:(NSEvent *)event atStart:(BOOL)atStart {
    if (!event) return;
    @synchronized(self) {
        // Touch moves the game has not read yet are merged, so slow frames never build up lag.
        // Hardware mouse events are always delivered one by one.
        NSEvent *last = self.events.lastObject;
        if (!atStart && event.deFromTouch && last.deFromTouch && last.type == event.type &&
            event.type >= 5 && event.type <= 7 && last.window == event.window) {
            event.deltaX += last.deltaX;
            event.deltaY += last.deltaY;
            [self.events removeLastObject];
        }
        if (atStart) [self.events insertObject:event atIndex:0];
        else [self.events addObject:event];
    }
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
- (NSEvent *)next:(NSUInteger)mask until:(NSDate *)date mode:(NSString *)mode dequeue:(BOOL)dequeue {
    for (;;) {
        @synchronized(self) {
            for (NSUInteger i = 0; i < self.events.count; i++) {
                NSEvent *ev = self.events[i];
                if (ev.type < 64 && (mask & (1ULL << ev.type))) {
                    if (dequeue) [self.events removeObjectAtIndex:i];
                    return ev;
                }
            }
        }
        NSTimeInterval rem = date ? date.timeIntervalSinceNow : 0;
        if (rem <= 0) return nil;
        CFStringRef cfMode = mode ? (__bridge CFStringRef)mode : kCFRunLoopDefaultMode;
        SInt32 res = CFRunLoopRunInMode(cfMode, MIN(rem, 0.008), true);
        if (res == kCFRunLoopRunFinished) {
            [NSThread sleepForTimeInterval:MIN(MAX(0, date.timeIntervalSinceNow), 0.005)];
        }
    }
}
@end
