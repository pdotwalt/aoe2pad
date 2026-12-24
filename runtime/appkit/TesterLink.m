// Lets someone at another computer try this copy for a while: their touches arrive as real ones,
// and they see what the app shows. For test builds only, which name a server in their Info.plist
// (Aoe2PadPlayURL). The player starts it with a link, iPadOS asks before the screen is recorded, a
// label is there as long as it runs, and a tap on the label ends it. It never starts by itself and
// sees nothing outside of this app.
#import <ReplayKit/ReplayKit.h>
#import <CoreImage/CoreImage.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include "AoeCompat.h"
#include "GameBridge.h"
#include "TesterLink.h"

// --- Real touches ---

@interface UITouch (AoeTester)
- (void)setWindow:(UIWindow *)window;
- (void)setView:(UIView *)view;
- (void)setTapCount:(NSUInteger)count;
- (void)setTimestamp:(NSTimeInterval)time;
- (void)setPhase:(UITouchPhase)phase;
- (void)setGestureView:(UIView *)view;
- (void)_setLocationInWindow:(CGPoint)point resetPrevious:(BOOL)reset;
- (void)_setIsFirstTouchForView:(BOOL)first;
- (void)_setIsTapToClick:(BOOL)click;
- (void)_setHidEvent:(void *)event;
- (void)_setType:(UITouchType)type;
@end
@interface UIEvent (AoeTester)
- (void)_clearTouches;
- (void)_addTouch:(UITouch *)touch forDelayedDelivery:(BOOL)delayed;
- (void)_setHIDEvent:(void *)event;
@end
@interface UIApplication (AoeTester)
- (UIEvent *)_touchesEvent;
@end

typedef struct {
    void *(*hand)(CFAllocatorRef, uint64_t, uint32_t type, uint32_t index, uint32_t identity, uint32_t mask, uint32_t buttons,
                  double, double, double, double, double, Boolean range, Boolean touch, uint32_t options);
    void *(*finger)(CFAllocatorRef, uint64_t, uint32_t index, uint32_t identity, uint32_t mask, double x, double y, double z,
                    double pressure, double twist, double minor, double major, double quality, double density, double irregularity,
                    Boolean range, Boolean touch, uint32_t options);
    void (*set)(void *, uint32_t field, int value);
    void (*append)(void *, void *);
} AoeHID;

static const AoeHID *AoeHIDFunctions(void) {
    static AoeHID f;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        f.hand = dlsym(kit, "IOHIDEventCreateDigitizerEvent");
        f.finger = dlsym(kit, "IOHIDEventCreateDigitizerFingerEventWithQuality");
        f.set = dlsym(kit, "IOHIDEventSetIntegerValue");
        f.append = dlsym(kit, "IOHIDEventAppendEvent");
    });
    return f.hand && f.finger && f.set && f.append ? &f : NULL;
}

static void *AoeHIDEvent(NSArray<UITouch *> *touches) {
    enum { Hand = 3, Range = 1, Touch = 2, Position = 4, DisplayIntegrated = (11 << 16) + 25 };
    const AoeHID *f = AoeHIDFunctions();
    if (!f) return NULL;
    uint64_t now = mach_absolute_time();
    void *hand = f->hand(kCFAllocatorDefault, now, Hand, 0, 0, Touch, 0, 0, 0, 0, 0, 0, 0, 1, 0);
    f->set(hand, DisplayIntegrated, 1);
    uint32_t index = 0;
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:t.window];
        Boolean down = t.phase != UITouchPhaseEnded;
        void *finger = f->finger(kCFAllocatorDefault, now, ++index, 2, t.phase == UITouchPhaseMoved ? Position : Range | Touch,
                                 p.x, p.y, 0, 0, 0, 5, 5, 1, 1, 1, down, down, 0);
        f->set(finger, DisplayIntegrated, 1);
        f->append(hand, finger);
        CFRelease(finger);
    }
    return hand;
}

static void AoeSetHID(UITouch *t) {
    void *e = AoeHIDEvent(@[t]);
    if (!e) return;
    [t _setHidEvent:e];
    CFRelease(e);
}

static UIWindow *AoeLabelWindow;

static UITouch *AoeNewTouch(CGPoint screen, BOOL pencil) {
    NSArray *windows = [UIApplication.sharedApplication.windows sortedArrayUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        return a.windowLevel < b.windowLevel ? NSOrderedDescending : a.windowLevel > b.windowLevel ? NSOrderedAscending : NSOrderedSame;
    }];
    UIWindow *window = nil;
    UIView *view = nil;
    CGPoint p = screen;
    for (UIWindow *w in windows) {
        if (w.hidden || w.alpha < 0.01 || w == AoeLabelWindow || !w.userInteractionEnabled) continue;
        p = [w convertPoint:screen fromCoordinateSpace:w.screen.coordinateSpace];
        view = [w hitTest:p withEvent:nil];
        if (view) { window = w; break; }
    }
    if (!view) return nil;
    UITouch *t = [UITouch new];
    [t setWindow:window];               // first, it resets the rest
    [t setTapCount:1];
    [t _setLocationInWindow:p resetPrevious:YES];
    [t setView:view];
    [t setPhase:UITouchPhaseBegan];
    if ([t respondsToSelector:@selector(_setIsFirstTouchForView:)]) [t _setIsFirstTouchForView:YES];
    if ([t respondsToSelector:@selector(_setIsTapToClick:)]) [t _setIsTapToClick:NO];
    if (pencil && [t respondsToSelector:@selector(_setType:)]) [t _setType:UITouchTypePencil];
    [t setTimestamp:NSProcessInfo.processInfo.systemUptime];
    if ([t respondsToSelector:@selector(setGestureView:)]) [t setGestureView:view];
    AoeSetHID(t);
    return t;
}

static void AoeMoveTouch(UITouch *t, CGPoint screen, UITouchPhase phase) {
    CGPoint p = [t.window convertPoint:screen fromCoordinateSpace:t.window.screen.coordinateSpace];
    [t setTimestamp:NSProcessInfo.processInfo.systemUptime];
    [t _setLocationInWindow:p resetPrevious:NO];
    [t setPhase:phase];
}

static void AoeSendTouches(NSArray<UITouch *> *touches) {
    if (!touches.count) return;
    UIEvent *e = [UIApplication.sharedApplication _touchesEvent];
    [e _clearTouches];
    void *hid = AoeHIDEvent(touches);
    if (hid) { [e _setHIDEvent:hid]; CFRelease(hid); }
    for (UITouch *t in touches) [e _addTouch:t forDelayedDelivery:NO];
    [UIApplication.sharedApplication sendEvent:e];
}

// --- Playing a command ---

@interface AoeTesterFinger : NSObject
@property(nonatomic, copy) NSArray<NSArray<NSNumber *> *> *path;
@property(nonatomic) BOOL pencil, over;
@property(nonatomic, strong) UITouch *touch;
@end
@implementation AoeTesterFinger
- (double)begins { return self.path.firstObject[0].doubleValue; }
- (double)ends { return self.path.lastObject[0].doubleValue; }
- (CGPoint)at:(double)t {
    NSArray<NSNumber *> *a = self.path.firstObject;
    for (NSArray<NSNumber *> *b in self.path) {
        double t0 = a[0].doubleValue, t1 = b[0].doubleValue;
        if (t <= t1) {
            double k = t1 > t0 ? fmin(fmax((t - t0) / (t1 - t0), 0), 1) : 1;
            return CGPointMake(a[1].doubleValue + (b[1].doubleValue - a[1].doubleValue) * k,
                               a[2].doubleValue + (b[2].doubleValue - a[2].doubleValue) * k);
        }
        a = b;
    }
    return CGPointMake(a[1].doubleValue, a[2].doubleValue);
}
@end

@interface AoeTesterRun : NSObject
@property(nonatomic, copy) NSArray<AoeTesterFinger *> *fingers;
@property(nonatomic, copy) NSArray<NSNumber *> *shots;
@property(nonatomic) NSUInteger shotsTaken;
@property(nonatomic) NSTimeInterval began;
@property(nonatomic, strong) CADisplayLink *link;
@property(nonatomic, copy) void (^shot)(NSUInteger, NSTimeInterval);
@property(nonatomic, copy) void (^done)(void);
@end
@implementation AoeTesterRun
- (void)start {
    self.began = CACurrentMediaTime();
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    if (@available(iOS 15.0, *)) self.link.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)tick {
    double t = CACurrentMediaTime() - self.began;
    NSMutableArray<UITouch *> *now = [NSMutableArray array];
    BOOL busy = NO;
    for (AoeTesterFinger *f in self.fingers) {
        if (f.over) continue;
        busy = YES;
        if (!f.touch) {
            if (t < f.begins) continue;
            f.touch = AoeNewTouch([f at:f.begins], f.pencil);
            if (!f.touch) { f.over = YES; continue; }
        } else {
            CGPoint p = [f at:t], was = [f.touch locationInView:nil];
            BOOL ends = t >= f.ends;
            AoeMoveTouch(f.touch, p, ends ? UITouchPhaseEnded : hypot(p.x - was.x, p.y - was.y) > 0.01 ? UITouchPhaseMoved : UITouchPhaseStationary);
            f.over = ends;
        }
        [now addObject:f.touch];
    }
    AoeSendTouches(now);
    while (self.shotsTaken < self.shots.count && t >= self.shots[self.shotsTaken].doubleValue) {
        if (self.shot) self.shot(self.shotsTaken, self.began);
        self.shotsTaken++;
    }
    if (busy || self.shotsTaken < self.shots.count) return;
    [self.link invalidate];
    self.link = nil;
    if (self.done) self.done();
}
@end

static AoeTesterRun *AoeRun;

void AoeTesterPlay(NSDictionary *command, void (^shot)(NSUInteger, NSTimeInterval), void (^done)(void)) {
    NSMutableArray *fingers = [NSMutableArray array];
    for (NSDictionary *d in command[@"fingers"]) {
        AoeTesterFinger *f = [AoeTesterFinger new];
        f.path = d[@"path"];
        f.pencil = [d[@"pencil"] boolValue];
        if (f.path.count) [fingers addObject:f];
    }
    AoeRun = [AoeTesterRun new];
    AoeRun.fingers = fingers;
    AoeRun.shots = [command[@"shots"] sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    AoeRun.shot = shot;
    AoeRun.done = done;
    [AoeRun start];
}

// --- Pictures ---

static os_unfair_lock FrameLock = OS_UNFAIR_LOCK_INIT;
static CVPixelBufferRef Frame;                  // the last one of the screen recording
static NSTimeInterval FrameTime;
static BOOL Recording, WithoutRecording;

static void AoeKeepFrame(CMSampleBufferRef sample) {
    CVPixelBufferRef b = CMSampleBufferIsValid(sample) ? CMSampleBufferGetImageBuffer(sample) : NULL;
    if (!b) return;
    CVPixelBufferRetain(b);
    os_unfair_lock_lock(&FrameLock);
    CVPixelBufferRef old = Frame;
    Frame = b;
    FrameTime = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample));
    os_unfair_lock_unlock(&FrameLock);
    if (old) CVPixelBufferRelease(old);
}
static void AoeForgetFrame(void) {
    os_unfair_lock_lock(&FrameLock);
    CVPixelBufferRef old = Frame;
    Frame = NULL;
    os_unfair_lock_unlock(&FrameLock);
    if (old) CVPixelBufferRelease(old);
}

NSData *AoeTesterPicture(void) {                // main thread; without a recording
    CGRect all = UIScreen.mainScreen.bounds;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    format.opaque = YES;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:all format:format];
    NSArray *windows = [UIApplication.sharedApplication.windows sortedArrayUsingDescriptors:@[[NSSortDescriptor sortDescriptorWithKey:@"windowLevel" ascending:YES]]];
    return [r JPEGDataWithCompressionQuality:0.75 actions:^(UIGraphicsImageRendererContext *c) {
        (void)c;
        for (UIWindow *w in windows) if (!w.hidden) [w drawViewHierarchyInRect:w.frame afterScreenUpdates:NO];
    }];
}

// `crop` is a part of the screen, 0..1, for looking closely.
static NSData *AoeEncode(CVPixelBufferRef buffer, BOOL upsideDown, CGRect crop, double width) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ context = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}]; });
    CIImage *i = [CIImage imageWithCVPixelBuffer:buffer];
    if (i.extent.size.height > i.extent.size.width)     // the app only runs sideways
        i = [i imageByApplyingCGOrientation:upsideDown ? kCGImagePropertyOrientationRight : kCGImagePropertyOrientationLeft];
    CGRect e = i.extent;
    if (!CGRectIsEmpty(crop)) {
        e = CGRectMake(e.origin.x + crop.origin.x * e.size.width, e.origin.y + (1 - crop.origin.y - crop.size.height) * e.size.height,
                       crop.size.width * e.size.width, crop.size.height * e.size.height);
        i = [i imageByCroppingToRect:e];
    }
    double k = fmin(width / e.size.width, 1);
    i = [i imageByApplyingTransform:CGAffineTransformMakeScale(k, k)];
    CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    NSData *jpeg = [context JPEGRepresentationOfImage:i colorSpace:rgb options:@{(id)kCGImageDestinationLossyCompressionQuality: @0.75}];
    CGColorSpaceRelease(rgb);
    return jpeg;
}

// --- The other computer ---

@interface AoeTesterLink : NSObject
@property(nonatomic, copy) NSString *base;
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic) NSInteger last;            // number of the last command
@property(nonatomic) BOOL on;
@property(nonatomic, strong) dispatch_queue_t work;
@end

@implementation AoeTesterLink
+ (instancetype)shared {
    static AoeTesterLink *link;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ link = [self new]; });
    return link;
}

- (NSMutableURLRequest *)request:(NSString *)path body:(NSData *)body {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[self.base stringByAppendingString:path]]];
    if (body) { r.HTTPMethod = @"POST"; r.HTTPBody = body; }
    return r;
}

- (NSDictionary *)state {
    AoeGameState s = AoeBridgeState();
    CGSize size = UIScreen.mainScreen.bounds.size;
    NSArray *selections = @[@"nothing", @"army", @"villagers", @"building", @"other"], *modes = @[@"normal", @"placing", @"drawing a wall", @"targeting"];
    return @{@"width": @(size.width), @"height": @(size.height), @"match": @(s.inMatch), @"menu": @(s.menu), @"direct": @(AoeBridgeDirect()),
             @"selection": selections[s.selection], @"mode": modes[s.mode], @"recorded": @(Recording),
             @"battery": @(UIDevice.currentDevice.batteryLevel)};
}

- (void)start {
    if (self.on) return;
    NSString *base = [NSBundle.mainBundle objectForInfoDictionaryKey:@"Aoe2PadPlayURL"];
    if (![base isKindOfClass:NSString.class] || !base.length) return;
    self.base = base;
    self.on = YES;
    self.last = -1;
    if (!self.work) self.work = dispatch_queue_create("aoe2pad.testers", DISPATCH_QUEUE_SERIAL);
    NSURLSessionConfiguration *c = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    c.timeoutIntervalForRequest = 40;
    c.HTTPMaximumConnectionsPerHost = 6;
    self.session = [NSURLSession sessionWithConfiguration:c];
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    [self showLabel];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(stop) name:UIApplicationDidEnterBackgroundNotification object:nil];

    RPScreenRecorder *recorder = RPScreenRecorder.sharedRecorder;
    if (WithoutRecording || !recorder.available) { [self poll]; return; }
    recorder.microphoneEnabled = NO;
    recorder.cameraEnabled = NO;
    [recorder startCaptureWithHandler:^(CMSampleBufferRef sample, RPSampleBufferType type, NSError *error) {
        if (type == RPSampleBufferTypeVideo && !error) AoeKeepFrame(sample);
    } completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            Recording = !error;
            [self poll];
        });
    }];
}

- (void)stop {
    if (!self.on) return;
    self.on = NO;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.session invalidateAndCancel];
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    AoeLabelWindow.hidden = YES;
    AoeLabelWindow = nil;
    if (Recording) [RPScreenRecorder.sharedRecorder stopCaptureWithHandler:^(NSError *error) { (void)error; AoeForgetFrame(); }];
    Recording = NO;
}

- (void)poll {
    if (!self.on) return;
    NSData *state = [NSJSONSerialization dataWithJSONObject:[self state] options:0 error:nil];
    NSString *path = [NSString stringWithFormat:@"/next?after=%ld", (long)self.last];
    [[self.session dataTaskWithRequest:[self request:path body:state] completionHandler:^(NSData *data, NSURLResponse *r, NSError *error) {
        id command = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, error ? 2 * NSEC_PER_SEC : 0), dispatch_get_main_queue(), ^{
            if ([command isKindOfClass:NSDictionary.class] && ((NSHTTPURLResponse *)r).statusCode == 200) [self run:command];
            else [self poll];
        });
    }] resume];
}

- (void)run:(NSDictionary *)command {
    if (!self.on) return;
    NSInteger number = self.last = [command[@"id"] integerValue];
    NSArray<NSNumber *> *c = command[@"crop"];
    CGRect crop = c.count == 4 ? CGRectMake(c[0].doubleValue, c[1].doubleValue, c[2].doubleValue, c[3].doubleValue) : CGRectZero;
    double width = [command[@"width"] doubleValue] ?: 1376;
    dispatch_group_t uploads = dispatch_group_create();
    AoeTesterPlay(command, ^(NSUInteger n, NSTimeInterval began) {
        BOOL upsideDown = AoeLabelWindow.windowScene.interfaceOrientation == UIInterfaceOrientationLandscapeLeft;
        os_unfair_lock_lock(&FrameLock);
        CVPixelBufferRef frame = Frame ? CVPixelBufferRetain(Frame) : NULL;
        NSTimeInterval at = frame ? FrameTime : CACurrentMediaTime();
        os_unfair_lock_unlock(&FrameLock);
        NSData *still = frame ? nil : AoeTesterPicture();
        dispatch_group_enter(uploads);
        dispatch_async(self.work, ^{
            NSData *jpeg = still;
            if (frame) {
                @autoreleasepool { jpeg = AoeEncode(frame, upsideDown, crop, width); }
                CVPixelBufferRelease(frame);
            }
            NSString *path = [NSString stringWithFormat:@"/frame?id=%ld&n=%lu&t=%.4f", (long)number, (unsigned long)n, at - began];
            [[self.session dataTaskWithRequest:[self request:path body:jpeg ?: NSData.data] completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                (void)d; (void)r; (void)e;
                dispatch_group_leave(uploads);
            }] resume];
        });
    }, ^{
        dispatch_group_notify(uploads, dispatch_get_main_queue(), ^{
            if (!self.on) return;
            NSData *state = [NSJSONSerialization dataWithJSONObject:[self state] options:0 error:nil];
            NSString *path = [NSString stringWithFormat:@"/done?id=%ld", (long)number];
            [[self.session dataTaskWithRequest:[self request:path body:state] completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                (void)d; (void)r; (void)e;
                dispatch_async(dispatch_get_main_queue(), ^{ [self poll]; });
            }] resume];
        });
    });
}

- (void)showLabel {
    CGRect all = UIScreen.mainScreen.bounds;
    // At the left edge, where neither the main menu nor a match has anything.
    CGRect place = CGRectMake(4, all.size.height * 0.24, 66, 18);
    UIWindow *w = [[UIWindow alloc] initWithFrame:place];
    UIViewController *vc = [UIViewController new];
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    [b setTitle:@"● Testers" forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold];
    b.backgroundColor = [UIColor colorWithRed:0.65 green:0.1 blue:0.08 alpha:0.85];
    b.layer.cornerRadius = 9;
    b.accessibilityLabel = @"Stop the testers";
    [b addTarget:self action:@selector(stop) forControlEvents:UIControlEventTouchUpInside];
    b.frame = CGRectMake(0, 0, place.size.width, place.size.height);
    b.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    vc.view = b;
    w.rootViewController = vc;
    w.windowLevel = UIWindowLevelAlert + 10;
    w.hidden = NO;
    AoeLabelWindow = w;
}
@end

void AoeTesterLinkStart(void) { [AoeTesterLink.shared start]; }
void AoeTesterLinkStop(void) { [AoeTesterLink.shared stop]; }

void AoeTesterLinkCheckLaunch(void) {
    const char *on = getenv("AOE2PAD_TESTERS");
    if (!on || strcmp(on, "1") != 0) return;
    WithoutRecording = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ AoeTesterLinkStart(); });
}

BOOL AoeTesterLinkOpens(NSURL *url) {
    if (![url.scheme.lowercaseString isEqualToString:@"aoe2pad-testers"]) return NO;
    WithoutRecording = NO;
    // The app may still be coming up.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ AoeTesterLinkStart(); });
    return YES;
}
