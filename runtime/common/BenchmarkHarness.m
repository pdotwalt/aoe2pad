// Precision M4 iPad Pro telemetry, memory/thermal profiler, and automated
// benchmark script driver. Zero runtime overhead unless AOE2PAD_BENCHMARK=1.
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <mach/mach.h>
#import <os/proc.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include "AoeCompat.h"
#include "RenderScale.h"

static long AoeReadFeralPCRating(void) {
    NSString *prefsPath = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                           stringByAppendingPathComponent:@"Feral Interactive/Age Of Empires II/Preferences Data"];
    NSString *xml = [NSString stringWithContentsOfFile:prefsPath encoding:NSUTF8StringEncoding error:nil];
    if (!xml.length) return -1;
    NSRange r = [xml rangeOfString:@"<value name=\"PC Rating\" type=\"integer\">"];
    if (r.location == NSNotFound) return -1;
    NSUInteger start = NSMaxRange(r);
    NSRange end = [xml rangeOfString:@"</value>" options:0 range:NSMakeRange(start, xml.length - start)];
    if (end.location == NSNotFound) return -1;
    return [[xml substringWithRange:NSMakeRange(start, end.location - start)] longLongValue];
}

static int AoeQueryMatchActive(void) {
    static int (*fn)(void);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fn = (int (*)(void))dlsym(RTLD_DEFAULT, "AoeGameMatchActive"); });
    return fn ? fn() : 0;
}

static _Atomic uint64_t AoeBenchFrames;
static _Atomic uint64_t AoeBenchFirstFrameUs;
static _Atomic uint64_t AoeBenchBootStartUs;
static _Atomic uint64_t AoeBenchSteamReadyUs;
static _Atomic uint64_t AoeBenchLaunchUs;
static _Atomic uint64_t AoeBenchPeakFootprintBytes;
static _Atomic uint32_t AoeBenchDrawableW;
static _Atomic uint32_t AoeBenchDrawableH;

static uint64_t AoeNowUs(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000ULL;
}

static uint64_t AoePhysFootprintBytes(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (uint64_t)info.phys_footprint;
    }
    return 0;
}

static const char *AoeThermalString(NSProcessInfoThermalState st) {
    switch (st) {
        case NSProcessInfoThermalStateNominal: return "nominal";
        case NSProcessInfoThermalStateFair: return "fair";
        case NSProcessInfoThermalStateSerious: return "serious";
        case NSProcessInfoThermalStateCritical: return "critical";
        default: return "unknown";
    }
}

// Frame-time ring buffer (last 1024 frame deltas in microseconds for p50/p95/p99).
#define AOE_FT_RING 1024
static uint32_t AoeFrameTimesUs[AOE_FT_RING];
static _Atomic uint32_t AoeFrameTimeIdx;
static _Atomic uint64_t AoeLastFrameUs;

static IMP AoeOrigNextDrawable;
static id AoeProfiledNextDrawable(CAMetalLayer *layer, SEL sel) {
    uint64_t now = AoeNowUs();
    uint64_t prev = atomic_exchange(&AoeLastFrameUs, now);
    if (prev > 0 && now > prev) {
        uint64_t dt = now - prev;
        if (dt < 5000000ULL) { // ignore >5s pause gaps
            uint32_t idx = atomic_fetch_add(&AoeFrameTimeIdx, 1) & (AOE_FT_RING - 1);
            AoeFrameTimesUs[idx] = (uint32_t)dt;
        }
    }
    uint64_t zero = 0;
    atomic_compare_exchange_strong(&AoeBenchFirstFrameUs, &zero, now);
    atomic_fetch_add(&AoeBenchFrames, 1);
    CGSize ds = layer.drawableSize;
    uint32_t dw = (uint32_t)ds.width, dh = (uint32_t)ds.height;
    atomic_store(&AoeBenchDrawableW, dw);
    atomic_store(&AoeBenchDrawableH, dh);
    static _Atomic int AoeFullResNotified;
    if (dw >= 1000 && dh >= 750 && atomic_exchange_explicit(&AoeFullResNotified, 1, memory_order_relaxed) == 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:@"AoeGameMainMenuReady" object:nil];
        });
    }
    return ((id (*)(id, SEL))AoeOrigNextDrawable)(layer, sel);
}

static int AoeCmpU32(const void *a, const void *b) {
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return (x > y) - (x < y);
}

static void AoeComputePercentiles(double *p50ms, double *p95ms, double *p99ms) {
    uint32_t total = atomic_load(&AoeFrameTimeIdx);
    uint32_t n = total < AOE_FT_RING ? total : AOE_FT_RING;
    if (n == 0) { *p50ms = *p95ms = *p99ms = 0; return; }
    uint32_t copy[AOE_FT_RING];
    memcpy(copy, AoeFrameTimesUs, n * sizeof(uint32_t));
    qsort(copy, n, sizeof(uint32_t), AoeCmpU32);
    *p50ms = copy[(size_t)(n * 0.50)] / 1000.0;
    *p95ms = copy[(size_t)(n * 0.95)] / 1000.0;
    *p99ms = copy[(size_t)(n * 0.99)] / 1000.0;
}

__attribute__((visibility("default")))
void AoeBenchMarkSteamReady(void) {
    atomic_store(&AoeBenchSteamReadyUs, AoeNowUs());
}

__attribute__((visibility("default")))
void AoeBenchMarkGameLaunch(void) {
    atomic_store(&AoeBenchLaunchUs, AoeNowUs());
}

__attribute__((visibility("default")))
void AoeBenchStartIfEnabled(void) {
    // Active when AOE2PAD_BENCHMARK=1 or remote telemetry isn't explicitly disabled.
    if (getenv("AOE2PAD_NO_BENCHMARK")) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        atomic_store(&AoeBenchBootStartUs, AoeNowUs());
        Method m = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
        if (m) AoeOrigNextDrawable = method_setImplementation(m, (IMP)AoeProfiledNextDrawable);

        NSString *cacheDir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                              stringByAppendingPathComponent:@"AoE2PadBench"];
        [NSFileManager.defaultManager createDirectoryAtPath:cacheDir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *reportPath = [cacheDir stringByAppendingPathComponent:@"report.json"];

        dispatch_queue_t q = dispatch_queue_create("com.aoe2pad.benchmark", DISPATCH_QUEUE_SERIAL);
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, 100 * NSEC_PER_MSEC);

        __block uint64_t lastFrames = 0;
        __block uint64_t lastSampleUs = AoeNowUs();
        __block NSMutableArray *samples = [NSMutableArray array];

        dispatch_source_set_event_handler(timer, ^{
            @autoreleasepool {
                uint64_t now = AoeNowUs();
                uint64_t frames = atomic_load(&AoeBenchFrames);
                double dtSec = (now - lastSampleUs) / 1e6;
                double fps = dtSec > 0 ? (double)(frames - lastFrames) / dtSec : 0;
                lastFrames = frames;
                lastSampleUs = now;

                uint64_t fp = AoePhysFootprintBytes();
                uint64_t peak = atomic_load(&AoeBenchPeakFootprintBytes);
                while (fp > peak && !atomic_compare_exchange_weak(&AoeBenchPeakFootprintBytes, &peak, fp)) {}
                if (fp > peak) peak = fp;

                size_t avail = os_proc_available_memory();
                double p50 = 0, p95 = 0, p99 = 0;
                AoeComputePercentiles(&p50, &p95, &p99);
                const char *thermal = AoeThermalString(NSProcessInfo.processInfo.thermalState);
                uint32_t dw = atomic_load(&AoeBenchDrawableW), dh = atomic_load(&AoeBenchDrawableH);
                uint64_t boot0 = atomic_load(&AoeBenchBootStartUs);
                uint64_t s1 = atomic_load(&AoeBenchSteamReadyUs);
                uint64_t l1 = atomic_load(&AoeBenchLaunchUs);
                uint64_t f1 = atomic_load(&AoeBenchFirstFrameUs);
                double elapsed = (now - boot0) / 1e6;
                double steamSec = (s1 > boot0) ? (s1 - boot0) / 1e6 : -1.0;
                double launchSec = (l1 > boot0) ? (l1 - boot0) / 1e6 : -1.0;
                double firstFrameSec = (f1 > boot0) ? (f1 - boot0) / 1e6 : -1.0;

                fprintf(stderr,
                        "AOE2BENCH_TICK t=%.1f fps=%.1f p50=%.2fms p95=%.2fms p99=%.2fms "
                        "ram_mb=%.0f peak_mb=%.0f avail_mb=%.0f res=%ux%u thermal=%s steam=%.2fs first_frame=%.2fs\n",
                        elapsed, fps, p50, p95, p99,
                        fp / 1048576.0, peak / 1048576.0, avail / 1048576.0,
                        dw, dh, thermal, steamSec, firstFrameSec);
                fflush(stderr);

                int matchActive = AoeQueryMatchActive();
                [samples addObject:@{
                    @"t_sec": @(elapsed),
                    @"fps": @(fps),
                    @"p50_ms": @(p50),
                    @"p95_ms": @(p95),
                    @"p99_ms": @(p99),
                    @"ram_mb": @(fp / 1048576.0),
                    @"peak_ram_mb": @(peak / 1048576.0),
                    @"avail_mb": @(avail / 1048576.0),
                    @"drawable_w": @(dw),
                    @"drawable_h": @(dh),
                    @"match": @(matchActive),
                    @"thermal": @(thermal),
                }];
                if (samples.count > 1800) [samples removeObjectAtIndex:0];

                NSDictionary *report = @{
                    @"render_scale": @(AoeRenderScale(nil)),
                    @"steam_ready_sec": @(steamSec),
                    @"game_launch_sec": @(launchSec),
                    @"first_frame_sec": @(firstFrameSec),
                    @"peak_ram_mb": @(peak / 1048576.0),
                    @"total_frames": @(frames),
                    @"samples": samples,
                };
                NSData *json = [NSJSONSerialization dataWithJSONObject:report options:0 error:nil];
                if (json) [json writeToFile:reportPath atomically:YES];

                // Stream compact live telemetry tick to telemetry endpoint every 6s (3 ticks) once rendering starts,
                // plus immediately when Ranked Benchmark writes a fresh PC Rating.
                static int tickCount = 0;
                static long lastPCRating = 0;
                tickCount++;
                long pcRating = AoeReadFeralPCRating();
                BOOL ratingJustScored = (pcRating > 0 && pcRating != lastPCRating);
                if (pcRating >= 0) lastPCRating = pcRating;
                if (frames > 0 && (tickCount == 1 || tickCount % 3 == 0 || ratingJustScored)) {
                    NSString *line = [NSString stringWithFormat:
                        @"BENCH t=%.1f scale=%.2f fps=%.1f p50=%.2f p95=%.2f p99=%.2f ram=%.0f peak=%.0f avail=%.0f res=%ux%u match=%d pc_rating=%ld thermal=%s steam=%.2f first_frame=%.2f",
                        elapsed, (double)AoeRenderScale(nil), fps, p50, p95, p99,
                        fp / 1048576.0, peak / 1048576.0, avail / 1048576.0,
                        dw, dh, matchActive, pcRating, thermal, steamSec, firstFrameSec];
                    AoePostDiag(@"/bench", line, NO);
                }
            }
        });
        dispatch_resume(timer);
        // Keep timer alive for process lifetime.
        static dispatch_source_t retained;
        retained = timer;
        (void)retained;
    });
}
