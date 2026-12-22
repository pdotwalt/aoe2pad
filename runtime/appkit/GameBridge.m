#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <stdatomic.h>
#include "AoeCompat.h"
#include "GameBridge.h"

NSString *const AoeGameStateDidChange = @"AoeGameStateDidChange";
NSString *const AoeTextFocusDidChange = @"AoeTextFocusDidChange";
static NSString *const AoePrefBridgeOff = @"Aoe2PadTouchBridgeOff";

static AoeGame Game;
static atomic_bool Active;
static os_unfair_lock Lock = OS_UNFAIR_LOCK_INIT;   // guards Input, State, StateTime
static AoeGameInput Input;
static AoeGameState State;
static double StateTime;
static AoeCam Camera;                               // game thread only

// --- Crash guard ---
// The first seconds of a match are the trial. A run that dies during the trial counts; after two
// in a row the bridge stays off until the user turns it on again.

static const double AoeTrialSeconds = 20;
static double TrialStart;                           // game thread; 0 = not started, < 0 = passed

static const char *AoeTrialPath(void) {
    static char path[1024];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        strlcpy(path, [dir stringByAppendingPathComponent:@"touch-bridge-trial"].fileSystemRepresentation, sizeof(path));
    });
    return path;
}
static int AoeTrialFailures(void) {
    int n = 0;
    FILE *f = fopen(AoeTrialPath(), "r");
    if (f) { if (fscanf(f, "%d", &n) != 1) n = 1; fclose(f); }
    return n;
}
static void AoeTrialRecord(int n) {
    if (n <= 0) { unlink(AoeTrialPath()); return; }
    FILE *f = fopen(AoeTrialPath(), "w");
    if (f) { fprintf(f, "%d\n", n); fclose(f); }
}

static void AoeTrialTick(double now) {
    if (TrialStart < 0) return;
    if (TrialStart == 0) {
        TrialStart = now;
        AoeTrialRecord(AoeTrialFailures() + 1);
    } else if (now - TrialStart > AoeTrialSeconds) {
        TrialStart = -1;
        AoeTrialRecord(0);
        AOE_LOG("touch bridge: trial passed");
    }
}

// --- Hooks, on the game's thread ---

static void AoePublish(void *view, double now) {
    AoeGameState s;
    AoeReadState(&Game, view, &Camera, &s);
    os_unfair_lock_lock(&Lock);
    bool changed = s.inMatch != State.inMatch || s.menu != State.menu || s.selection != State.selection ||
                   s.mode != State.mode || s.rotatable != State.rotatable;
    memcpy(&State, &s, offsetof(AoeGameState, area) + (size_t)s.areas * sizeof(AoeIntRect));
    StateTime = now;
    os_unfair_lock_unlock(&Lock);
    if (changed) dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:AoeGameStateDidChange object:nil];
    });
}

uint64_t AoeBridgeFrame(void *view) {
    double now = CACurrentMediaTime();
    os_unfair_lock_lock(&Lock);
    AoeGameInput in = Input;
    Input.ask = 0;
    os_unfair_lock_unlock(&Lock);
    if (AoeBaseGame(&Game) && AoeProgramMode(AoeBaseGame(&Game)) == 1) AoeTrialTick(now);
    uint64_t r = AoeGameFrame(&Game, view, &Camera, &in, now);
    AoePublish(view, now);
    return r;
}

int AoeBridgeLeftUp(void *view, void *event) {
    double now = CACurrentMediaTime();
    os_unfair_lock_lock(&Lock);
    int tap = AoeTapFor(&Input, view, event, now);
    bool missed = tap < 0 && Input.touch && Input.taps && now - Input.tap[(Input.taps - 1) % AoeMaxTaps].time < 0.5;
    if (tap >= 0) Input.tap[tap].time = 0;
    os_unfair_lock_unlock(&Lock);
    if (missed) AOE_LOG("touch bridge: button-up at %d,%d matches no tap", AOE_AT(int16_t, event, 8), AOE_AT(int16_t, event, 0xa));
    return AoeGameLeftUp(&Game, view, event, tap >= 0);
}

static void AoeTextFocusChanged(void *before, void *now) {
    (void)before;
    id on = now ? @YES : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:AoeTextFocusDidChange object:on];
    });
}

// --- Installing ---

static bool AoeIsKnownBuild(const struct mach_header_64 *h) {
    static const uint8_t want[16] = AOE_GAME_UUID;
    if (!h || h->magic != MH_MAGIC_64 || h->cputype != CPU_TYPE_ARM64) return false;
    const uint8_t *p = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *c = (const struct load_command *)p;
        if (c->cmd == LC_UUID) return memcmp(((const struct uuid_command *)c)->uuid, want, 16) == 0;
        p += c->cmdsize;
    }
    return false;
}

static bool AoeReplaceSlots(uint8_t *base) {
    void **update = (void **)(base + AoeAtViewTable + AoeSlotUpdate);
    void **leftUp = (void **)(base + AoeAtViewTable + AoeSlotLeftUp);
    if (*update != base + AoeFnUpdate || *leftUp != base + AoeFnLeftUp) return false;
    vm_address_t first = trunc_page((vm_address_t)update), end = round_page((vm_address_t)leftUp + sizeof(void *));
    if (vm_protect(mach_task_self(), first, end - first, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) return false;
    *update = (void *)AoeBridgeFrame;
    *leftUp = (void *)AoeBridgeLeftUp;
    vm_protect(mach_task_self(), first, end - first, false, VM_PROT_READ);
    return true;
}

void AoeBridgeAttach(const AoeGame *game) {
    Game = *game;
    memset(&Camera, 0, sizeof(Camera));
    atomic_store(&Active, true);
}

void AoeInstallGameBridge(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *why = NULL;
        const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(0);
        int failures = AoeTrialFailures();
        if (!AoeBridgeEnabled()) why = "switched off";
        else if (failures >= 2) why = "off after two failed starts";
        else if (!AoeIsKnownBuild(h)) why = "unknown game build";
        else {
            uint8_t *b = (uint8_t *)h;
            AoeBridgeAttach(&(AoeGame){
                .base = b,
                .update = (void *)(b + AoeFnUpdate), .leftUp = (void *)(b + AoeFnLeftUp),
                .setViewLoc = (void *)(b + AoeFnSetViewLoc), .setZoom = (void *)(b + AoeFnSetZoom),
                .actualZoom = (void *)(b + AoeFnActualZoom), .zoomOut = (void *)(b + AoeFnZoomOut),
                .zoomIn = (void *)(b + AoeFnZoomIn), .setMode = (void *)(b + AoeFnSetMode),
                .unselectAll = (void *)(b + AoeFnUnselectAll), .selectionChanged = (void *)(b + AoeFnSelectionChanged),
                .pick = (void *)(b + AoeFnPick), .endDrag = (void *)(b + AoeFnEndDrag),
            });
            if (AoeReplaceSlots(b)) {
                void **focus = (void **)(b + AoeAtTextFocus);
                if (!*focus) *focus = (void *)AoeTextFocusChanged;
                // Leaving the app during the trial is not a crash.
                [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                                                            usingBlock:^(NSNotification *n) { (void)n; if (AoeTrialFailures()) AoeTrialRecord(0); }];
            } else {
                atomic_store(&Active, false);
                why = "could not attach";
            }
        }
        AoeBridgeSetTouch(YES);         // until a mouse or keyboard shows up
        AOE_LOG("touch bridge: %s", why ?: "on");
        if (AoeDiagBaseURL().length) AoePostDiag(@"/touch", [NSString stringWithFormat:@"bridge: %s", why ?: "on"], NO);
    });
}

// --- For the UI, on the main thread ---

BOOL AoeBridgeActive(void) { return atomic_load(&Active); }
BOOL AoeBridgeEnabled(void) { return ![NSUserDefaults.standardUserDefaults boolForKey:AoePrefBridgeOff]; }
void AoeBridgeSetEnabled(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:!enabled forKey:AoePrefBridgeOff];
    if (enabled) AoeTrialRecord(0);
}

AoeGameState AoeBridgeState(void) {
    os_unfair_lock_lock(&Lock);
    AoeGameState s = State;
    double age = CACurrentMediaTime() - StateTime;
    os_unfair_lock_unlock(&Lock);
    if (!AoeBridgeActive() || !AoeScreen(&Game)) s.inMatch = false;
    // The map is not being drawn: something else is on screen.
    else if (age > 0.6) s.menu = true;
    return s;
}

#define AOE_INPUT(change) do { os_unfair_lock_lock(&Lock); change; os_unfair_lock_unlock(&Lock); } while (0)
void AoeBridgeSetTouch(BOOL touch) { AOE_INPUT(Input.touch = touch); }
void AoeBridgeCamera(AoeCamInput input) { AOE_INPUT(Input.cam = input); }
void AoeBridgeTap(AoeVec at) { AOE_INPUT(Input.tap[Input.taps++ % AoeMaxTaps] = ((AoeTap){ at, CACurrentMediaTime() })); }
void AoeBridgeCancel(void) { AOE_INPUT(Input.ask |= AoeAskCancel); }
