// CVDisplayLink -> ProMotion 120 Hz CADisplayLink bridge with synchronous teardown.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreVideo/CVBase.h>
#import <CoreVideo/CVReturn.h>
#include <mach/mach_time.h>

typedef void *AoeCVDisplayLinkRef;
typedef CVReturn (*AoeCVDisplayLinkCallback)(AoeCVDisplayLinkRef, const CVTimeStamp *,
                                             const CVTimeStamp *, CVOptionFlags, CVOptionFlags *, void *);

@interface AoeCVDisplayLink : NSObject
@property(nonatomic, strong) CADisplayLink *timer;
@property(nonatomic) AoeCVDisplayLinkCallback callback;
@property(nonatomic) void *context;
@end

@implementation AoeCVDisplayLink
- (void)tick:(CADisplayLink *)timer {
    AoeCVDisplayLinkCallback cb = NULL;
    void *ctx = NULL;
    @synchronized(self) {
        cb = self.callback;
        ctx = self.context;
    }
    if (!cb) return;
    static mach_timebase_info_data_t tb;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mach_timebase_info(&tb); });
    CVTimeStamp now = {0}, output = {0};
    now.hostTime = mach_absolute_time();
    now.flags = kCVTimeStampHostTimeValid;
    output = now;
    output.hostTime += (uint64_t)((timer.targetTimestamp - timer.timestamp) * 1e9 * tb.denom / tb.numer);
    CVOptionFlags flags = 0;
    cb((__bridge void *)self, &now, &output, 0, &flags, ctx);
}
@end

CVReturn AoeCVDisplayLinkCreate(AoeCVDisplayLinkRef *out) __asm__("_CVDisplayLinkCreateWithActiveCGDisplays");
CVReturn AoeCVDisplayLinkCreate(AoeCVDisplayLinkRef *out) {
    if (!out) return kCVReturnInvalidArgument;
    *out = (__bridge_retained void *)[AoeCVDisplayLink new];
    return kCVReturnSuccess;
}

CVReturn AoeCVDisplayLinkSetDisplay(AoeCVDisplayLinkRef link, uint32_t display) __asm__("_CVDisplayLinkSetCurrentCGDisplay");
CVReturn AoeCVDisplayLinkSetDisplay(AoeCVDisplayLinkRef link, uint32_t display) {
    (void)display;
    return link ? kCVReturnSuccess : kCVReturnInvalidArgument;
}

CVReturn AoeCVDisplayLinkSetCallback(AoeCVDisplayLinkRef link, AoeCVDisplayLinkCallback cb, void *ctx)
    __asm__("_CVDisplayLinkSetOutputCallback");
CVReturn AoeCVDisplayLinkSetCallback(AoeCVDisplayLinkRef link, AoeCVDisplayLinkCallback cb, void *ctx) {
    if (!link) return kCVReturnInvalidArgument;
    AoeCVDisplayLink *owner = (__bridge AoeCVDisplayLink *)link;
    @synchronized(owner) {
        owner.callback = cb;
        owner.context = ctx;
    }
    return kCVReturnSuccess;
}

CVReturn AoeCVDisplayLinkStart(AoeCVDisplayLinkRef link) __asm__("_CVDisplayLinkStart");
CVReturn AoeCVDisplayLinkStart(AoeCVDisplayLinkRef link) {
    if (!link) return kCVReturnInvalidArgument;
    AoeCVDisplayLink *owner = (__bridge AoeCVDisplayLink *)link;
    dispatch_block_t start = ^{
        if (owner.timer) return;
        CADisplayLink *dl = [CADisplayLink displayLinkWithTarget:owner selector:@selector(tick:)];
        if (@available(iOS 15.0, *)) {
            float maxFPS = (float)(UIScreen.mainScreen.maximumFramesPerSecond ?: 120);
            dl.preferredFrameRateRange = CAFrameRateRangeMake(60.0f, maxFPS, maxFPS);
        }
        [dl addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        owner.timer = dl;
    };
    if (NSThread.isMainThread) start();
    else dispatch_async(dispatch_get_main_queue(), start);
    return kCVReturnSuccess;
}

CVReturn AoeCVDisplayLinkStop(AoeCVDisplayLinkRef link) __asm__("_CVDisplayLinkStop");
CVReturn AoeCVDisplayLinkStop(AoeCVDisplayLinkRef link) {
    if (!link) return kCVReturnInvalidArgument;
    AoeCVDisplayLink *owner = (__bridge AoeCVDisplayLink *)link;
    @synchronized(owner) {
        owner.callback = NULL;
        owner.context = NULL;
    }
    dispatch_block_t stop = ^{
        [owner.timer invalidate];
        owner.timer = nil;
    };
    if (NSThread.isMainThread) stop();
    else dispatch_async(dispatch_get_main_queue(), stop);
    return kCVReturnSuccess;
}

void AoeCVDisplayLinkRelease(AoeCVDisplayLinkRef link) __asm__("_CVDisplayLinkRelease");
void AoeCVDisplayLinkRelease(AoeCVDisplayLinkRef link) {
    if (!link) return;
    AoeCVDisplayLinkStop(link);
    AoeCVDisplayLink *released = (__bridge_transfer AoeCVDisplayLink *)link;
    (void)released;
}
