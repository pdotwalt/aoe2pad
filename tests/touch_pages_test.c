// Drives the lists of the game's older screens without an iPad. The stand-in screen lays out, draws
// and cuts off its rows as the game's own code does. Compiled and run by test_touch_model.py.
#include "simulator/StandInGame.h"

static char Notes[8000];
static int Failed;
static void standInNote(const char *line) {
    if (Notes[0]) strncat(Notes, " | ", sizeof(Notes) - strlen(Notes) - 1);
    strncat(Notes, line, sizeof(Notes) - strlen(Notes) - 1);
}
static void expect(int line, bool ok, const char *what) {
    if (ok) return;
    Failed++;
    printf("FAIL line %d: %s\n   got: %s\n", line, what, Notes);
}
#define CHECK(c) expect(__LINE__, (c), #c)
static bool near_(double a, double b, double by) { return fabs(a - b) <= by; }

static AoeGame G;
static AoeUi Ui;
static AoeActs UiIn;
static AoePageLists Pages = { .lock = PTHREAD_MUTEX_INITIALIZER };
static AoeRowDraw Rows;
static double Now = 100;

// --- A screen ---

static uint8_t *Page_;
static int pageAspect(void *p) { return AoePageAspectOf(&G, p); }
static float pageScale(void *p) { return (float)AoePageZoomOf(&G, p); }
static AoePageVec preScale(void *p) {
    float zoom = AOE_METHOD(p, 0x58, float, void *)(p);
    return (AoePageVec){ .x = AOE_AT(float, p, 0x168) / 3840 * zoom, .y = AOE_AT(float, p, 0x16c) / 2160 * zoom };
}
static AoePageVec preOffset(void *p) {
    if (AOE_METHOD(p, 0x50, int, void *)(p) == 1) return (AoePageVec){ .x = 0 };
    return (AoePageVec){ .x = -AOE_AT(float, p, 0x2c), .y = -AOE_AT(float, p, 0x30) };
}
static AoePageVec postOffset(void *p) {
    if (AOE_METHOD(p, 0x50, int, void *)(p) == 1) return (AoePageVec){ .x = AOE_AT(float, p, 0x160), .y = AOE_AT(float, p, 0x164) };
    return (AoePageVec){ .x = AOE_AT(float, p, 0x2c) * (AOE_AT(float, p, 0x158) / 3840), .y = AOE_AT(float, p, 0x30) * (AOE_AT(float, p, 0x15c) / 2160) };
}
static double px(double x) { return (x + preOffset(Page_).x) * preScale(Page_).x + postOffset(Page_).x; }
static double py(double y) { return (y + preOffset(Page_).y) * preScale(Page_).y + postOffset(Page_).y; }

static void screen(unsigned methods, bool centred, float w, float h) {
    uint8_t *table = Base + methods + 0x10;
    AOE_AT(void *, table, 0x50) = (void *)pageAspect;
    AOE_AT(void *, table, 0x58) = (void *)pageScale;
    AOE_AT(void *, table, 0x60) = (void *)preScale;
    AOE_AT(void *, table, 0x68) = (void *)postOffset;
    AOE_AT(void *, table, 0x70) = (void *)preOffset;
    if (!Page_) Page_ = block(0x400);
    AOE_AT(void *, Page_, 0) = table;
    AOE_AT(float, Page_, 0x2c) = centred ? 1920 : 0;
    AOE_AT(float, Page_, 0x30) = centred ? 1080 : 0;
    AOE_AT(float, Page_, 0x158) = w;
    AOE_AT(float, Page_, 0x15c) = h;
    float fit = fminf(w / 3840, h / 2160);
    AOE_AT(float, Page_, 0x168) = 3840 * fit;
    AOE_AT(float, Page_, 0x16c) = 2160 * fit;
    AOE_AT(float, Page_, 0x160) = (w - 3840 * fit) / 2;
    AOE_AT(float, Page_, 0x164) = (h - 2160 * fit) / 2;
    AOE_AT(int32_t, Draw, 0x5cc) = (int)w;
    AOE_AT(int32_t, Draw, 0x5d0) = (int)h;
}

// --- Its lists ---

enum { Columns = 3, MaxRows = 400 };
typedef struct { void *methods[8]; int row, column; } Cell;
typedef struct { void *list; int row, column; float x, y, w, h, cx, cy, cw, ch; } Drawn;
static Drawn Drawn_[2000];
static int DrawnCount;

static void cellDraw(void *cell, void *list, const void *look, const float *at, uint32_t z, const float *clip, int selected) {
    Cell *c = cell;
    if (look || z != 23 || selected != (c->row == AOE_AT(int32_t, list, 0x400))) standInNote("BAD CELL");
    Drawn_[DrawnCount++] = (Drawn){ list, c->row, c->column, at[0], at[1], at[2], at[3], clip[0], clip[1], clip[2], clip[3] };
}
static void cellEntry(void *cell, void *list, const void *look, const float *at, uint32_t z, const float *clip, int selected) {
    AoeDrawCell(&Rows, cellDraw, cell, list, look, at, z, clip, selected);
}
static AoePageVec placeOf(void *widget) { return (AoePageVec){ .x = AOE_AT(float, widget, 0x700), .y = AOE_AT(float, widget, 0x704) }; }

static void setFirst(void *list, int row) {
    AOE_AT(int32_t, list, 0x3f8) = row;
    int rows = (int)((AOE_AT(uint8_t *, list, 0x458) - AOE_AT(uint8_t *, list, 0x450)) / 8), most = rows - AOE_AT(int32_t, list, 0x3fc);
    if (AOE_AT(void *, list, 0x380)) AOE_AT(float, AOE_AT(void *, list, 0x380), 0x3d4) = most > 0 ? fminf((float)row / (float)most, 1) : 0;
}
static void drawList(void *list, uint32_t z) {
    float e = AOE_AT(float, list, 0x3e0), space = AOE_AT(float, list, 0x3e4), size = AOE_AT(float, list, 0x3e8);
    float x = placeOf(list).x + AOE_AT(float, list, 0x3c8) + e, top = placeOf(list).y + AOE_AT(float, list, 0x3cc) + e;
    float w = AOE_AT(float, list, 0x3d0) - 2 * e, h = AOE_AT(float, list, 0x3d4) - 2 * e, y = top + space;
    Cell **cells = AOE_AT(Cell **, list, 0x710);
    int rows = (int)((AOE_AT(uint8_t *, list, 0x458) - AOE_AT(uint8_t *, list, 0x450)) / 8);
    for (int i = AOE_AT(int32_t, list, 0x3f8); i < rows; i++) {
        float at[4] = { x, y, 0, size };
        for (int c = 0; c < Columns; c++) {
            at[2] = c == Columns - 1 ? w : 200;
            float clip[4] = { fmaxf(at[0], x), fmaxf(at[1], top) };
            clip[2] = fmaxf(fminf(at[0] + at[2], x + w) - clip[0], 0);
            clip[3] = fmaxf(fminf(at[1] + at[3], top + h) - clip[1], 0);
            Cell *cell = &cells[i][c];
            AOE_METHOD(cell, 0x18, void, void *, void *, const void *, const float *, uint32_t, const float *, int)(
                cell, list, NULL, at, z + 3, clip, i == AOE_AT(int32_t, list, 0x400));
            at[0] += at[2];
        }
        y += size + 2 * space;
        if (y >= top + h) break;
    }
}
static uint8_t *list(void *parent, float x, float y, float w, float h, int rows, float size, float space, bool bar) {
    static void *methods[16];
    static void *cellMethods[8];
    methods[0x58 / 8] = (void *)placeOf;
    cellMethods[0x18 / 8] = (void *)cellEntry;
    uint8_t *l = block(0x800);
    AOE_AT(void *, l, 0) = methods;
    AOE_AT(void *, l, 0xd0) = Page_;
    AOE_AT(void *, l, 0xd8) = parent;
    AOE_AT(float, l, 0x700) = x - 5; AOE_AT(float, l, 0x704) = y - 7;       // the box lies inside the widget
    AOE_AT(float, l, 0x3c8) = 5; AOE_AT(float, l, 0x3cc) = 7;
    AOE_AT(float, l, 0x3d0) = w; AOE_AT(float, l, 0x3d4) = h;
    AOE_AT(float, l, 0x3e0) = 8; AOE_AT(float, l, 0x3e4) = space; AOE_AT(float, l, 0x3e8) = size;
    AOE_AT(int32_t, l, 0x3fc) = (int)(h / (size + 2 * space));
    AOE_AT(int32_t, l, 0x400) = 2;
    AOE_AT(uint8_t *, l, 0x450) = block(8);
    AOE_AT(uint8_t *, l, 0x458) = AOE_AT(uint8_t *, l, 0x450) + 8 * rows;
    Cell **cells = calloc(MaxRows, sizeof(*cells));
    AOE_AT(Cell **, l, 0x710) = cells;
    for (int i = 0; i < rows; i++) {
        cells[i] = calloc(Columns, sizeof(Cell));
        for (int c = 0; c < Columns; c++) { AOE_AT(void *, &cells[i][c], 0) = cellMethods; cells[i][c].row = i; cells[i][c].column = c; }
    }
    if (bar) {
        uint8_t *b = block(0x800);
        AOE_AT(void *, b, 0) = methods;
        AOE_AT(float, b, 0x700) = x + w - 40; AOE_AT(float, b, 0x704) = y;
        AOE_AT(void *, l, 0x380) = b;
    }
    return l;
}
static int firstOf(uint8_t *l) { return AOE_AT(int32_t, l, 0x3f8); }
static float barOf(uint8_t *l) { return AOE_AT(float, AOE_AT(void *, l, 0x380), 0x3d4); }

// Where the list stands, from what was drawn: rows above the upper edge. Checks the picture as well:
// one row below the other without a gap, nothing outside the edges, every column as wide as before.
static double standsAt(int line, uint8_t *l, bool fills) {
    float e = AOE_AT(float, l, 0x3e0), pitch = AOE_AT(float, l, 0x3e8) + 2 * AOE_AT(float, l, 0x3e4);
    float x = placeOf(l).x + AOE_AT(float, l, 0x3c8) + e, top = placeOf(l).y + AOE_AT(float, l, 0x3cc) + e;
    float w = AOE_AT(float, l, 0x3d0) - 2 * e, h = AOE_AT(float, l, 0x3d4) - 2 * e, last = 0;
    double at = -1;
    int row = -1, column = Columns - 1;
    expect(line, e == 8 && !Rows.list, "the list is left as it was");
    for (int i = 0; i < DrawnCount; i++) {
        Drawn *d = &Drawn_[i];
        if (d->list != l) continue;
        if (row < 0) { at = d->row - (d->y - AOE_AT(float, l, 0x3e4) - top) / pitch; row = d->row - 1; }
        expect(line, column == Columns - 1 ? d->row == row + 1 && d->column == 0 : d->row == row && d->column == column + 1, "cells in order");
        row = d->row; column = d->column;
        expect(line, near_(d->x, x + 200 * column, 0.01) && near_(d->w, column == Columns - 1 ? w : 200, 0.01), "columns stay where they are");
        expect(line, near_(d->y, top + AOE_AT(float, l, 0x3e4) + (row - at) * pitch, 0.05) && d->h == AOE_AT(float, l, 0x3e8), "rows follow each other");
        expect(line, d->cx >= x - 0.01 && d->cy >= top - 0.01 && d->cx + d->cw <= x + w + 0.01 && d->cy + d->ch <= top + h + 0.01, "cut off at the edges");
        last = d->y + d->h + 2 * AOE_AT(float, l, 0x3e4);
    }
    if (fills) expect(line, last >= top + h, "rows down to the lower edge");
    return at;
}
#define STANDS(l) standsAt(__LINE__, l, true)

// --- Fingers and frames ---

static uint8_t *Shown[8];
static void frame(void) {
    Now += 1 / 60.0;
    AoeUiFrame(&G, &Ui, &UiIn, Now);
    UiIn.n = 0;
    DrawnCount = 0;
    for (int i = 0; i < 8 && Shown[i]; i++) AoeDrawList(&G, &Pages, &Rows, Shown[i], 20, Now + 0.004);
}
static void frames(int n) { while (n--) frame(); }
static void act(AoeActKind k, double x, double y, int count) {       // on the page
    AoeActAdd(&UiIn, (AoeAct){ k, count, 0, { px(x) / PxW, py(y) / PxH }, Now });
}

static void size(void) {
    screen(0x4a29fe0, true, 3200, 2400);
    CHECK(pageAspect(Page_) == 2 && near_(pageScale(Page_), 4 / 3.0, 1e-4));
    CHECK(near_(px(1920), 1600, 0.01) && near_(py(1080), 1200, 0.01) && near_(px(480), 0, 0.01) && near_(px(3360), 3200, 0.01));
    CHECK(near_(py(0), 0, 0.01) && near_(py(2160), 2400, 0.01));
    screen(0x4a1f940, true, 3200, 2400);            // saved games: wider content
    CHECK(near_(px(1920 - 1650), 0, 0.01) && near_(py(1080), 1200, 0.01) && py(0) > 100);
    screen(0x4a29fe0, false, 3200, 2400);           // the layout is not ours
    CHECK(pageAspect(Page_) == 1 && pageScale(Page_) == 1);
    screen(0x4a29fe0, true, 1920, 1080);
    CHECK(pageAspect(Page_) == 1 && pageScale(Page_) == 1);
    screen(0x4a1d578, true, 3200, 2400);            // not one of ours
    CHECK(pageAspect(Page_) == 1 && pageScale(Page_) == 1);
}

static void lists(void) {
    screen(0x4a21f40, true, 3200, 2400);
    int here, there;
    uint8_t *a = list(&here, 800, 500, 1000, 900, 100, 72, 1, true), *b = list(&here, 1900, 500, 650, 900, 99, 72, 1, false);
    uint8_t *few = list(&there, 2700, 500, 600, 900, 5, 72, 1, false);
    Shown[0] = a; Shown[1] = b; Shown[2] = few;
    double unit = preScale(Page_).y, row = 74 * unit;            // px
    Ui_.panelTakes = 1; Ui_.menuTakes = 0;
    frames(2);
    CHECK(STANDS(a) == 0 && STANDS(b) == 0 && standsAt(__LINE__, few, false) == 0);
    CHECK(Pages.n == 3 && Pages.state == AoeRowsRest);

    // The finger moves, and the list with it, point for point. The row under the finger stays there.
    act(AoeActTouch, 1000, 1200, AoeZoneMenu); frames(2);
    double stood = 0;
    for (int i = 1; i <= 40; i++) {
        act(AoeActSlide, 1000, 1200 - 10 * i, 0);
        frame();
        stood = STANDS(a);
        CHECK(near_(stood * 74, 10 * i - 10, 1.01 / unit) && near_(STANDS(b), stood, 1e-3));
        CHECK(standsAt(__LINE__, few, false) == 0);
    }
    CHECK(stood > 5 && near_(barOf(a), stood / (100 - AOE_AT(int32_t, a, 0x3fc)), 0.001));
    CHECK(!strstr(Notes, "panel down") && strstr(Notes, "panel left alone"));
    CHECK(AOE_AT(int32_t, a, 0x3fc) == 12);
    // It rested before it lifted: goes on to the next whole row and stays there.
    frames(12);
    act(AoeActRelease, 1000, 800, 0); frames(40);
    CHECK(STANDS(a) == 5 && firstOf(a) == 5 && firstOf(b) == 5 && near_(barOf(a), 5 / 88.0, 1e-4));
    frames(80);
    CHECK(Pages.state == AoeRowsRest && STANDS(a) == 5);
    setFirst(a, 9); frames(2);
    CHECK(STANDS(a) == 9);                          // the game may move it again
    setFirst(a, 5);

    // Thrown: goes on as fast as the finger, slows down, ends with a whole row at the edge.
    act(AoeActTouch, 1000, 1300, AoeZoneMenu); frames(2);
    for (int i = 1; i <= 10; i++) { act(AoeActSlide, 1000, 1300 - 40 * i, 0); frame(); }
    act(AoeActRelease, 1000, 900, 0);
    frame();
    double was = STANDS(a), step = 40 / 74.0, before = was;
    frame();
    was = STANDS(a);
    CHECK(near_(was - before, step, 0.35 * step));
    double moved = was - before;
    for (int i = 0; i < 240; i++) {
        frame();
        double is = STANDS(a);
        CHECK(is >= was - 1e-3 && is - was <= moved + 2 / row && near_(STANDS(b), is, 1e-3));
        moved = is - was;
        was = is;
    }
    CHECK(was == floor(was) && was > before + 10 && firstOf(a) == (int)was && firstOf(b) == (int)was);

    // A finger stops it, and that is all it does.
    Notes[0] = 0;
    act(AoeActTouch, 1000, 700, AoeZoneMenu); frames(2);
    for (int i = 1; i <= 10; i++) { act(AoeActSlide, 1000, 700 + 40 * i, 0); frame(); }
    act(AoeActRelease, 1000, 1100, 0); frames(4);
    act(AoeActTouch, 2000, 900, AoeZoneMenu); frame();          // on the list beside it
    was = STANDS(a);
    frames(20);
    CHECK(STANDS(a) == was && was != floor(was));
    act(AoeActRelease, 2000, 900, 0); frames(60);
    CHECK(near_(STANDS(a), was, 0.51) && STANDS(a) == floor(STANDS(a)));
    CHECK(!strstr(Notes, "panel down"));

    // Both ends hold.
    for (int n = 0; n < 6; n++) {
        act(AoeActTouch, 1000, 600, AoeZoneMenu); frames(2);
        for (int i = 1; i <= 8; i++) { act(AoeActSlide, 1000, 600 + 90 * i, 0); frame(); }
        act(AoeActRelease, 1000, 1320, 0); frames(20);
    }
    frames(120);
    CHECK(STANDS(a) == 0 && firstOf(b) == 0);
    for (int n = 0; n < 12; n++) {
        act(AoeActTouch, 1000, 1320, AoeZoneMenu); frames(2);
        for (int i = 1; i <= 8; i++) { act(AoeActSlide, 1000, 1320 - 90 * i, 0); frame(); }
        act(AoeActRelease, 1000, 600, 0); frames(20);
    }
    frames(120);
    CHECK(standsAt(__LINE__, a, false) == 88 && barOf(a) == 1);

    // A new finger before the end of the last one arrived: the list is not held for ever.
    act(AoeActTouch, 1000, 700, AoeZoneMenu); frames(2);
    act(AoeActSlide, 1000, 900, 0); act(AoeActSlide, 1000, 1000, 0); frame();
    act(AoeActTouch, 3300, 100, AoeZoneMenu); frames(200);
    CHECK(Pages.state == AoeRowsRest && STANDS(a) == floor(STANDS(a)));
    act(AoeActLetGo, 3300, 100, 0); frames(2);

    // A tap reaches the row, a resting finger waits, the scroll bar takes the finger for itself.
    Notes[0] = 0;
    act(AoeActTouch, 1000, 900, AoeZoneMenu); frames(40);
    CHECK(!strstr(Notes, "panel down"));
    act(AoeActRelease, 1000, 900, 0); frames(4);
    CHECK(strstr(Notes, "panel down") && strstr(Notes, "panel up"));
    Notes[0] = 0;
    was = STANDS(a);
    act(AoeActTouch, 1770, 900, AoeZoneMenu); frames(2);
    act(AoeActSlide, 1770, 1000, 0); frames(2);
    CHECK(strstr(Notes, "panel down") && !strstr(Notes, "wheel") && STANDS(a) == was);
    act(AoeActRelease, 1770, 1000, 0); frames(4);
    // Where all rows are in sight, there is nothing to move.
    act(AoeActTouch, 2900, 900, AoeZoneMenu); frames(2);
    act(AoeActSlide, 2900, 800, 0); frame();
    CHECK(Ui.state != AoeUiRows);
    act(AoeActRelease, 2900, 800, 0); frames(4);

    // An open drop-down list lies above the others.
    uint8_t *drop = list(&there, 900, 700, 700, 616, 40, 72, 1, true);
    Shown[3] = drop;
    frames(1);
    pthread_mutex_lock(&Pages.lock);
    for (int i = 0; i < Pages.n; i++) if (Pages.list[i].list == drop) Pages.list[i].z = 30;
    pthread_mutex_unlock(&Pages.lock);
    AoePageList found;
    CHECK(AoePageListAt(&Pages, px(1000) / PxW, py(900) / PxH, Now, &found) && found.list == drop);
    CHECK(AoePageListAt(&Pages, px(1000) / PxW, py(600) / PxH, Now, &found) && found.list == a);
    // Not drawn any more: nothing left to take hold of.
    Shown[0] = NULL;
    frames(30);
    CHECK(!AoePageListAt(&Pages, px(1000) / PxW, py(600) / PxH, Now, &found));
    CHECK(!strstr(Notes, "BAD"));
}

int main(void) {
    PxW = 3200; PxH = 2400; Scale = 1;
    buildGame(calloc(1, 0x5b00000));
    G = standInGame();
    G.setFirstRow = setFirst;
    G.drawList = drawList;
    Ui.pages = &Pages;
    size();
    lists();
    if (!Failed) puts("OK");
    return Failed != 0;
}
