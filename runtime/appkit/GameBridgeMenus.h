#pragma once
// Touch for everything of the game that is not the map: the panels of a match and the menus. A
// finger is handed to the game's two interface toolkits directly, on the game's thread, and
// leaves nothing behind when it lifts: no pointer, no highlight, no open tooltip.
//
//   Menu     touching highlights, lifting presses; a slide moves the list under the finger, or
//            the slider, scroll bar or picture if there is no list to move. The lists of the older
//            screens are moved by GameBridgePages.h, and there a finger beside a slider takes it, too.
//   Panel    a button goes down with the finger and counts when it lifts; resting shows its tooltip
//   Minimap  pressed as long as the finger is down
//   Video    a tap skips it
#include "GameBridgeCore.h"
#include "GameBridgePages.h"

static const double AoeMenuHold = 0.25;     // s; a resting finger presses, if nothing can scroll
static const double AoeRestShows = 0.22;    // s; a finger that rests this long reads a tooltip
static const double AoePanelRoll = 0.015;   // of the screen height; a finger rolls this far on a button of a panel
static const double AoeTwice = 0.35;        // s between the taps of a double tap
static const double AoeTwiceNear = 0.024;   // of the screen height; fingers land a little off
static const double AoeAimNear[] = { 0.012, 0.022 };     // of the screen height; so far beside a button still hits it
static const double AoeListGlide = 0.5;     // s; time constant of a thrown list, as on iPad
static const double AoeListNotch = 0.035;   // of the screen height; for lists that only know steps

typedef enum { AoeUiFree, AoeUiOpen, AoeUiPressed, AoeUiScrolls, AoeUiRows, AoeUiSteps } AoeUiState;

typedef struct {
    AoeUiState state;
    AoeZone zone;
    bool held, lift;        // looked at after resting; press ends with the next frame
    bool down;              // the menus believe the finger presses, see AoeUiKey
    bool quiet;             // no tooltips: the finger has not rested. Also read by the older screens' thread
    int modifiers;
    AoeVec start, at;       // px
    double began, w, h;
    AoeVec tapAt;
    double tapTime;
    // The list under the finger
    void *list, *alive;     // with its reference counts: [0] owners, [1] observers
    bool across;
    double unit, from, grip;        // list units per px, offset and finger when it was taken
    double offset, speed, tick;     // speed in px/s
    AoeTrail trail;
    // The list of an older screen under the finger, or the slider
    AoePageLists *pages;    // NULL without them
    AoePageList rows;
    bool slider;
    double beside;          // from the finger to the place it holds the slider at, px
    AoeActs todo;
} AoeUi;

// --- Handing input to the toolkits ---

typedef enum { AoeUiMove, AoeUiDown, AoeUiUp, AoeUiStep, AoeUiLeave, AoeUiDrop } AoeUiSend;

// The controls of the menus do not trust the press they are given: they ask whether the button is
// down now, and without a yes a button lights up but never clicks, and a slider does not move.
static inline int AoeUiKey(const AoeGame *g, const AoeUi *ui, int key) {
    enum { Button = 1, Shift = 0x10, Down = -0x8000 };
    if (key == Button && ui->down) return Down;
    if (key == Shift && ui->state != AoeUiFree && (ui->modifiers & AoeShift)) return Down;
    return g->keyState(key);
}

static inline void AoeUiTell(const AoeGame *g, AoeUi *ui, AoeUiSend what, AoeVec p, int step) {
    void *game = AoeBaseGame(g);
    if (!game) return;
    bool gone = what == AoeUiLeave || what == AoeUiDrop;
    int x = (int)lrint(p.x), y = (int)lrint(p.y);
    if (g->takesInput(game, 0)) {
        void *panels = g->panels();
        AoeWidgetInput in;
        memset(&in, 0, sizeof(in));
        in.left = what == AoeUiDown || (what == AoeUiMove && ui->state == AoeUiPressed);
        in.shift = (ui->modifiers & AoeShift) != 0;
        // Away is above the middle: at the left or right edge the tech tree would go on scrolling.
        in.x = gone ? (float)(ui->w / 2) : (float)x;
        in.y = gone ? -64 : (float)y;
        if (!gone && ui->pages) __atomic_store_n(&ui->pages->edge, x < 0.04 * ui->w || x > 0.96 * ui->w, __ATOMIC_RELEASE);
        in.wheel = what == AoeUiStep ? step : 0;
        in.w = (float)ui->w;
        in.h = (float)ui->h;
        if (panels) g->panelInput(panels, &in);
    }
    void *w = g->takesInput(game, 1) && AOE_AT(void *, g->base, AoeAtInterface) ? g->windows() : NULL;
    if (!w) { ui->down = false; return; }
    switch (what) {
        case AoeUiMove: g->pointAt(w, x, y); break;
        case AoeUiDown: g->pointAt(w, x, y); ui->down = true; g->press(w, 0, x, y, false, NULL); break;
        case AoeUiUp: g->pointAt(w, x, y); ui->down = false; g->release(w, 0, x, y, NULL); break;
        case AoeUiStep: g->wheel(w, step * 120, x, y); break;
        case AoeUiDrop: ui->down = false; g->dropPress(w); g->leave(w); break;
        case AoeUiLeave: g->leave(w); break;
    }
}

// --- Lists ---

static inline bool AoeIs(void *element, void *type) { return AOE_METHOD(element, 0x38, int, void *, void *)(element, type) & 1; }
static inline double AoeListRoom(void *list, bool across) {
    double room = AOE_AT(float, list, across ? 0x1d0 : 0x1dc) - AOE_AT(float, list, across ? 0x1d8 : 0x1e4);
    return room > 0.5 ? room : 0;
}

// The innermost list under the point last told that can move this way. `fixed`: a slider or scroll
// bar is there instead, which wants the finger for itself.
static inline void *AoeListUnder(const AoeGame *g, bool across, bool *fixed) {
    void *game = AoeBaseGame(g);
    *fixed = false;
    if (!game || !g->takesInput(game, 1) || !AOE_AT(void *, g->base, AoeAtInterface) || !g->windows()) return NULL;
    void *pointer = g->pointer(), *e = pointer ? g->under(pointer) : NULL;
    if (!e) return NULL;
    e = AOE_METHOD(e, 0, void *, void *)(e);        // from its input interface to the element
    e = e ? g->visualOf(e) : NULL;
    void *list = g->listType(), *range = g->rangeType();
    for (int depth = 0; e && depth < 256; depth++, e = g->parentOf(e)) {
        if (AoeIs(e, range)) { *fixed = true; return NULL; }
        if (AoeIs(e, list) && AoeListRoom(e, across) > 0) return e;
    }
    return NULL;
}

// Whether something that takes a tap is under the point last told. What fills the screen does not
// count: the game lays invisible buttons behind its menus and dialogs.
static inline bool AoeControlUnder(const AoeGame *g) {
    void *game = AoeBaseGame(g);
    if (!game || !g->takesInput(game, 1) || !AOE_AT(void *, g->base, AoeAtInterface) || !g->windows()) return false;
    void *pointer = g->pointer(), *e = pointer ? g->under(pointer) : NULL;
    if (!e) return false;
    e = AOE_METHOD(e, 0, void *, void *)(e);
    e = e ? g->visualOf(e) : NULL;
    void *types[] = { g->buttonType(), g->entryType(), g->textType(), g->rangeType() };
    for (int depth = 0; e && depth < 256; depth++, e = g->parentOf(e))
        for (int i = 0; i < 4; i++)
            if (AoeIs(e, types[i])) return !(AOE_AT(float, e, 0xf4) > 1500 && AOE_AT(float, e, 0xf8) > 1000);
    return false;
}

static inline void AoeListDrop(const AoeGame *g, AoeUi *ui) {
    if (ui->alive && __atomic_fetch_add((int32_t *)ui->alive + 1, -1, __ATOMIC_ACQ_REL) == 1) g->freeCounts(ui->alive, 8);
    ui->list = ui->alive = NULL;
    ui->speed = 0;
}
static inline bool AoeListAlive(const AoeUi *ui) {
    return ui->list && ui->alive && __atomic_load_n((int32_t *)ui->alive, __ATOMIC_ACQUIRE) > 0;
}

static inline double AoeAlong(const AoeUi *ui, AoeVec p) { return ui->across ? p.x : p.y; }

static inline bool AoeListMove(const AoeGame *g, AoeUi *ui, double to) {
    if (!AoeListAlive(ui)) return false;
    double room = AoeListRoom(ui->list, ui->across), was = ui->offset;
    ui->offset = to < 0 ? 0 : to > room ? room : to;
    if (ui->offset != was) g->scrollTo(ui->list, ui->across ? 9 : 10, (float)ui->offset, NULL);
    return ui->offset == to;
}

// The finger takes hold of the list where it is now, so nothing jumps.
static inline void AoeListTake(const AoeGame *g, AoeUi *ui, void *list, bool across, double now) {
    AoeListDrop(g, ui);
    ui->list = list;
    ui->across = across;
    ui->alive = AOE_AT(void *, list, 0x10);
    if (ui->alive) __atomic_fetch_add((int32_t *)ui->alive + 1, 1, __ATOMIC_ACQ_REL);
    // How far a px reaches inside the list, whatever scale the menu is drawn at.
    void *pointer = g->pointer(), *element = (uint8_t *)list + 0x98;
    AoeUiTell(g, ui, AoeUiMove, ui->start, 0);
    AoePointF a = g->pointIn(pointer, element);
    AoeUiTell(g, ui, AoeUiMove, ui->at, 0);
    AoePointF b = g->pointIn(pointer, element);
    double moved = AoeAlong(ui, ui->at) - AoeAlong(ui, ui->start), k = moved ? (across ? b.x - a.x : b.y - a.y) / moved : 1;
    if (!(k > 0.02 && k < 50)) k = 1;
    // Some lists count in entries instead of lengths.
    double shown = AOE_AT(float, list, across ? 0x1d8 : 0x1e4), size = AOE_AT(float, list, across ? 0xf4 : 0xf8);
    ui->unit = size > 0 && shown / size < 0.5 ? k * shown / size : k;
    ui->from = ui->offset = AOE_AT(float, list, across ? 0x1d4 : 0x1e0);
    ui->grip = AoeAlong(ui, ui->at);
    ui->state = AoeUiScrolls;
    ui->trail.count = 0;
    AoeTrailAdd(&ui->trail, ui->at, now);
    AoeUiTell(g, ui, AoeUiLeave, ui->at, 0);
}

// --- Lists of the older screens ---

static inline bool AoeRowsUnder(const AoeGame *g, const AoeUi *ui, AoeVec p, double now, AoePageList *found) {
    void *game = AoeBaseGame(g);
    return ui->pages && ui->zone == AoeZoneMenu && game && g->takesInput(game, 0) &&
           AoePageListAt(ui->pages, p.x / ui->w, p.y / ui->h, now, found);
}
static inline double AoeRowsAlong(const AoeUi *ui, AoeVec p) { return ui->rows.across ? p.x : p.y; }
static inline void AoeUiHoldRows(const AoeGame *g, AoeUi *ui, double now) {
    ui->from = AoeRowsTake(ui->pages, &ui->rows, now);
    ui->grip = AoeRowsAlong(ui, ui->at);
    ui->state = AoeUiRows;
    ui->trail.count = 0;
    AoeTrailAdd(&ui->trail, ui->at, now);
    AoeUiTell(g, ui, AoeUiLeave, ui->at, 0);
}
static inline double AoeRowsPer(const AoeUi *ui) { return 1 / (ui->rows.pitch * ui->h); }     // px

// --- What the finger does ---

// Videos listen to keys only. A tap gives their player the key that ends them.
static inline bool AoeSkipVideo(const AoeGame *g) {
    void *game = AoeBaseGame(g), *player = game ? AOE_AT(void *, game, 0x500) : NULL;
    if (!player) return false;
    uint8_t *table = AOE_AT(uint8_t *, player, 0);
    if (table != g->base + AoeAtMovie && table != g->base + AoeAtOldMovie) return false;
    AoeEvent escape = { .type = 3 };
    AOE_METHOD(player, 0x30, int, void *, void *)(player, &escape);
    return true;
}

static inline double AoeUiDistance(AoeVec a, AoeVec b) { return hypot(a.x - b.x, a.y - b.y); }

// Points at what the finger means: a finger is less exact than a mouse, so a touch right beside a
// button counts for the button.
static inline AoeVec AoeUiAim(const AoeGame *g, AoeUi *ui, AoeVec p) {
    static const double way[8][2] = { {0, -1}, {0, 1}, {-1, 0}, {1, 0}, {-0.7, -0.7}, {0.7, -0.7}, {-0.7, 0.7}, {0.7, 0.7} };
    AoeUiTell(g, ui, AoeUiMove, p, 0);
    void *game = AoeBaseGame(g);
    if (ui->zone != AoeZoneMenu || !game || !g->takesInput(game, 1) || AoeControlUnder(g)) return p;
    for (int i = 0; i < 16; i++) {
        double r = AoeAimNear[i / 8] * ui->h;
        AoeVec q = { p.x + way[i % 8][0] * r, p.y + way[i % 8][1] * r };
        if (q.x < 0 || q.y < 0 || q.x >= ui->w || q.y >= ui->h) continue;
        AoeUiTell(g, ui, AoeUiMove, q, 0);
        if (AoeControlUnder(g)) return q;
    }
    AoeUiTell(g, ui, AoeUiMove, p, 0);
    return p;
}

static inline AoeVec AoeUiSteady(const AoeUi *ui, AoeVec p) {
    return ui->zone == AoeZonePanel && AoeUiDistance(p, ui->start) < AoePanelRoll * ui->h ? ui->start : p;
}
static inline void AoeUiQuiet(AoeUi *ui, bool quiet) { __atomic_store_n(&ui->quiet, quiet, __ATOMIC_RELEASE); }

// The slider of an older screen beside the finger. Its knob is taken where it is, so that it does not jump.
static inline bool AoeUiTakeSlider(const AoeGame *g, AoeUi *ui, AoeVec p, double now) {
    void *game = AoeBaseGame(g);
    AoePageSlider s = { 0 };
    if (!ui->pages || ui->zone != AoeZoneMenu || !game || !g->takesInput(game, 0) ||
        !AoePageSliderAt(ui->pages, p.x / ui->w, p.y / ui->h, ui->w / ui->h, now, &s)) return false;
    double x = fmin(fmax(p.x, s.x * ui->w), (s.x + s.w) * ui->w), knob = s.knob * ui->w;
    if (fabs(p.x - knob) < 1.5 * AoeSliderNear * ui->h) x = knob;
    ui->beside = x - p.x;
    ui->start = (AoeVec){ x, s.y * ui->h };
    AoeUiTell(g, ui, AoeUiMove, ui->start, 0);
    return true;
}

static inline void AoeUiPress(const AoeGame *g, AoeUi *ui, AoeVec p) {
    AoeUiTell(g, ui, AoeUiDown, p, 0);
    ui->state = AoeUiPressed;
}

static inline void AoeUiSlide(const AoeGame *g, AoeUi *ui, double now) {
    AoeVec d = { ui->at.x - ui->start.x, ui->at.y - ui->start.y };
    bool across = fabs(d.x) > fabs(d.y), fixed = ui->slider;
    if (!fixed) {
        if (AoeRowsUnder(g, ui, ui->start, now, &ui->rows) && ui->rows.across) { AoeUiHoldRows(g, ui, now); return; }
        void *list = AoeListUnder(g, across, &fixed);
        if (list) { AoeListTake(g, ui, list, across, now); return; }
    }
    if (!fixed && AoeRowsUnder(g, ui, ui->start, now, &ui->rows)) {
        fixed = ui->start.x >= ui->rows.bar * ui->w;
        if (!fixed) { AoeUiHoldRows(g, ui, now); return; }
    }
    if (!fixed && fabs(d.y) > fabs(d.x) * 1.2) {        // panels know steps only
        ui->state = AoeUiSteps;
        ui->grip = ui->start.y;
        return;
    }
    AoeUiPress(g, ui, ui->start);
    AoeUiTell(g, ui, AoeUiMove, ui->at, 0);
}

static inline void AoeUiStepTo(const AoeGame *g, AoeUi *ui) {
    double notch = AoeListNotch * ui->h;
    while (fabs(ui->at.y - ui->grip) >= notch) {
        int step = ui->at.y > ui->grip ? 1 : -1;
        AoeUiTell(g, ui, AoeUiStep, ui->start, step);
        ui->grip += step * notch;
    }
}

static inline void AoeUiEnd(AoeUi *ui) {
    ui->state = AoeUiFree;
    ui->lift = false;
}

static inline void AoeUiAct(const AoeGame *g, AoeUi *ui, const AoeAct *a, double now) {
    AoeVec p = { a->at.x * ui->w, a->at.y * ui->h };
    if (a->kind == AoeActTouch) ui->slider = false;
    else if (ui->slider && ui->state != AoeUiFree) p = (AoeVec){ p.x + ui->beside, ui->start.y };
    ui->modifiers = a->modifiers;
    switch (a->kind) {
        case AoeActTouch: {
            bool caught = ui->list && fabs(ui->speed) > 0;
            if (ui->state == AoeUiPressed) AoeUiTell(g, ui, AoeUiDrop, p, 0);
            if (ui->state == AoeUiRows) AoeRowsThrow(ui->pages, 0, now);
            AoeUiEnd(ui);
            if (now - a->time > AoeActExpires) return;
            ui->zone = (AoeZone)a->count;
            ui->start = ui->at = p;
            ui->began = now;
            ui->held = false;
            if (caught && ui->zone == AoeZoneMenu && AoeListAlive(ui)) {    // stops the list, no tap
                ui->speed = 0;
                ui->from = ui->offset;
                ui->grip = AoeAlong(ui, p);
                ui->trail.count = 0;
                ui->state = AoeUiScrolls;
                return;
            }
            AoeListDrop(g, ui);
            if (ui->pages && ui->zone == AoeZoneMenu && AoeRowsGliding(ui->pages, a->at.x, a->at.y, now, &ui->rows)) {
                AoeUiHoldRows(g, ui, now);
                return;
            }
            ui->state = AoeUiOpen;
            AoeUiQuiet(ui, true);           // a tap or the start of a drag would flash a tooltip
            if (ui->zone == AoeZonePanel) AoeUiTell(g, ui, AoeUiMove, p, 0);        // a button takes one step at a time
            if (ui->zone != AoeZoneMenu) AoeUiPress(g, ui, p);
            else if (!(ui->slider = AoeUiTakeSlider(g, ui, p, now))) ui->start = AoeUiAim(g, ui, p);
            return;
        }
        case AoeActSlide:
            ui->at = p;
            if (ui->state == AoeUiOpen && ui->zone == AoeZoneMenu) AoeUiSlide(g, ui, now);
            if (ui->state == AoeUiScrolls) {
                AoeTrailAdd(&ui->trail, p, now);
                AoeListMove(g, ui, ui->from - (AoeAlong(ui, p) - ui->grip) * ui->unit);
            } else if (ui->state == AoeUiRows) {
                AoeTrailAdd(&ui->trail, p, now);
                AoeRowsMove(ui->pages, ui->from - (AoeRowsAlong(ui, p) - ui->grip) * AoeRowsPer(ui));
            } else if (ui->state == AoeUiSteps) AoeUiStepTo(g, ui);
            else if (ui->state != AoeUiFree) AoeUiTell(g, ui, AoeUiMove, AoeUiSteady(ui, p), 0);
            return;
        case AoeActRelease: case AoeActLetGo:
            if (ui->state == AoeUiOpen && a->kind == AoeActRelease && AoeSkipVideo(g)) AoeUiEnd(ui);
            else if (ui->state == AoeUiOpen && a->kind == AoeActRelease) {
                AoeVec tap = ui->start;
                bool twice = now - ui->tapTime < AoeTwice && AoeUiDistance(tap, ui->tapAt) < AoeTwiceNear * ui->h;
                if (twice) tap = ui->tapAt;
                ui->tapAt = tap;
                ui->tapTime = twice ? 0 : now;
                AoeUiPress(g, ui, tap);
                ui->at = tap;
                ui->lift = true;        // one frame down, so the game can show it
            } else if (ui->state == AoeUiOpen) {
                AoeUiTell(g, ui, AoeUiLeave, p, 0);
                AoeUiEnd(ui);
            } else if (ui->state == AoeUiPressed) {
                ui->at = AoeUiSteady(ui, p);
                if (a->kind == AoeActRelease) { ui->lift = true; return; }
                AoeUiTell(g, ui, AoeUiDrop, p, 0);
                AoeUiEnd(ui);
            } else if (ui->state == AoeUiScrolls) {
                AoeVec v = AoeTrailVelocity(&ui->trail, now);
                ui->speed = a->kind == AoeActRelease ? AoeAlong(ui, v) : 0;
                if (fabs(ui->speed) < 0.08 * ui->h) AoeListDrop(g, ui);
                ui->tick = now;
                AoeUiEnd(ui);
            } else if (ui->state == AoeUiRows) {
                double v = a->kind == AoeActRelease ? AoeRowsAlong(ui, AoeTrailVelocity(&ui->trail, now)) : 0;
                AoeRowsThrow(ui->pages, -v * AoeRowsPer(ui), now);
                AoeUiEnd(ui);
            } else {
                if (ui->state == AoeUiSteps) AoeUiTell(g, ui, AoeUiLeave, p, 0);
                AoeUiEnd(ui);
            }
            return;
        case AoeActHover: if (ui->state == AoeUiFree) { AoeUiQuiet(ui, false); AoeUiTell(g, ui, AoeUiMove, p, 0); } return;
        case AoeActUnhover: if (ui->state == AoeUiFree) AoeUiTell(g, ui, AoeUiLeave, p, 0); return;
        case AoeActGameMenu: {
            void *screen = AoeScreen(g);
            if (screen && !AOE_AT(uint8_t, screen, 0xcd4) && now - a->time < AoeActExpires) g->gameMenu(screen);
            return;
        }
        default: return;
    }
}

// Once per frame of the game, before its interface is laid out.
static inline void AoeUiFrame(const AoeGame *g, AoeUi *ui, const AoeActs *fresh, double now) {
    for (int i = 0; i < fresh->n; i++) AoeActAdd(&ui->todo, fresh->a[i]);
    if (ui->state == AoeUiFree && !ui->todo.n && ui->speed == 0) return;
    void *game = AoeBaseGame(g), *draw = game ? g->drawSystem(game) : NULL;
    if (draw) {
        ui->w = AOE_AT(int32_t, draw, 0x5cc);
        ui->h = AOE_AT(int32_t, draw, 0x5d0);
    }
    if (!draw || ui->w < 1 || ui->h < 1) { ui->todo.n = 0; AoeUiEnd(ui); return; }
    if (fresh->n) g->noteActivity(g->telemetry());

    if (ui->lift) {
        AoeUiTell(g, ui, AoeUiUp, ui->at, 0);
        AoeUiTell(g, ui, AoeUiLeave, ui->at, 0);
        AoeUiEnd(ui);
        return;
    }
    int done = 0;
    while (done < ui->todo.n && !ui->lift) AoeUiAct(g, ui, &ui->todo.a[done++], now);
    memmove(ui->todo.a, ui->todo.a + done, (size_t)(ui->todo.n - done) * sizeof(AoeAct));
    ui->todo.n -= done;

    if ((ui->state == AoeUiOpen || ui->state == AoeUiPressed) && ui->quiet && now - ui->began > AoeRestShows) AoeUiQuiet(ui, false);
    if (ui->state == AoeUiOpen && ui->zone == AoeZoneMenu && !ui->held && now - ui->began > AoeMenuHold) {
        bool fixed, ignored;
        AoePageList rows;
        ui->held = true;
        if (ui->slider || (!AoeListUnder(g, false, &fixed) && !AoeListUnder(g, true, &ignored) &&
            !(AoeRowsUnder(g, ui, ui->start, now, &rows) && ui->start.x < rows.bar * ui->w))) AoeUiPress(g, ui, ui->start);
    }
    if (ui->state == AoeUiFree && ui->speed != 0) {
        double dt = now - ui->tick, k = exp(-dt / AoeListGlide);
        ui->tick = now;
        bool on = AoeListMove(g, ui, ui->offset - ui->speed * AoeListGlide * (1 - k) * ui->unit);
        ui->speed *= k;
        if (!on || fabs(ui->speed) < 0.01 * ui->h) AoeListDrop(g, ui);
    }
}
