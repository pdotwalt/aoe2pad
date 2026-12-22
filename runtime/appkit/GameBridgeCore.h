#pragma once
// The part of the game bridge that runs inside the game's own frame and click handlers.
// Plain C without system calls, so it can be exercised outside the app.
//
// Everything here runs on the game's thread. Offsets belong to one build of the executable
// (AOE_GAME_UUID); GameBridge.m refuses to start on any other.
#include "TouchCamera.h"
#include <stddef.h>
#include <string.h>

#define AOE_GAME_UUID { 0xb5,0x11,0x03,0x77,0xf8,0x1d,0x31,0x9a,0x92,0xe8,0xaa,0x1b,0xc3,0x1d,0x2b,0xbc }

// --- Addresses, relative to the executable's header ---

enum {
    AoeAtBaseGame = 0x5708280, AoeAtScreen = 0x59eeca8, AoeAtSettings = 0x4d38310,
    AoeAtTextFocus = 0x4d09218,
    AoeAtViewTable = 0x4a05b50, AoeSlotUpdate = 0x60, AoeSlotLeftUp = 0xd8,
    AoeFnUpdate = 0x33257d4, AoeFnLeftUp = 0x332d54c,
    AoeFnSetViewLoc = 0x3401918, AoeFnSetZoom = 0x2ca9818, AoeFnActualZoom = 0x2ca1954,
    AoeFnZoomOut = 0x32becf8, AoeFnZoomIn = 0x32bed08, AoeFnSetMode = 0x2cb0198,
    AoeFnUnselectAll = 0x340dc9c, AoeFnSelectionChanged = 0x3325704, AoeFnPick = 0x331dd10,
    AoeFnEndDrag = 0x3325e08,
};

typedef struct {
    uint8_t *base;
    uint64_t (*update)(void *view);
    int (*leftUp)(void *view, void *event);
    void (*setViewLoc)(void *player, float x, float y, int force);
    void (*setZoom)(void *game, float zoom, int instant, uint64_t micros);
    float (*actualZoom)(void *game);
    float (*zoomOut)(int);
    float (*zoomIn)(int);
    void (*setMode)(void *game, int mode, int sub);
    void (*unselectAll)(void *player, int groups);
    void (*selectionChanged)(void *view, void *object);
    int (*pick)(void *view, int what, int filter, void *cursor, void *info, void *skip, int a, int b, void *c);
    void (*endDrag)(void *view);
} AoeGame;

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
    int areas;              // HUD panels, px
    AoeIntRect area[AoeMaxAreas];
} AoeGameState;

enum { AoeMaxTaps = 8 };
typedef struct { AoeVec at; double time; } AoeTap;     // 0..1 of the view; time 0 = used

enum { AoeAskCancel = 1 };  // leave placement or targeting, otherwise clear the selection

typedef struct {
    AoeCamInput cam;
    bool touch;             // fingers or Pencil are in use, not a hardware mouse
    uint32_t ask;
    // Left clicks at these spots are finger or Pencil taps (newest AoeMaxTaps).
    AoeTap tap[AoeMaxTaps];
    uint32_t taps;
} AoeGameInput;

// --- Reading the game ---

#define AOE_AT(type, p, off) (*(type *)((uint8_t *)(p) + (off)))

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
    for (uint8_t *n = AOE_AT(uint8_t *, screen, 0xd20); n && s->areas < AoeMaxAreas; n = AOE_AT(uint8_t *, n, 0)) {
        AoeIntRect r = AOE_AT(AoeIntRect, n, 0x28);
        if (r.right > r.left && r.bottom > r.top) s->area[s->areas++] = r;
    }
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

// --- Per frame ---

static inline uint64_t AoeGameFrame(const AoeGame *g, void *view, AoeCam *cam, const AoeGameInput *in, double now) {
    // The pointer of a finger rests where it last touched: no scrolling at the screen edge then.
    void *game = AoeBaseGame(g), *prefs = game ? AOE_AT(void *, game, 0x388) : NULL;
    uint8_t edge = 0;
    bool off = in->touch && prefs;
    if (off) { edge = AOE_AT(uint8_t, prefs, 0x381); AOE_AT(uint8_t, prefs, 0x381) = 0; }
    uint64_t result = g->update(view);
    if (off) AOE_AT(uint8_t, prefs, 0x381) = edge;

    void *screen = AoeScreen(g), *player = AOE_AT(void *, view, 0x158);
    if (!game || !player || !screen || AOE_AT(void *, screen, 0xa48) != view) return result;
    AoeMoveCamera(g, view, cam, &in->cam, now);
    if (in->ask & AoeAskCancel) {
        if (AOE_AT(int32_t, view, 0x218)) g->endDrag(view);
        if (AOE_AT(int32_t, game, 0xa88)) g->setMode(game, 0, 0);
        else if (AOE_AT(int32_t, player, 0x474) > 0) {
            g->unselectAll(player, 1);
            g->selectionChanged(view, NULL);
        }
    }
    return result;
}

// --- Taps ---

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

// Which of the reported taps a button-up belongs to, or -1 for a mouse click.
static inline int AoeTapFor(const AoeGameInput *in, void *view, void *event, double now) {
    double w = AOE_AT(int32_t, view, 0x198), h = AOE_AT(int32_t, view, 0x19c);
    double x = AOE_AT(int16_t, event, 8) - AOE_AT(int32_t, view, 0x188);
    double y = AOE_AT(int16_t, event, 0xa) - AOE_AT(int32_t, view, 0x18c);
    int found = -1;
    for (int i = 0; i < AoeMaxTaps; i++) {
        const AoeTap *t = &in->tap[i];
        if (t->time <= 0 || now - t->time > 1.5 || fabs(t->at.x * w - x) > 4 || fabs(t->at.y * h - y) > 4) continue;
        if (found < 0 || t->time < in->tap[found].time) found = i;
    }
    return found;
}

// Left button up. A tap uses the game's own one-button rules: order what is tapped if the
// selected units can do something with it, move there if it is ground, select it otherwise.
static inline int AoeGameLeftUp(const AoeGame *g, void *view, void *event, bool tap) {
    void *game = AoeBaseGame(g), *player = AOE_AT(void *, view, 0x158);
    if (!tap || !game || !player || AOE_AT(int32_t, game, 0xa88) != 0 || AoeProgramMode(game) != 1)
        return g->leftUp(view, event);
    AoeSelection sel = AoeSelectionOf(player);
    if (sel != AoeSelArmy && sel != AoeSelVillagers) return g->leftUp(view, event);

    int x = AOE_AT(int16_t, event, 8), y = AOE_AT(int16_t, event, 0xa);
    struct { int32_t x, y, sx, sy; uint16_t kind; uint8_t inside, pad; } cursor = { x, y, x, y, 1, 1, 0 };
    uint64_t info[8] = {0};
    if (g->pick(view, 2, 1, &cursor, info, NULL, 1, 0, NULL) == 2 && info[2] &&
        AoeIsOpenable((void *)(uintptr_t)info[2], player)) return g->leftUp(view, event);

    int32_t *twoButtons = AoeSettingValue(g, 3);
    int32_t before = twoButtons ? *twoButtons : 0;
    if (twoButtons) *twoButtons = 0;
    int r = g->leftUp(view, event);
    if (twoButtons) *twoButtons = before;
    return r;
}
