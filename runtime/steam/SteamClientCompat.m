// macOS framework answers needed by Valve's steamclient.dylib on iPadOS:
// - DiskArbitration: returns NULL (Valve checks for NULL and omits boot-disk UUID)
// - CoreGraphics: display dimensions & input-idle time
// - ApplicationServices: Carbon Process Manager (front/current PID)
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdatomic.h>
#include <unistd.h>

static _Atomic BOOL AoeClientAppActive = YES;
static _Atomic double AoeClientInactiveSince = 0.0;

__attribute__((constructor))
static void AoeWatchPresence(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n;
        atomic_store(&AoeClientAppActive, YES);
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
        (void)n;
        atomic_store(&AoeClientInactiveSince, NSProcessInfo.processInfo.systemUptime);
        atomic_store(&AoeClientAppActive, NO);
    }];
}

// --- DiskArbitration ---
void *DASessionCreate(CFAllocatorRef allocator) { (void)allocator; return NULL; }
void *DADiskCreateFromBSDName(CFAllocatorRef a, void *s, const char *n) { (void)a; (void)s; (void)n; return NULL; }
CFDictionaryRef DADiskCopyDescription(void *disk) { (void)disk; return NULL; }

// --- CoreGraphics (Client) ---
CFTimeInterval CGEventSourceSecondsSinceLastEventType(int32_t state, uint32_t type) {
    (void)state; (void)type;
    return atomic_load(&AoeClientAppActive)
        ? 0.0
        : (NSProcessInfo.processInfo.systemUptime - atomic_load(&AoeClientInactiveSince));
}
uint32_t CGMainDisplayID(void) { return 1; }
CGError CGGetActiveDisplayList(uint32_t max, uint32_t *displays, uint32_t *count) {
    if (displays && max > 0) displays[0] = 1;
    if (count) *count = displays ? (max > 0 ? 1 : 0) : 1;
    return kCGErrorSuccess;
}
static CGSize AoeNativeLandscapePixels(void) {
    CGSize sz = UIScreen.mainScreen.nativeBounds.size;
    return CGSizeMake(MAX(sz.width, sz.height), MIN(sz.width, sz.height));
}
size_t CGDisplayPixelsWide(uint32_t display) { return display == 1 ? (size_t)AoeNativeLandscapePixels().width : 0; }
size_t CGDisplayPixelsHigh(uint32_t display) { return display == 1 ? (size_t)AoeNativeLandscapePixels().height : 0; }

// --- ApplicationServices (Carbon Process Manager) ---
typedef struct { UInt32 highLongOfPSN, lowLongOfPSN; } AoePSN;
OSErr GetCurrentProcess(AoePSN *psn) { psn->highLongOfPSN = 0; psn->lowLongOfPSN = 2; return 0; }
OSErr GetFrontProcess(AoePSN *psn) {
    if (!atomic_load(&AoeClientAppActive)) return -600;
    return GetCurrentProcess(psn);
}
OSStatus GetProcessPID(const AoePSN *psn, pid_t *pid) {
    if (!psn || psn->highLongOfPSN != 0 || psn->lowLongOfPSN != 2) return -600;
    if (pid) *pid = getpid();
    return 0;
}
