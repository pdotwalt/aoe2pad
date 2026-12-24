#pragma once
// A game made of the few values and functions the touch bridge uses, at the places where the real
// one keeps them. It notes what it is told, in points. Used by the unit test and the simulator test.
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include "GameBridgeMenus.h"

static void standInNote(const char *line);      // the test keeps the notes

static uint8_t *App_, *Base, *Game_, *Player, *View_, *Screen_, *Prefs, *Program, *Settings, *SettingNode, *Areas, *Draw;
static uint8_t *MUnit, *MVillager, *MHouse, *Knight, *Villager, *House;
static double Scale = 1, PxW, PxH;
enum { UnitX = 700, UnitY = 420, HouseX = 1000, HouseY = 420 };     // points

static void note(const char *f, ...) {
    char line[200];
    va_list a;
    va_start(a, f);
    vsnprintf(line, sizeof(line), f, a);
    va_end(a);
    standInNote(line);
}
static int pt(double px) { return (int)lrint(px / Scale); }

// --- Map ---

static uint64_t gUpdate(void *v) { (void)v; return 0; }
static float gActualZoom(void *g) { return AOE_AT(float, g, 0xaa8) * 2; }
static float gOut(int x) { (void)x; return 0.75f; }
static float gIn(int x) { (void)x; return 1.25f; }
static void gSetZoom(void *g, float z, int now, uint64_t us) { (void)now; (void)us; AOE_AT(float, g, 0xaa8) = z; }
static void gSetLoc(void *p, float x, float y, int f) {
    (void)f;
    AOE_AT(float, p, 0x210) = fminf(fmaxf(x, 0), 119.5f);
    AOE_AT(float, p, 0x214) = fminf(fmaxf(y, 0), 119.5f);
}
static void gSetMode(void *g, int m, int s) { (void)s; AOE_AT(int32_t, g, 0xa88) = m; note("mode %d", m); }
static void choose(uint8_t *unit) {
    AOE_AT(void *, Player, 0x290) = unit;
    AOE_AT(int32_t, Player, 0x474) = unit ? 1 : 0;
}
static void gUnselect(void *p, int all) { (void)p; (void)all; choose(NULL); }
static void gPanel(void *v, void *o) { (void)v; (void)o; }
static int gYes(void *g) { (void)g; return 1; }
static int gCan(void) { return 1; }
static int Active;
static void *gTelemetry(void) { return &Active; }
static void gActive(void *t) { ++*(int *)t; }

static uint8_t *objectAt(double x, double y) {
    x /= Scale; y /= Scale;
    if (hypot(x - UnitX, y - UnitY) < 20) return Knight;
    if (hypot(x - HouseX, y - HouseY) < 30) return House;
    return NULL;
}
static int gPick(void *v, int what, int filter, void *cursor, void *info, void *skip, int a, int b, void *c) {
    (void)v; (void)filter; (void)skip; (void)a; (void)b; (void)c;
    void *o = objectAt(AOE_AT(int32_t, cursor, 0), AOE_AT(int32_t, cursor, 4));
    AOE_AT(void *, info, 0x10) = o;
    return o ? 2 : (what & 1);
}
static int gStartBox(void *v, int action, void *cursor, int mods) {
    AoeCursor *c = cursor;
    AOE_AT(int32_t, v, 0x218) = action;
    AOE_AT(int32_t, v, 0x21c) = c->x;
    AOE_AT(int32_t, v, 0x220) = c->y;
    note("box from %d,%d%s", pt(c->x), pt(c->y), mods ? " shift" : "");
    return 0;
}
// As in the game: one corner is where the hand came down (0x34), the other follows the moves (0x21c).
static void gEndBox(void *v) {
    int x = AOE_AT(int32_t, v, 0x34), y = AOE_AT(int32_t, v, 0x38), x2 = AOE_AT(int32_t, v, 0x21c), y2 = AOE_AT(int32_t, v, 0x220);
    if (AOE_AT(int32_t, v, 0x218) != 2) note("box dropped");
    else if (abs(x2 - x) <= 1 && abs(y2 - y) < 2) note("box of no size");
    else note("box %d,%d to %d,%d", pt(x), pt(y), pt(x2), pt(y2));
    AOE_AT(int32_t, v, 0x218) = 0;
}
static int gLeftMove(void *v, void *event) {
    AoeEvent *e = event;
    AOE_AT(int32_t, v, 0x21c) = e->x;
    AOE_AT(int32_t, v, 0x220) = e->y;
    return 1;
}
static int gLeftUp(void *v, void *event) {
    AoeEvent *e = event;
    if (AOE_AT(int32_t, v, 0x218)) { gEndBox(v); return 1; }
    uint8_t *o = objectAt(e->x, e->y);
    const char *shift = e->modifiers ? " shift" : "";
    if (AOE_AT(int32_t, SettingNode, 0x14) == 0 && AOE_AT(int32_t, Player, 0x474) && !o) {
        note("move to %d,%d%s", pt(e->x), pt(e->y), shift);
        return 1;
    }
    choose(o);
    note("%s", o ? "select" : "deselect");
    return 1;
}
static int gDouble(void *v, void *event) {
    (void)v;
    AoeEvent *e = event;
    if (objectAt(e->x, e->y) != Knight) return 0;
    note("select all of that kind");
    return 1;
}
static void gToView(void *out, const void *in) { *(AoeCursor *)out = *(const AoeCursor *)in; ((AoeCursor *)out)->kind = 2; }
static int gOrder(void *v, void *cursor, int queue, int ctrl, int show, int what, int alt) {
    (void)v; (void)ctrl; (void)show; (void)alt;
    AoeCursor *c = cursor;
    note("%s to %d,%d%s", c->kind == 2 && what == -1 ? "order" : "BAD ORDER", pt(c->x), pt(c->y), queue ? " shift" : "");
    return 1;
}
// The view's own press, move and lift
static int gHand(void *v, void *event, const char *what) {
    (void)v;
    AoeEvent *e = event;
    note("%s %d,%d%s", what, pt(e->x), pt(e->y), e->type == AoeLeftButton ? "" : " BAD BUTTON");
    return 1;
}
static int gHandDown(void *v, void *e) { return gHand(v, e, "set down"); }
static int gHandMove(void *v, void *e) { return gHand(v, e, "drag"); }
static int gHandUp(void *v, void *e) { return gHand(v, e, AOE_AT(int32_t, Game_, 0xa88) < 100 ? "built" : "target"); }

// Whether the game takes the pointer for being inside its window: only then it draws what lies under it.
static bool pointed(void) { return AOE_AT(uint8_t, App_, 0x95) != 0; }

// --- Commands ---

static void gAttackMove(void *s) { (void)s; note("attack move"); AOE_AT(int32_t, Game_, 0xa88) = 137; }
static void gPatrol(void *s) { (void)s; note("patrol"); }
static void gGarrison(void *s) { (void)s; note("garrison"); }
static void gStop(void *s, const void *none) { (void)s; note(none && !*(void *const *)none ? "stop" : "BAD STOP"); }
static int gTurn(void *s, int on) { (void)s; note("turn %d", on); return 1; }
static void gIdle(void *s, int center) { (void)s; note("idle %d", center); }
static void gAllIdle(void *s) { (void)s; note("all idle"); }
static void gArmy(void *s) { (void)s; note("visible army"); }
static void gWholeArmy(void *s) { (void)s; note("whole army"); }
static void *gFind(void *p, int16_t type, void *after, int a, int b, int c) {
    (void)p; (void)after; (void)a; (void)b; (void)c;
    return type == 71 ? House : NULL;       // the town center of the second age
}
static void gGoTo(void *s, void *p, int type, int which) { (void)s; note("go to %d %d%s", type, which, p == Player ? "" : " BAD PLAYER"); }
static void gAllOf(void *s, int type, bool *found, int add) { (void)s; (void)add; *found = true; note("all of %d", type); }
static int gGroup(void *s, int which) { (void)s; note(which >= 0x13 ? "group %d" : "make group %d", which >= 0x13 ? which - 0x13 : which + 1); return 1; }
static void gMenu(void *s) { (void)s; note("game menu"); }

// --- Panels and menus ---

// Menu, in points: a list of 2000 at 100..400 x 200..600 with a scroll bar at 380..400, a list that
// counts in entries at 450..600 x 200..600, a list to the side at 100..400 x 650..750 that is drawn
// at twice its size, a slider at 700..1000 x 300..340, buttons everywhere else.
// Like the real controls, they ask whether the button is down before they take a press.
static struct { double x, y; bool pressed, armed, panelPressed; int panelTakes, menuTakes; } Ui_;
static uint8_t *List_, *Entries_, *Side_, *Bar_, *Slider_, *Leaf_[4], *Button_, *Behind_;
static int ListType, RangeType, ButtonType, EntryType, TextType;
static int32_t Counts[3][2];

static int gTakes(void *g, int menus) { (void)g; return menus ? Ui_.menuTakes : Ui_.panelTakes; }
static void *gPanels(void) { return &Ui_; }
static int Players;             // in the list of scores
static void *gActivePanel(void *p, const char *name) {
    static uint8_t panel[0x400], back[0x100];
    (void)p;
    AOE_AT(void *, panel, 0x238) = back;
    AOE_AT(float, back, 0x44) = 50 + 48 * Players;
    return strcmp(name, "ScorePanel") ? NULL : panel;
}
static void *gDraw(void *g) { (void)g; return Draw; }
static void gPanelInput(void *p, const AoeWidgetInput *in) {
    (void)p;
    if (in->w != (float)PxW || in->h != (float)PxH) note("BAD PANEL SIZE");
    if (in->wheel) note("panel wheel %+d", in->wheel);
    else if (Ui_.panelPressed && in->y < 0) note("panel dropped");
    else if (in->left != Ui_.panelPressed) note("panel %s %d,%d%s", in->left ? "down" : "up", pt(in->x), pt(in->y), in->shift ? " shift" : "");
    else if (in->x < 0 || in->y < 0) note("panel left alone");
    else note("panel at %d,%d", pt(in->x), pt(in->y));
    Ui_.panelPressed = in->left;
}
static void *gWindows(void) { return &Ui_; }
static int gKey(int key) { (void)key; return 0; }       // no mouse and no keyboard
static bool buttonDown(void) {
    int (*asked)(int) = AOE_AT(void *, Base, AoeAtKeyQuery);
    return ((asked ? asked : gKey)(1) >> 15) & 1;
}
static int gPoint(void *w, int x, int y) {
    (void)w;
    bool moved = Ui_.x != x / Scale || Ui_.y != y / Scale;
    Ui_.x = x / Scale; Ui_.y = y / Scale;
    if (Ui_.pressed && moved) note("menu drag %d,%d%s", pt(x), pt(y), buttonDown() ? "" : " UNSEEN");
    return 1;
}
static int gPress(void *w, int button, int x, int y, bool touch, void *m) {
    (void)w; (void)m;
    note("menu down %d,%d%s", pt(x), pt(y), button || touch ? " BAD BUTTON" : "");
    Ui_.pressed = true;
    Ui_.armed = buttonDown();
    return 1;
}
static int gRelease(void *w, int button, int x, int y, void *m) {
    (void)w; (void)m;
    note("menu up %d,%d%s", pt(x), pt(y), button ? " BAD BUTTON" : !Ui_.armed ? " WITHOUT A CLICK" : buttonDown() ? " STILL DOWN" : "");
    Ui_.pressed = false;
    return 1;
}
static int gWheel(void *w, int delta, int x, int y) { (void)w; (void)x; (void)y; note("menu wheel %+d", delta); return 1; }
static int gLeave(void *w) { (void)w; Ui_.x = Ui_.y = -1; note("menu left alone"); return 1; }
static int gDrop(void *w) { (void)w; Ui_.pressed = false; note("menu press dropped"); return 1; }

static void *elementOf(void *input) { return (uint8_t *)input - 0x98; }
static int isA(void *e, void *type) { return AOE_AT(int, e, 0x300) == (type == &ListType ? 1 : type == &RangeType ? 2 : type == &ButtonType ? 3 : -1); }
static void *gUnder(void *pointer) {
    (void)pointer;
    double x = Ui_.x, y = Ui_.y;
    uint8_t *e = x >= 380 && x < 400 && y >= 200 && y < 600 ? Bar_ : x >= 100 && x < 400 && y >= 200 && y < 600 ? Leaf_[0] :
                 x >= 450 && x < 600 && y >= 200 && y < 600 ? Leaf_[1] : x >= 100 && x < 400 && y >= 650 && y < 750 ? Leaf_[2] :
                 x >= 700 && x < 1000 && y >= 300 && y < 340 ? Slider_ :
                 x >= 1100 && x < 1150 && y >= 500 && y < 530 ? Button_ : x < 0 ? NULL : Leaf_[3];
    return e ? e + 0x98 : NULL;
}
static AoePointF gPointIn(void *pointer, void *input) {
    (void)pointer;
    double k = elementOf(input) == Side_ ? 0.5 : 1;         // inside, lengths do not count the render scale
    return (AoePointF){ (float)((Ui_.x - 100) * k), (float)((Ui_.y - 200) * k) };
}
static void *gVisual(void *e) { return e; }
static void *gParent(void *e) { return AOE_AT(void *, e, 0x308); }
static void *gListType(void) { return &ListType; }
static void *gRangeType(void) { return &RangeType; }
static void *gButtonType(void) { return &ButtonType; }
static void *gEntryType(void) { return &EntryType; }
static void *gTextType(void) { return &TextType; }
static void gScrollTo(void *list, int what, float to, void *none) {
    if (none || what != (list == Side_ ? 9 : 10)) note("BAD SCROLL");
    AOE_AT(float, list, what == 9 ? 0x1d4 : 0x1e0) = to;
}
static void gFree(void *counts, size_t size) { (void)counts; note("freed %d", (int)size); }

static int skipped(void *p, void *event) { (void)p; note(AOE_AT(int32_t, event, 0) == 3 ? "video skipped" : "BAD KEY"); return 1; }

// --- Building it ---

static uint8_t *block(size_t n) { return calloc(1, n); }

static uint8_t *element(int kind /* 0 plain, 1 list, 2 slider or scroll bar, 3 button */, void *parent, int32_t *counts) {
    static void *methods[8], *input[1];
    methods[7] = (void *)isA;
    input[0] = (void *)elementOf;
    uint8_t *e = block(0x400);
    AOE_AT(void *, e, 0) = methods;
    AOE_AT(void *, e, 0x98) = input;
    AOE_AT(void *, e, 0x10) = counts;
    AOE_AT(int, e, 0x300) = kind;
    AOE_AT(void *, e, 0x308) = parent;
    return e;
}
static void sizes(uint8_t *list, float w, float h, float extentW, float extentH, float viewW, float viewH) {
    AOE_AT(float, list, 0xf4) = w; AOE_AT(float, list, 0xf8) = h;
    AOE_AT(float, list, 0x1d0) = extentW; AOE_AT(float, list, 0x1dc) = extentH;
    AOE_AT(float, list, 0x1d8) = viewW; AOE_AT(float, list, 0x1e4) = viewH;
}

static void buildGame(uint8_t *memory) {        // memory: 0x5b00000 zeroed bytes
    Base = memory;
    uint8_t **all[] = { &App_, &Game_, &Player, &Screen_, &Prefs, &Program, &Settings, &SettingNode, &Areas, &Draw,
                        &MUnit, &MVillager, &MHouse, &Knight, &Villager, &House };
    for (size_t i = 0; i < sizeof(all) / sizeof(*all); i++) *all[i] = block(0x2000);
    View_ = block(0x14000);
    static void *viewMethods[64];
    viewMethods[0x88 / 8] = (void *)gHandDown;
    viewMethods[0x90 / 8] = (void *)gHandMove;
    viewMethods[0x98 / 8] = (void *)gHandUp;
    AOE_AT(void *, View_, 0) = viewMethods;
    AOE_AT(void *, Base, AoeAtBaseGame) = Game_;
    AOE_AT(void *, Base, AoeAtApplication) = App_;
    AOE_AT(void *, Base, AoeAtScreen) = Screen_;
    AOE_AT(void *, Base, AoeAtSettings) = Settings;
    AOE_AT(void *, Base, AoeAtInterface) = Base;
    AOE_AT(void *, Base, AoeAtMovie + 0x30) = (void *)skipped;
    AOE_AT(void *, Settings, 0x40) = SettingNode;
    AOE_AT(float, Base, AoeAtPanelScale) = 1;
    AOE_AT(int32_t, SettingNode, 0x10) = 3;
    AOE_AT(int32_t, SettingNode, 0x14) = 1;
    AOE_AT(int32_t, Draw, 0x5cc) = (int)PxW;
    AOE_AT(int32_t, Draw, 0x5d0) = (int)PxH;
    AOE_AT(void *, Game_, 0x388) = Prefs;
    AOE_AT(uint8_t, Prefs, 0x381) = 1;
    AOE_AT(void *, Game_, 0x500) = Program;
    AOE_AT(int32_t, Program, 8) = 1;
    AOE_AT(float, Game_, 0xaa8) = 1;
    AOE_AT(float, Game_, 0xaac) = 1;
    AOE_AT(float, Game_, 0xab0) = 96;
    AOE_AT(void *, Screen_, 0xa48) = View_;
    AOE_AT(void *, View_, 0x158) = Player;
    AOE_AT(int32_t, View_, 0x198) = (int)PxW;
    AOE_AT(int32_t, View_, 0x19c) = (int)PxH;
    AOE_AT(float, Player, 0x210) = AOE_AT(float, Player, 0x214) = 60;
    // Panels: a bar on top and one at the bottom.
    int32_t top[4] = { 0, 0, (int)PxW, (int)(PxH * 0.05) }, low[4] = { 0, (int)(PxH * 0.8), (int)PxW, (int)PxH };
    memcpy(Areas + 0x28, top, 16);
    AOE_AT(void *, Areas, 0) = Areas + 0x100;
    memcpy(Areas + 0x128, low, 16);
    AOE_AT(void *, Screen_, 0xd20) = Areas;
    uint8_t *m[] = { MUnit, MVillager, MHouse }, *o[] = { Knight, Villager, House };
    for (int i = 0; i < 3; i++) {
        AOE_AT(uint8_t, m[i], 8) = i == 2 ? 0x50 : 0x46;
        AOE_AT(uint16_t, m[i], 0x20) = i == 1 ? 4 : 12;
        AOE_AT(int16_t, m[i], 0x4a) = 100;
        AOE_AT(void *, o[i], 0x10) = m[i];
        AOE_AT(void *, o[i], 0x20) = Player;
        AOE_AT(uint8_t, o[i], 0x164) = 2;
        AOE_AT(float, o[i], 0x118) = 100;
    }
    for (int i = 0; i < 3; i++) { Counts[i][0] = 1; Counts[i][1] = 1; }
    List_ = element(1, NULL, Counts[0]);
    Entries_ = element(1, NULL, Counts[1]);
    Side_ = element(1, List_, Counts[2]);       // inside a list that scrolls the other way
    sizes(List_, 300, 400, 300, 2000, 300, 390);
    sizes(Entries_, 150, 400, 150, 50, 150, 10);
    sizes(Side_, 150, 50, 900, 50, 150, 50);
    Bar_ = element(2, List_, NULL);
    Slider_ = element(2, NULL, NULL);
    Leaf_[0] = element(0, List_, NULL);
    Leaf_[1] = element(0, Entries_, NULL);
    Leaf_[2] = element(0, Side_, NULL);
    Button_ = element(0, element(3, NULL, NULL), NULL);         // its text
    sizes(AOE_AT(void *, Button_, 0x308), 50, 30, 0, 0, 0, 0);
    Behind_ = element(3, NULL, NULL);           // invisible, as large as the screen
    sizes(Behind_, 3840, 2160, 0, 0, 0, 0);
    Leaf_[3] = element(0, Behind_, NULL);
    Ui_.panelTakes = Ui_.menuTakes = 1;
}

static AoeGame standInGame(void) {
    return (AoeGame){
        .base = Base, .update = gUpdate, .leftUp = gLeftUp, .leftMove = gLeftMove, .doubleClick = gDouble, .startBox = gStartBox,
        .endBox = gEndBox, .toView = gToView, .order = gOrder, .pick = gPick, .selectionChanged = gPanel, .running = gYes,
        .canCommand = gCan, .setMode = gSetMode, .setZoom = gSetZoom, .actualZoom = gActualZoom, .zoomOut = gOut, .zoomIn = gIn,
        .drawSystem = gDraw, .telemetry = gTelemetry, .noteActivity = gActive, .setViewLoc = gSetLoc, .unselectAll = gUnselect,
        .findObject = gFind, .attackMove = gAttackMove, .patrol = gPatrol, .garrison = gGarrison, .stop = gStop, .turnGate = gTurn,
        .nextIdle = gIdle, .allIdle = gAllIdle, .visibleArmy = gArmy, .wholeArmy = gWholeArmy, .goToBuilding = gGoTo,
        .allBuildings = gAllOf, .groupKey = gGroup, .gameMenu = gMenu, .takesInput = gTakes, .panels = gPanels, .activePanel = gActivePanel,
        .panelInput = gPanelInput, .windows = gWindows, .pointAt = gPoint, .press = gPress, .release = gRelease, .wheel = gWheel,
        .leave = gLeave, .dropPress = gDrop, .pointer = gWindows, .under = gUnder, .pointIn = gPointIn, .visualOf = gVisual,
        .parentOf = gParent, .listType = gListType, .rangeType = gRangeType, .buttonType = gButtonType, .entryType = gEntryType, .textType = gTextType,
         .scrollTo = gScrollTo, .freeCounts = gFree, .keyState = gKey,
    };
}
