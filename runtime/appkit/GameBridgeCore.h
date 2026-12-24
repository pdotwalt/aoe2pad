#pragma once
// The part of the game bridge that runs on the game's own thread: it moves the camera and hands
// taps, boxes, orders and commands to the functions of the game's map view. No mouse event is
// involved. GameBridgeMenus.h does the same for menus and the bottom panel.
// Plain C without system calls, so it can be exercised outside the app.
//
// Offsets belong to one build of the executable (AOE_GAME_UUID); GameBridge.m refuses to start on
// any other.
#include "TouchCamera.h"
#include <math.h>
#include <stddef.h>
#include <string.h>

#define AOE_GAME_UUID { 0xb5,0x11,0x03,0x77,0xf8,0x1d,0x31,0x9a,0x92,0xe8,0xaa,0x1b,0xc3,0x1d,0x2b,0xbc }

// --- Addresses, relative to the executable's header ---

enum {
    AoeAtBaseGame = 0x5708280, AoeAtScreen = 0x59eeca8, AoeAtEditor = 0x59f0b68, AoeAtSettings = 0x4d38310,
    AoeAtTextFocus = 0x4d09218, AoeAtInterface = 0x5a03850,
    AoeAtPanelScale = 0x4d30428,            // size of all panels in a match, 1 = 100 % in the game's options
    AoeAtKeyQuery = 0x4d1ee10,              // the interface asks this function, if set, which keys are down
    AoeAtViewUpdate = 0x4a05b50 + 0x60,     // entry of the map view's method table
    AoeAtMenuUpdate = 0x4aa5880,            // entry of the interface's method table
    AoeFnMenuUpdate = 0x3b0f7b8,
    AoeAtMovie = 0x4a0fbc0, AoeAtOldMovie = 0x49fbfa8,      // method tables of the two video players
    AoeAtApplication = 0x56918d0,
    AoeAtTreeWidth = 0x59fa0a4,             // of the tech tree, in units of its page
    AoeFnTooltip = 0x2a7bd8c, AoeFnTooltipCommand = 0x35480e4, AoeFnTooltipTree = 0x38069ac, AoeFnTooltipCampaign = 0x3544fe4,
    AoeAtTooltipCommand = 0x4a12478, AoeAtTooltipTree = 0x4a2ac38, AoeAtTooltipCampaign = 0x4a122a0,
};

typedef struct { float x, y; } AoePointF;

// One input of the panels in a match, as the game's window procedure hands it on.
typedef struct {
    uint8_t left, right, middle, twice, ctrl, alt, shift, pad;
    float x, y;
    int32_t wheel;
    uint8_t rest[0x2c];
    float w, h;
} AoeWidgetInput;
_Static_assert(sizeof(AoeWidgetInput) == 0x48 && offsetof(AoeWidgetInput, w) == 0x40, "layout of the game");

#define AOE_GAME_FUNCTIONS(F) \
    /* map view */ \
    F(uint64_t, update, (void *view), 0x33257d4) \
    F(int, leftUp, (void *view, void *event), 0x332d54c) \
    F(int, leftMove, (void *view, void *event), 0x3326f8c) \
    F(int, doubleClick, (void *view, void *event), 0x333027c) \
    F(int, startBox, (void *view, int action, void *cursor, int modifiers), 0x33274c0) \
    F(void, endBox, (void *view), 0x3325e08) \
    F(void, toView, (void *out, const void *cursor), 0x33166ac) \
    F(int, order, (void *view, void *cursor, int queue, int ctrl, int show, int what, int alt), 0x3328df8) \
    F(int, pick, (void *view, int what, int filter, void *cursor, void *info, void *skip, int a, int b, void *c), 0x331dd10) \
    F(void, selectionChanged, (void *view, void *object), 0x3325704) \
    /* game */ \
    F(int, running, (void *game), 0x2ca8dd4) \
    F(int, canCommand, (void), 0x32bea84) \
    F(void, setMode, (void *game, int mode, int sub), 0x2cb0198) \
    F(void, setZoom, (void *game, float zoom, int instant, uint64_t micros), 0x2ca9818) \
    F(float, actualZoom, (void *game), 0x2ca1954) \
    F(float, zoomOut, (int), 0x32becf8) \
    F(float, zoomIn, (int), 0x32bed08) \
    F(void *, drawSystem, (void *game), 0x2cabf58) \
    F(void *, telemetry, (void), 0x29f9810) \
    F(void, noteActivity, (void *telemetry), 0x29faba0) \
    /* player */ \
    F(void, setViewLoc, (void *player, float x, float y, int force), 0x3401918) \
    F(void, unselectAll, (void *player, int groups), 0x340dc9c) \
    F(void *, findObject, (void *player, int16_t type, void *after, int a, int b, int c), 0x33dd5d4) \
    /* commands of the match screen */ \
    F(void, attackMove, (void *screen), 0x32cc7e0) \
    F(void, patrol, (void *screen), 0x32cc73c) \
    F(void, garrison, (void *screen), 0x32cda94) \
    F(void, stop, (void *screen, const void *noObjects), 0x32d4be8) \
    F(int, turnGate, (void *screen, int forward), 0x32d48e0) \
    F(void, nextIdle, (void *screen, int center), 0x32cc46c) \
    F(void, allIdle, (void *screen), 0x32c5b50) \
    F(void, visibleArmy, (void *screen), 0x32c690c) \
    F(void, wholeArmy, (void *screen), 0x32c65b8) \
    F(void, goToBuilding, (void *screen, void *player, int type, int which), 0x32c53fc) \
    F(void, allBuildings, (void *screen, int type, bool *found, int add), 0x32d455c) \
    F(int, groupKey, (void *screen, int which), 0x32fbb14) \
    F(void, gameMenu, (void *screen), 0x3302a5c) \
    /* interface: which toolkit takes input, the panels, the menus */ \
    F(int, takesInput, (void *game, int menus), 0x2f50914) \
    F(void *, panels, (void), 0x2ac3738) \
    F(void, panelInput, (void *panels, const AoeWidgetInput *in), 0x2ac4d18) \
    F(void *, activePanel, (void *panels, const char *name), 0x2ac6bc8) \
    F(void *, windows, (void), 0x259af50) \
    F(int, pointAt, (void *windows, int x, int y), 0x259b3f4) \
    F(int, press, (void *windows, int button, int x, int y, bool touch, void *manipulators), 0x259b580) \
    F(int, release, (void *windows, int button, int x, int y, void *manipulators), 0x259b988) \
    F(int, wheel, (void *windows, int delta, int x, int y), 0x259bba4) \
    F(int, leave, (void *windows), 0x259bbf0) \
    F(int, dropPress, (void *windows), 0x259bd48) \
    F(void, setFirstRow, (void *list, int row), 0x2ab19cc) \
    F(void, drawList, (void *list, uint32_t z), 0x2ab41f4) \
    F(void *, findWidget, (void *page, const char *name), 0x2a8b4ac) \
    F(void, stopFocus, (void *page), 0x2a8ebf0) \
    F(void *, pointer, (void), 0x23ef5e0) \
    F(void *, under, (void *pointer), 0x23f5c6c) \
    F(AoePointF, pointIn, (void *pointer, void *element), 0x23f0db4) \
    F(void *, visualOf, (void *element), 0x2322de0) \
    F(void *, parentOf, (void *element), 0x2595a08) \
    F(void *, listType, (void), 0x246d460) \
    F(void *, rangeType, (void), 0x244467c) \
    F(void *, buttonType, (void), 0x21e0be8) \
    F(void *, entryType, (void), 0x23afffc) \
    F(void *, textType, (void), 0x24f519c) \
    F(void, scrollTo, (void *list, int what, float offset, void *none), 0x2473598) \
    F(void, freeCounts, (void *counts, size_t size), 0x2403914) \
    F(int, keyState, (int key), 0xc779d0)

#define AOE_FIELD(result, name, args, at) result (*name) args;
typedef struct { uint8_t *base; AOE_GAME_FUNCTIONS(AOE_FIELD) } AoeGame;
#undef AOE_FIELD

static inline void AoeBindGame(AoeGame *g, uint8_t *base) {
    g->base = base;
#define AOE_BIND(result, name, args, at) g->name = (result (*) args)(void *)(base + at);
    AOE_GAME_FUNCTIONS(AOE_BIND)
#undef AOE_BIND
}

// --- Shared with the UI ---

typedef struct { int32_t left, top, right, bottom; } AoeIntRect;

typedef enum { AoeSelNone, AoeSelArmy, AoeSelVillagers, AoeSelBuilding, AoeSelOther } AoeSelection;
typedef enum { AoeModeNormal, AoeModePlace, AoeModePlaceLine, AoeModeTarget } AoeGameMode;

enum { AoeMaxAreas = 48 };
typedef struct {
    bool inMatch;           // a map view exists and the game is running
    bool menu;              // a dialog covers the match
    AoeSelection selection;
    AoeGameMode mode;
    bool rotatable;         // the building being placed can be turned (gates)
    double glide;           // map momentum, px/s
    int32_t w, h;           // view size, px
    double unit;            // px per unit of the panels' layout files, 0 = not known
    double scoreTop;        // upper end of the list of scores at the right edge, px; 0 = no list
    int areas;              // HUD panels, px
    AoeIntRect area[AoeMaxAreas];
} AoeGameState;

// What the fingers want, in the order it happened. Positions are 0..1 of the screen.
typedef enum {
    AoeActNone,
    // Map
    AoeActTap,          // select or order; count 2 = all of that kind
    AoeActOrder,        // always an order
    AoeActBox,          // begins a selection box
    AoeActPress,        // begins setting down a building or a line of walls
    AoeActDrag, AoeActLift, AoeActAbort,
    AoeActCancel,       // leave placement or targeting, otherwise clear the selection
    AoeActCommand,      // count = AoeCommand
    // Panels and menus
    AoeActTouch,        // count = AoeZone
    AoeActSlide,        // moved far enough to mean it
    AoeActRelease,      // lifted: tap, or the end of a press or a scroll
    AoeActLetGo,        // lifted without meaning a tap
    AoeActHover, AoeActUnhover,     // Pencil above the glass
    AoeActGameMenu,
} AoeActKind;

typedef enum { AoeZoneMenu, AoeZonePanel, AoeZoneMinimap } AoeZone;
typedef enum {
    AoeCmdAttackMove, AoeCmdPatrol, AoeCmdGarrison, AoeCmdStop, AoeCmdTurn, AoeCmdIdle, AoeCmdAllIdle,
    AoeCmdTown, AoeCmdAllTowns, AoeCmdArmy, AoeCmdWholeArmy,
    AoeCmdGroup = 0x20,         // + number: select
    AoeCmdSetGroup = 0x40,      // + number: assign
} AoeCommand;

enum { AoeShift = 2 };          // modifier bit of the game's events
typedef struct { AoeActKind kind; int count, modifiers; AoeVec at; double time; } AoeAct;
enum { AoeMaxActs = 64 };
typedef struct { AoeAct a[AoeMaxActs]; int n; } AoeActs;

static inline bool AoeActIsForMap(AoeActKind k) { return k <= AoeActCommand; }

static inline void AoeActAdd(AoeActs *q, AoeAct a) {
    bool moves = a.kind == AoeActDrag || a.kind == AoeActSlide || a.kind == AoeActHover;
    if (moves && q->n && q->a[q->n - 1].kind == a.kind) { q->a[q->n - 1] = a; return; }
    if (q->n == AoeMaxActs) {   // the game stands still: forget what was asked, but end it properly
        q->a[0] = (AoeAct){ .kind = AoeActIsForMap(a.kind) ? AoeActAbort : AoeActLetGo, .time = a.time };
        q->n = 1;
    }
    q->a[q->n++] = a;
}

typedef struct {
    AoeCamInput cam;
    bool touch;             // fingers or Pencil are in use, not a hardware mouse
    bool pointing;          // and point at the map: a building being placed is there, or Pencil hovers
    AoeActs acts;           // for the map
} AoeGameInput;

// --- Reading the game ---

#define AOE_AT(type, p, off) (*(type *)((uint8_t *)(p) + (off)))
// Calls entry `off` of an object's method table.
#define AOE_METHOD(p, off, result, ...) ((result (*)(__VA_ARGS__))AOE_AT(void *, *(void **)(p), off))

static inline void *AoeBaseGame(const AoeGame *g) { return AOE_AT(void *, g->base, AoeAtBaseGame); }
static inline void *AoeScreen(const AoeGame *g) { return AOE_AT(void *, g->base, AoeAtScreen); }

static inline AoeSelection AoeSelectionOf(void *player) {
    int n = AOE_AT(int32_t, player, 0x474);
    if (n < 1) return AoeSelNone;
    AoeSelection best = AoeSelOther;
    for (int i = 0; i < 60 && n > 0; i++) {
        void *o = AOE_AT(void *, player, 0x290 + i * 8);
        if (!o) continue;
        n--;
        void *m = AOE_AT(void *, o, 0x10);
        if (!m || AOE_AT(void *, o, 0x20) != player) continue;
        uint8_t type = AOE_AT(uint8_t, m, 8);
        if (type == 0x50) best = AoeSelBuilding;
        else if (type >= 0x46) {
            if (AOE_AT(uint16_t, m, 0x20) != 4) return AoeSelArmy;
            best = AoeSelVillagers;
        }
    }
    return best;
}

static inline AoeGameMode AoeModeOf(void *game) {
    int m = AOE_AT(int32_t, game, 0xa88);
    return m == 0 ? AoeModeNormal : m == 7 ? AoeModePlace : m == 0x15 ? AoeModePlaceLine : AoeModeTarget;
}

static inline int AoeProgramMode(void *game) {
    void *p = AOE_AT(void *, game, 0x500);
    return p ? AOE_AT(int32_t, p, 8) : 0;
}

// --- Size of the panels in a match ---

// The game fits its panels to a 16:9 picture. A squarer screen leaves them small for fingers, with
// room above them: there they take the same part of the height as on a PC, and an eighth more.
static inline double AoePanelFit(double w, double h) {
    double spare = w > 0 && h > 0 ? h / w * 16 / 9 - 1 : 0;     // 1/3 at 4:3
    return 1 + 1.5 * fmin(fmax(spare, 0), 1.0 / 3);
}

// The player's own choice in the options stays in effect, on top of ours.
enum { AoePanelUnitsWide = 2392 };      // resources and menu buttons side by side
typedef struct { float game, ours; } AoePanelScale;

static inline float *AoePanelScaleAt(const AoeGame *g) { return &AOE_AT(float, g->base, AoeAtPanelScale); }

static inline void AoeFitPanels(const AoeGame *g, AoePanelScale *p, double w, double h) {
    float now;
    __atomic_load(AoePanelScaleAt(g), &now, __ATOMIC_ACQUIRE);
    if (!(now >= 0.5f && now <= 3)) return;
    if (now != p->ours) p->game = now;
    float widest = 3840.0f / AoePanelUnitsWide, want = p->game * (float)AoePanelFit(w, h);
    if (want > widest) want = fmaxf(p->game, widest);
    p->ours = want;
    if (now != want) __atomic_store(AoePanelScaleAt(g), &want, __ATOMIC_RELEASE);
}

static inline void AoeReadState(const AoeGame *g, void *view, const AoeCam *cam, AoeGameState *s) {
    memset(s, 0, offsetof(AoeGameState, area));
    void *game = AoeBaseGame(g), *screen = AoeScreen(g), *player = AOE_AT(void *, view, 0x158);
    if (!game || !screen || !player || AOE_AT(void *, screen, 0xa48) != view) return;
    int program = AoeProgramMode(game);
    s->inMatch = program == 1 || program == 2;
    s->menu = AOE_AT(uint8_t, screen, 0xcd4) != 0;
    s->selection = AoeSelectionOf(player);
    s->mode = AoeModeOf(game);
    if (s->mode == AoeModePlace) {
        int id = AOE_AT(int16_t, game, 0xb02);
        void **masters = AOE_AT(void **, player, 0x28);
        void *m = id >= 0 && id < AOE_AT(int32_t, player, 0x20) && masters ? masters[id] : NULL;
        s->rotatable = m && AOE_AT(uint16_t, m, 0x20) == 0x27;
    }
    s->glide = AoeCamSpeed(cam);
    s->w = AOE_AT(int32_t, view, 0x198);
    s->h = AOE_AT(int32_t, view, 0x19c);
    s->unit = fmin(s->w / 3840.0, s->h / 2160.0) * *AoePanelScaleAt(g);
    for (uint8_t *n = AOE_AT(uint8_t *, screen, 0xd20); n && s->areas < AoeMaxAreas; n = AOE_AT(uint8_t *, n, 0)) {
        AoeIntRect r = AOE_AT(AoeIntRect, n, 0x28);
        if (r.right > r.left && r.bottom > r.top) s->area[s->areas++] = r;
    }
}

// The list of scores grows upwards with every player. The game writes down how high it is.
static inline double AoeScoreTop(const AoeGame *g, double unit, double h) {
    void *manager = g->panels(), *panel = manager ? g->activePanel(manager, "ScorePanel") : NULL;
    void *back = panel ? AOE_AT(void *, panel, 0x238) : NULL;
    if (!back || unit <= 0) return 0;
    float high = AOE_AT(float, back, 0x44);         // 50 without players
    return high > 60 && high < 1500 ? fmax(h - (360 + high) * unit, 1) : 0;     // 360: scorepanel.json
}

// --- Camera ---

// The zoom value that gives `actual` on screen. The game doubles the scale of its normal tiles
// where the GPU allows it; its UHD tiles are already twice as large and use 2z - 1.
static inline double AoeZoomFor(void *game, double zoomNow, double actualNow, double actual) {
    bool uhd = (int)AOE_AT(float, game, 0xaac) == 2;
    double unit = uhd ? actualNow / (2 * zoomNow - 1) : actualNow / zoomNow;
    return uhd ? (actual / unit + 1) / 2 : actual / unit;
}

static inline bool AoeCamRead(const AoeGame *g, void *view, AoeCamView *v) {
    void *game = AoeBaseGame(g), *player = AOE_AT(void *, view, 0x158);
    if (!game || !player) return false;
    double tile = AOE_AT(float, game, 0xab0), zoom = AOE_AT(float, game, 0xaa8), actual = g->actualZoom(game);
    if (!(tile > 1) || !(actual > 0.01) || !(zoom > 0.51)) return false;
    v->x = AOE_AT(float, player, 0x210);
    v->y = AOE_AT(float, player, 0x214);
    v->tw = tile * actual;
    bool uhd = (int)AOE_AT(float, game, 0xaac) == 2;
    double unit = uhd ? actual / (2 * zoom - 1) : actual / zoom, lo = g->zoomOut(0), hi = g->zoomIn(0);
    v->twMin = tile * unit * (uhd ? 2 * lo - 1 : lo);
    v->twMax = tile * unit * (uhd ? 2 * hi - 1 : hi);
    v->w = AOE_AT(int32_t, view, 0x198);
    v->h = AOE_AT(int32_t, view, 0x19c);
    return v->w > 1 && v->h > 1 && v->twMin > 1 && v->twMax >= v->twMin;
}

static inline void AoeMoveCamera(const AoeGame *g, void *view, AoeCam *cam, const AoeCamInput *in, double now) {
    AoeCamView v;
    if (!AoeCamRead(g, view, &v)) return;
    double tw = v.tw;
    if (!AoeCamStep(cam, in, &v, now)) return;
    void *game = AoeBaseGame(g), *player = AOE_AT(void *, view, 0x158);
    if (fabs(v.tw - tw) > 1e-4) {
        double tile = AOE_AT(float, game, 0xab0);
        g->setZoom(game, (float)AoeZoomFor(game, AOE_AT(float, game, 0xaa8), tw / tile, v.tw / tile), 1, 0);
    }
    g->setViewLoc(player, (float)v.x, (float)v.y, 0);
    if (AoeCamRead(g, view, &v)) AoeCamSettle(cam, in, &v);
}

// --- Touch on the map ---

// Node of an integer player setting (hash table of the C++ library: next, hash, key, value).
static inline int32_t *AoeSettingValue(const AoeGame *g, int key) {
    void *s = AOE_AT(void *, g->base, AoeAtSettings);
    if (!s) return NULL;
    int left = 4096;
    for (uint8_t *n = AOE_AT(uint8_t *, s, 0x40); n && left--; n = AOE_AT(uint8_t *, n, 0))
        if (AOE_AT(int32_t, n, 0x10) == key) return &AOE_AT(int32_t, n, 0x14);
    return NULL;
}

// A finished, undamaged building of your own is something you tap to open it, even with units
// selected. Farms (they hold food), foundations and damaged buildings are work: the game decides.
static inline bool AoeIsOpenable(void *o, void *player) {
    void *m = AOE_AT(void *, o, 0x10);
    return m && AOE_AT(void *, o, 0x20) == player && AOE_AT(uint8_t, m, 8) == 0x50 &&
           AOE_AT(uint8_t, o, 0x164) == 2 && AOE_AT(float, o, 0x150) <= 0 &&
           AOE_AT(float, o, 0x118) >= AOE_AT(int16_t, m, 0x4a);
}

// A place on the map in the two forms the game's functions take.
typedef struct { int32_t type, modifiers; int16_t x, y, none; uint8_t kind, rest[49]; } AoeEvent;
typedef struct { int32_t x, y, x2, y2; uint16_t kind; uint8_t inside, pad; } AoeCursor;
enum { AoeLeftButton = 0x104, AoeKindDown = 1, AoeKindUp = 2, AoeKindMove = 3 };

static inline AoeEvent AoeEventFor(void *view, const AoeAct *a, int kind) {
    AoeEvent e = { .type = AoeLeftButton, .modifiers = a->modifiers, .kind = (uint8_t)kind };
    e.x = (int16_t)lrint(AOE_AT(int32_t, view, 0x188) + a->at.x * AOE_AT(int32_t, view, 0x198));
    e.y = (int16_t)lrint(AOE_AT(int32_t, view, 0x18c) + a->at.y * AOE_AT(int32_t, view, 0x19c));
    return e;
}
static inline AoeCursor AoeCursorFor(const AoeEvent *e) { return (AoeCursor){ e->x, e->y, e->x, e->y, 1, 1, 0 }; }

// Select or order. The game's own one-button rules decide: order what is tapped if the selected
// units can do something with it, move there if it is ground, select it otherwise.
static inline void AoeGameTap(const AoeGame *g, void *view, AoeEvent *e) {
    void *game = AoeBaseGame(g), *player = AOE_AT(void *, view, 0x158);
    AoeSelection sel = AoeSelectionOf(player);
    int32_t *twoButtons = NULL, before = 0;
    if (AoeProgramMode(game) == 1 && (sel == AoeSelArmy || sel == AoeSelVillagers)) {
        AoeCursor c = AoeCursorFor(e);
        uint64_t info[8] = {0};
        bool opens = g->pick(view, 2, 1, &c, info, NULL, 1, 0, NULL) == 2 && info[2] &&
                     AoeIsOpenable((void *)(uintptr_t)info[2], player);
        if (!opens) twoButtons = AoeSettingValue(g, 3);
    }
    if (twoButtons) { before = *twoButtons; *twoButtons = 0; }
    g->leftUp(view, e);
    if (twoButtons) *twoButtons = before;
}

// Where the hand came down. The corner of a box that stays put is read from here, so this is set
// once; the corner that moves (0x21c) is kept by the game's own move function.
static inline void AoeSetTouchPoint(void *view, const AoeEvent *e) {
    AOE_AT(int32_t, view, 0x34) = e->x;
    AOE_AT(int32_t, view, 0x38) = e->y;
}

// A box in progress disappears without selecting anything.
static inline void AoeDropBox(const AoeGame *g, void *view) {
    int32_t *action = &AOE_AT(int32_t, view, 0x218);
    if (!*action) return;
    if (*action == 2) *action = 3;          // ends without a result
    g->endBox(view);
    AOE_AT(uint8_t, view, 0x12888) = 0;
}

static inline void AoeRunCommand(const AoeGame *g, void *view, int c) {
    static const int16_t towns[] = { 109, 71, 141, 142 };       // town center, by age
    void *screen = AoeScreen(g), *player = AOE_AT(void *, view, 0x158);
    if (c >= AoeCmdSetGroup) { g->groupKey(screen, c - AoeCmdSetGroup - 1); return; }
    if (c >= AoeCmdGroup) { g->groupKey(screen, c - AoeCmdGroup + 0x13); return; }
    switch (c) {
        case AoeCmdAttackMove: g->attackMove(screen); break;
        case AoeCmdPatrol: g->patrol(screen); break;
        case AoeCmdGarrison: g->garrison(screen); break;
        case AoeCmdStop: { void *none[3] = {0}; g->stop(screen, none); break; }
        case AoeCmdTurn: g->turnGate(screen, 1); break;
        case AoeCmdIdle: g->nextIdle(screen, 1); break;
        case AoeCmdAllIdle: g->allIdle(screen); break;
        case AoeCmdArmy: g->visibleArmy(screen); break;
        case AoeCmdWholeArmy: g->wholeArmy(screen); break;
        case AoeCmdTown: case AoeCmdAllTowns:
            for (int i = 0; i < 4; i++) {
                if (!g->findObject(player, towns[i], NULL, 1, 0, 1)) continue;
                bool found = false;
                if (c == AoeCmdTown) g->goToBuilding(screen, player, towns[i], -1);
                else g->allBuildings(screen, towns[i], &found, 0);
                return;
            }
            break;
        default: break;
    }
}

static inline bool AoeViewReady(const AoeGame *g, void *view) {
    void *game = AoeBaseGame(g), *screen = AoeScreen(g);
    return game && screen && AOE_AT(void *, view, 0x158) && AOE_AT(void *, screen, 0xa48) == view;
}

typedef enum { AoeHandFree, AoeHandBox, AoeHandPress } AoeHand;
static const double AoeActExpires = 1.5;    // s; what was tapped while the game stood still is void

static inline void AoeActOnMap(const AoeGame *g, void *view, AoeHand *hand, const AoeAct *a, double now) {
    void *game = AoeBaseGame(g), *player = AOE_AT(void *, view, 0x158);
    bool old = now - a->time > AoeActExpires;
    int mode = AOE_AT(int32_t, game, 0xa88);
    bool able = g->running(game) && g->canCommand();
    switch (a->kind) {
        case AoeActTap: {
            if (old || !able) return;
            AoeEvent e = AoeEventFor(view, a, AoeKindUp);
            if (mode == 0) {
                if (a->count == 2 && g->doubleClick(view, &e)) return;
                AoeGameTap(g, view, &e);
                return;
            }
            // Choosing a target: the view's own press and lift, which also end the mode.
            AoeEvent d = AoeEventFor(view, a, AoeKindDown);
            AOE_METHOD(view, 0x88, int, void *, void *)(view, &d);
            AOE_METHOD(view, 0x98, int, void *, void *)(view, &e);
            return;
        }
        case AoeActOrder: {
            if (old || !able || mode != 0) return;
            AoeEvent e = AoeEventFor(view, a, AoeKindUp);
            AoeCursor c = AoeCursorFor(&e), v = c;
            g->toView(&v, &c);
            g->order(view, &v, (a->modifiers & AoeShift) != 0, 0, 1, -1, 0);
            return;
        }
        case AoeActBox: {
            if (old || !able || mode != 0) return;
            AoeEvent e = AoeEventFor(view, a, AoeKindDown);
            AoeCursor c = AoeCursorFor(&e);
            AoeSetTouchPoint(view, &e);
            g->startBox(view, 2, &c, a->modifiers);
            *hand = AoeHandBox;
            return;
        }
        case AoeActPress: {
            if (old || !able) return;
            AoeEvent e = AoeEventFor(view, a, AoeKindDown);
            AOE_METHOD(view, 0x88, int, void *, void *)(view, &e);
            *hand = AoeHandPress;
            return;
        }
        case AoeActDrag: {
            AoeEvent e = AoeEventFor(view, a, AoeKindMove);
            if (*hand == AoeHandBox && AOE_AT(int32_t, view, 0x218)) g->leftMove(view, &e);
            else if (*hand == AoeHandPress) AOE_METHOD(view, 0x90, int, void *, void *)(view, &e);
            return;
        }
        case AoeActLift: {
            AoeEvent e = AoeEventFor(view, a, AoeKindUp);
            if (*hand == AoeHandBox && AOE_AT(int32_t, view, 0x218)) {
                AoeEvent m = AoeEventFor(view, a, AoeKindMove);
                g->leftMove(view, &m);          // the last corner counts too
                g->leftUp(view, &e);
                // A box drawn back to its start is a click to the game, which marks it with mode 6.
                if (AOE_AT(int32_t, game, 0xa88) == 6) g->setMode(game, 0, 0);
            } else if (*hand == AoeHandPress) AOE_METHOD(view, 0x98, int, void *, void *)(view, &e);
            *hand = AoeHandFree;
            return;
        }
        case AoeActAbort:
            if (*hand != AoeHandFree) AoeDropBox(g, view);
            *hand = AoeHandFree;
            return;
        case AoeActCancel:
            if (old) return;
            AoeDropBox(g, view);
            *hand = AoeHandFree;
            if (mode) g->setMode(game, 0, 0);
            else if (AOE_AT(int32_t, player, 0x474) > 0) {
                g->unselectAll(player, 1);
                g->selectionChanged(view, NULL);
            }
            return;
        case AoeActCommand: if (!old) AoeRunCommand(g, view, a->count); return;
        default: return;
    }
}

// --- Per frame ---

static inline uint64_t AoeGameFrame(const AoeGame *g, void *view, AoeCam *cam, AoeHand *hand, const AoeGameInput *in, double now) {
    // First what was touched, on the picture the player was looking at.
    if (AoeViewReady(g, view)) {
        if (in->acts.n) g->noteActivity(g->telemetry());
        for (int i = 0; i < in->acts.n && AoeViewReady(g, view); i++) AoeActOnMap(g, view, hand, &in->acts.a[i], now);
    }
    // The pointer is away while fingers are in use: no scrolling at the screen edge then.
    void *game = AoeBaseGame(g), *prefs = game ? AOE_AT(void *, game, 0x388) : NULL;
    uint8_t edge = 0;
    bool off = in->touch && prefs;
    if (off) { edge = AOE_AT(uint8_t, prefs, 0x381); AOE_AT(uint8_t, prefs, 0x381) = 0; }
    // What lies under the pointer is drawn while the mouse is inside the window, which only a mouse tells.
    void *app = in->touch ? AOE_AT(void *, g->base, AoeAtApplication) : NULL;
    if (app) AOE_AT(uint8_t, app, 0x95) = in->pointing;
    uint64_t result = g->update(view);
    if (off) AOE_AT(uint8_t, prefs, 0x381) = edge;
    if (AoeViewReady(g, view)) AoeMoveCamera(g, view, cam, &in->cam, now);
    return result;
}
