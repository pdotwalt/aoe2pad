#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <stdatomic.h>
#include "AoeCompat.h"
#include "GameBridge.h"
#include "FaultNote.h"

NSString *const AoeGameStateDidChange = @"AoeGameStateDidChange";
NSString *const AoeTextFocusDidChange = @"AoeTextFocusDidChange";
NSString *const AoeTextFocusWaits = @"AoeTextFocusWaits";
extern BOOL AoeUIKitPointerParked(void);
static NSString *const AoePrefBridgeOff = @"Aoe2PadTouchBridgeOff";

static AoeGame Game;
static atomic_bool Active;
static os_unfair_lock Lock = OS_UNFAIR_LOCK_INIT;   // guards Input, UiInput, State and the three below
static AoeGameInput Input;
static AoeActs UiInput;
static AoeGameState State;
static double StateTime, InterfaceTime;             // when the map and the interface were last updated
static int InterfaceOnly;                           // updates of the interface since the map's last one
// Only on the game's thread:
static AoeCam Camera;
static AoeHand Hand;
static AoeUi Ui;
static AoePanelScale Panels;
// Shared with the thread of the older screens, which has a lock for it:
static AoePageLists Pages = { .lock = PTHREAD_MUTEX_INITIALIZER };
static AoeRowDraw Rows;                             // only on that thread
static atomic_bool Fingers;                         // the last input was a touch, not a mouse or a key
static bool PagesOn;                                // its lists, sliders and fields report to us
static double MenuFrameAt;
static void (*MenuUpdate)(void *interface, float seconds);

// --- Crash guard ---
// The first seconds of touch in the menus and of a match are the trial. A run that dies during it
// counts; after two in a row the bridge stays off until the user turns it on again.

static const double AoeTrialSeconds = 20;
typedef enum { AoeTrialMenus = 1, AoeTrialMatch = 2 } AoeTrialStage;
static int TrialStages;                             // game thread; stages that have begun
static double TrialUntil;                           // game thread; 0 = none is running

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
static void AoeTrialForgive(void) { AoeTrialRecord(0); }    // leaving the app is not a crash

static void AoeReport(const char *what) {
    AOE_LOG("touch bridge: %s", what);
    if (AoeDiagBaseURL().length) AoePostDiag(@"/touch", [NSString stringWithFormat:@"bridge: %s", what], NO);
}

static void AoeTrialTick(int begins, double now) {
    if (begins & ~TrialStages) {
        TrialStages |= begins;
        if (!TrialUntil) AoeTrialRecord(AoeTrialFailures() + 1);
        TrialUntil = now + AoeTrialSeconds;
        if (begins == AoeTrialMatch) AoeReport("match begins");
        else {
            void *game = AoeBaseGame(&Game), *draw = game ? Game.drawSystem(game) : NULL;
            char s[120];
            snprintf(s, sizeof(s), "first touch in the menus, %dx%d, panels %d, menus %d", draw ? AOE_AT(int32_t, draw, 0x5cc) : 0,
                     draw ? AOE_AT(int32_t, draw, 0x5d0) : 0, game ? Game.takesInput(game, 0) : -1, game ? Game.takesInput(game, 1) : -1);
            AoeReport(s);
        }
    } else if (TrialUntil && now > TrialUntil) {
        TrialUntil = 0;
        AoeTrialRecord(0);
        AoeReport(TrialStages & AoeTrialMatch ? "match runs" : "menus run");
    }
}

// --- Hooks, on the game's thread ---

static void AoePublish(void *view, double now) {
    AoeGameState s;
    AoeReadState(&Game, view, &Camera, &s);
    static double scoreTop;
    static unsigned frames;
    if (frames++ % 20 == 0) scoreTop = s.inMatch ? AoeScoreTop(&Game, s.unit, s.h) : 0;
    s.scoreTop = scoreTop;
    os_unfair_lock_lock(&Lock);
    bool changed = s.inMatch != State.inMatch || s.menu != State.menu || s.selection != State.selection ||
                   s.mode != State.mode || s.rotatable != State.rotatable ||
                   fabs(s.scoreTop - State.scoreTop) > 1;
    memcpy(&State, &s, offsetof(AoeGameState, area) + (size_t)s.areas * sizeof(AoeIntRect));
    StateTime = now;
    InterfaceOnly = 0;
    os_unfair_lock_unlock(&Lock);
    if (changed) dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:AoeGameStateDidChange object:nil];
    });
}

// From the menus on, so that a match starts with it.
static void AoeSizePanels(void) {
    void *game = AoeBaseGame(&Game), *draw = game ? Game.drawSystem(game) : NULL;
    if (draw) AoeFitPanels(&Game, &Panels, AOE_AT(int32_t, draw, 0x5cc), AOE_AT(int32_t, draw, 0x5d0));
}

// Once per start: whether a list really went where the finger moved it.
static void AoeCheckList(void) {
    static int frames;
    if (frames > 12 || Ui.state != AoeUiScrolls || !AoeListAlive(&Ui) || ++frames <= 12) return;
    bool across = Ui.across;
    char s[160];
    snprintf(s, sizeof(s), "list at %.1f, wanted %.1f, shows %.1f of %.1f, %.4f per px", AOE_AT(float, Ui.list, across ? 0x1d4 : 0x1e0),
             Ui.offset, AOE_AT(float, Ui.list, across ? 0x1d8 : 0x1e4), AOE_AT(float, Ui.list, across ? 0x1d0 : 0x1dc), Ui.unit);
    AoeReport(s);
}

// What the first slides did. Remote test builds show it, elsewhere it only goes to the log.
static void AoeNoteSlide(void) {
    static AoeUiState was;
    static int left = 40;
    static const char *const did[] = { "ended", "touch", "press", "list", "older list", "steps" };
    if (Ui.state != was && Ui.state >= AoeUiPressed && !Ui.lift && left > 0) {
        left--;
        char s[200];
        int n = snprintf(s, sizeof(s), "slide at %.3f,%.3f: %s%s", Ui.start.x / Ui.w, Ui.start.y / Ui.h, Ui.slider ? "slider, " : "", did[Ui.state]);
        if (Ui.state == AoeUiRows) snprintf(s + n, sizeof(s) - (size_t)n, " %d of %d at %.2f,%.2f %.2fx%.2f z %u", Ui.rows.shown, Ui.rows.rows,
                                            Ui.rows.x, Ui.rows.y, Ui.rows.w, Ui.rows.h, Ui.rows.z);
        AoeReport(s);
    }
    was = Ui.state;
}

// Text fields: those of the menus tell us (AoeTextFocusChanged), one of an older screen is looked up.
static atomic_bool MenuField;
static void AoeTellField(double now) {
    static bool menu, old;
    static AoePageField told;
    AoePageField f = { 0 };
    bool m = atomic_load(&MenuField), o = PagesOn && AoePageFieldNow(&Pages, now, &f);
    if (m == menu && o == old && (!o || f.field == told.field)) return;
    menu = m; old = o; told = f;
    id what = o ? [NSValue valueWithCGRect:CGRectMake(f.x, f.y, f.w, f.h)] : m ? @YES : nil;
    NSDictionary *more = o && f.waits ? @{ AoeTextFocusWaits: @YES } : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:AoeTextFocusDidChange object:what userInfo:more];
    });
}

static void AoeRunMenus(double now) {
    static AoeActs acts;
    os_unfair_lock_lock(&Lock);
    acts = UiInput;
    UiInput.n = 0;
    os_unfair_lock_unlock(&Lock);
    AoeTrialTick(acts.n ? AoeTrialMenus : 0, now);
    AoeCheckList();                 // before this frame moves it on
    AoeUiFrame(&Game, &Ui, &acts, now);
    AoeNoteSlide();
    AoeTellField(now);
}

void AoeBridgeMenuFrame(void *interface, float seconds) {
    double now = CACurrentMediaTime();
    MenuFrameAt = now;
    os_unfair_lock_lock(&Lock);
    InterfaceTime = now;
    if (InterfaceOnly < 1000) InterfaceOnly++;
    os_unfair_lock_unlock(&Lock);
    AoeSizePanels();
    AoeRunMenus(now);
    if (MenuUpdate) MenuUpdate(interface, seconds);
}

uint64_t AoeBridgeFrame(void *view) {
    static AoeGameInput in;
    double now = CACurrentMediaTime();
    os_unfair_lock_lock(&Lock);
    in = Input;
    Input.acts.n = 0;
    os_unfair_lock_unlock(&Lock);
    in.pointing = !AoeUIKitPointerParked();
    if (AoeBaseGame(&Game) && AoeProgramMode(AoeBaseGame(&Game)) == 1) AoeTrialTick(AoeTrialMatch, now);
    if (now - MenuFrameAt > 0.25) {     // the interface is not updated on its own
        AoeSizePanels();
        AoeRunMenus(now);
    }
    uint64_t r = AoeGameFrame(&Game, view, &Camera, &Hand, &in, now);
    AoePublish(view, now);
    return r;
}

// The older screens, on their own thread
static int AoeBridgePageAspect(void *page) { return AoePageAspectOf(&Game, page); }
static float AoeBridgePageScale(void *page) {       // once per frame and page
    if (atomic_load(&Fingers)) AoeDropMark(&Game, page);
    return (float)AoePageZoomOf(&Game, page);
}
static void AoeBridgeDrawList(void *list, uint32_t z) { AoeDrawList(&Game, &Pages, &Rows, list, z, CACurrentMediaTime()); }
static void (*SliderDraw)(void *slider, uint32_t z);
static void AoeBridgeDrawSlider(void *slider, uint32_t z) {
    SliderDraw(slider, z);
    AoeNoteSlider(&Pages, slider, CACurrentMediaTime());
}
static void (*FieldUpdate)(void *field, uint64_t ms);
static void AoeBridgeFieldUpdate(void *field, uint64_t ms) {
    FieldUpdate(field, ms);
    AoeNoteField(&Game, &Pages, field, CACurrentMediaTime());
}
static void (*TreeUpdate)(void *page, uint64_t ms);
static void AoeBridgeTreeUpdate(void *page, uint64_t ms) {
    AoeMoveTree(&Game, &Pages, page, CACurrentMediaTime());
    TreeUpdate(page, ms);
}
// Every widget sends its tooltip anew each frame while something points at it.
static bool AoeTooltipsNow(void) { return !(atomic_load(&Fingers) && __atomic_load_n(&Ui.quiet, __ATOMIC_ACQUIRE)); }
#define AOE_TOOLTIP(name, at) void name(void *widget) { if (AoeTooltipsNow()) ((void (*)(void *))(void *)(Game.base + (at)))(widget); }
static AOE_TOOLTIP(AoeBridgeTooltip, AoeFnTooltip)
static AOE_TOOLTIP(AoeBridgeTooltipCommand, AoeFnTooltipCommand)
static AOE_TOOLTIP(AoeBridgeTooltipTree, AoeFnTooltipTree)
static AOE_TOOLTIP(AoeBridgeTooltipCampaign, AoeFnTooltipCampaign)
static const unsigned AoeAtTooltip[] = {        // classes of widgets with the plain one
    0x49cfb50, 0x49cfd60, 0x49cff38, 0x49d0168, 0x49d0338, 0x49d0530, 0x49d06d0, 0x49d09a0, 0x49d0ae8, 0x49d0ce8, 0x49d10a0, 0x49d1e08,
    0x49d20d0, 0x49d2268, 0x49d23b0, 0x49d24f8, 0x49d2640, 0x49d2790, 0x49d28e0, 0x49d2a30, 0x49d2b88, 0x49d2cd8, 0x49d38c0, 0x49d3a58,
    0x49d3c20, 0x4a12a90, 0x4a19688, 0x4a19b88, 0x4a19d20, 0x4a19f68, 0x4a2ae18, 0x4a2b238, 0x4a2b520, 0x4acbbc0,
};
#define AOE_CELL(name, at, kind) \
    void name(void *cell, void *list, const void *look, const float *where, uint32_t z, const float *clip, int selected) { \
        AoeDrawCell(&Rows, (AoeCellDraw)(void *)(Game.base + (at)), kind, cell, list, look, where, z, clip, selected); \
    }
static AOE_CELL(AoeBridgeDrawCell, AoeFnCellDraw, AoeCellPlain)
static AOE_CELL(AoeBridgeDrawCellWidget, AoeFnCellWidget, AoeCellWidget)
static AOE_CELL(AoeBridgeDrawCellIcons, AoeFnCellIcons, AoeCellIcons)

static void AoeTextFocusChanged(void *before, void *now) { (void)before; atomic_store(&MenuField, now != NULL); }

static int AoeKeyAsked(int key) { return AoeUiKey(&Game, &Ui, key); }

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

// Puts `ours` in place of `theirs` in a method table, in memory only.
static bool AoeReplaceEntry(uint8_t *base, size_t at, void *theirs, void *ours) {
    void **entry = (void **)(base + at);
    if (*entry != theirs) return false;
    vm_address_t first = trunc_page((vm_address_t)entry), end = round_page((vm_address_t)entry + sizeof(void *));
    if (vm_protect(mach_task_self(), first, end - first, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY) != KERN_SUCCESS) return false;
    *entry = ours;
    vm_protect(mach_task_self(), first, end - first, false, VM_PROT_READ);
    return true;
}

// The older screens. Any of them does without, when it cannot be attached.
static void AoeAttachPages(uint8_t *b) {
    int screens = 0, cells = 0, all = 0;
    for (int i = 0; i < AoeGamePageCount; i++) {
        if (!AoeGamePages[i].methods) continue;
        size_t at = AoeGamePages[i].methods;        // both entries or none
        all++;
        if (!AoeReplaceEntry(b, at + AoeAtPageScale, b + AoeFnPageScale, (void *)AoeBridgePageScale)) continue;
        if (AoeReplaceEntry(b, at + AoeAtPageAspect, b + AoeFnPageAspect, (void *)AoeBridgePageAspect)) screens++;
        else AoeReplaceEntry(b, at + AoeAtPageScale, (void *)AoeBridgePageScale, b + AoeFnPageScale);
    }
    for (int i = 0; i < AoeGameDialogCount; i++) {
        size_t at = AoeGameDialogs[i].methods;
        all++;
        if (!AoeReplaceEntry(b, at + AoeAtPageScale, b + AoeFnPageScale, (void *)AoeBridgePageScale)) continue;
        if (AoeGameDialogs[i].keeps || AoeReplaceEntry(b, at + AoeAtPageAspect, b + AoeFnPageAspect, (void *)AoeBridgePageAspect)) screens++;
        else AoeReplaceEntry(b, at + AoeAtPageScale, (void *)AoeBridgePageScale, b + AoeFnPageScale);
    }
    enum { Kinds = sizeof(AoeAtCellDraw) / sizeof(*AoeAtCellDraw) };
    for (int i = 0; i < Kinds; i++) cells += AoeReplaceEntry(b, AoeAtCellDraw[i], b + AoeFnCellDraw, (void *)AoeBridgeDrawCell);
    cells += AoeReplaceEntry(b, AoeAtCellWidget, b + AoeFnCellWidget, (void *)AoeBridgeDrawCellWidget);
    cells += AoeReplaceEntry(b, AoeAtCellIcons, b + AoeFnCellIcons, (void *)AoeBridgeDrawCellIcons);
    // A list may only stop between two rows if all of its cells know about it.
    bool lists = cells == Kinds + 2 && AoeReplaceEntry(b, AoeAtListDraw, b + AoeFnListDraw, (void *)AoeBridgeDrawList);
    SliderDraw = (void (*)(void *, uint32_t))(void *)(b + AoeFnSliderDraw);
    FieldUpdate = (void (*)(void *, uint64_t))(void *)(b + AoeFnFieldUpdate);
    TreeUpdate = (void (*)(void *, uint64_t))(void *)(b + AoeFnTreeUpdate);
    int more = AoeReplaceEntry(b, AoeAtSliderDraw, b + AoeFnSliderDraw, (void *)AoeBridgeDrawSlider) +
               AoeReplaceEntry(b, AoeAtFieldUpdate, b + AoeFnFieldUpdate, (void *)AoeBridgeFieldUpdate) +
               AoeReplaceEntry(b, AoeAtTreeUpdate, b + AoeFnTreeUpdate, (void *)AoeBridgeTreeUpdate);
    enum { Tips = sizeof(AoeAtTooltip) / sizeof(*AoeAtTooltip) };
    int tips = AoeReplaceEntry(b, AoeAtTooltipCommand, b + AoeFnTooltipCommand, (void *)AoeBridgeTooltipCommand) +
               AoeReplaceEntry(b, AoeAtTooltipTree, b + AoeFnTooltipTree, (void *)AoeBridgeTooltipTree) +
               AoeReplaceEntry(b, AoeAtTooltipCampaign, b + AoeFnTooltipCampaign, (void *)AoeBridgeTooltipCampaign);
    for (int i = 0; i < Tips; i++) tips += AoeReplaceEntry(b, AoeAtTooltip[i], b + AoeFnTooltip, (void *)AoeBridgeTooltip);
    PagesOn = true;
    Ui.pages = &Pages;
    AOE_LOG("touch bridge: %d of %d older screens, lists %s, %d of 3 others, %d of %d tooltips", screens, all, lists ? "on" : "off", more, tips, Tips + 3);
}

void AoeBridgeAttach(const AoeGame *game) {
    Game = *game;
    memset(&Camera, 0, sizeof(Camera));
    memset(&Ui, 0, sizeof(Ui));
    memset(&Panels, 0, sizeof(Panels));
    Hand = AoeHandFree;
    AOE_AT(void *, Game.base, AoeAtKeyQuery) = (void *)AoeKeyAsked;
    atomic_store(&Active, true);
}

void AoeInstallGameBridge(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *why = NULL;
        AoeArmFaultNote();
        const struct mach_header_64 *h = (const struct mach_header_64 *)_dyld_get_image_header(0);
        int failures = AoeTrialFailures();
        if (!AoeBridgeEnabled()) why = "switched off";
        else if (failures >= 2) why = "off after two failed starts";
        else if (!AoeIsKnownBuild(h)) why = "unknown game build";
        else {
            uint8_t *b = (uint8_t *)h;
            AoeGame game;
            AoeBindGame(&game, b);
            AoeBridgeAttach(&game);
            void *menus = b + AoeFnMenuUpdate;
            MenuUpdate = (void (*)(void *, float))menus;
            bool map = AoeReplaceEntry(b, AoeAtViewUpdate, (void *)game.update, (void *)AoeBridgeFrame);
            if (map && AoeReplaceEntry(b, AoeAtMenuUpdate, menus, (void *)AoeBridgeMenuFrame)) {
                AoeAttachPages(b);
                void **focus = (void **)(b + AoeAtTextFocus);
                if (!*focus) *focus = (void *)AoeTextFocusChanged;
                [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                                                            usingBlock:^(NSNotification *n) { (void)n; AoeTrialForgive(); }];
                atexit(AoeTrialForgive);
            } else {
                if (map) AoeReplaceEntry(b, AoeAtViewUpdate, (void *)AoeBridgeFrame, (void *)game.update);
                AOE_AT(void *, b, AoeAtKeyQuery) = NULL;
                atomic_store(&Active, false);
                why = "could not attach";
            }
        }
        AoeBridgeSetTouch(YES);         // until a mouse shows up
        AoeReport(why ?: "on");
    });
}

// --- For the UI, on the main thread ---

BOOL AoeBridgeActive(void) { return atomic_load(&Active); }
BOOL AoeBridgeDirect(void) {
    if (!AoeBridgeActive()) return NO;
    if (!AOE_AT(void *, Game.base, AoeAtEditor)) return YES;
    void *game = AoeBaseGame(&Game);                // the editor is there; it can play its map, too
    return game && AoeProgramMode(game) == 1;
}
BOOL AoeBridgeGroupRow(void) {
    const char *height = getenv("AOE2PAD_PAGE_HEIGHT");
    return AoeBridgeActive() && height && atoi(height) >= AoeGroupRowPage;
}
BOOL AoeBridgeEnabled(void) { return ![NSUserDefaults.standardUserDefaults boolForKey:AoePrefBridgeOff]; }
void AoeBridgeSetEnabled(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:!enabled forKey:AoePrefBridgeOff];
    if (enabled) AoeTrialRecord(0);
}

AoeGameState AoeBridgeState(void) {
    os_unfair_lock_lock(&Lock);
    AoeGameState s = State;
    // The interface goes on without the map: another screen is in front of the match. When both stand
    // still, however long, the game only hitches, and what was on screen still is.
    bool covered = InterfaceOnly >= 10 && InterfaceTime - StateTime > 0.6;
    os_unfair_lock_unlock(&Lock);
    if (!AoeBridgeActive() || !AoeScreen(&Game)) s.inMatch = false;
    else if (covered) s.menu = true;
    return s;
}

#define AOE_INPUT(change) do { os_unfair_lock_lock(&Lock); change; os_unfair_lock_unlock(&Lock); } while (0)
void AoeBridgeSetTouch(BOOL touch) {
    AOE_INPUT(Input.touch = touch);
    atomic_store(&Fingers, touch);
    if (!touch) __atomic_store_n(&Pages.edge, false, __ATOMIC_RELEASE);
}
void AoeBridgeKeyUsed(void) { atomic_store(&Fingers, false); }
void AoeBridgeCamera(AoeCamInput input) { AOE_INPUT(Input.cam = input); }
void AoeBridgeAct(AoeActKind kind, AoeVec at, int count, int modifiers) {
    AoeAct a = { kind, count, modifiers, at, CACurrentMediaTime() };
    atomic_store(&Fingers, true);
    AOE_INPUT(AoeActAdd(AoeActIsForMap(kind) ? &Input.acts : &UiInput, a));
}
