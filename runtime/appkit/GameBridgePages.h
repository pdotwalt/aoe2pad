#pragma once
// Touch for the game's older screens (GamePages.h): setting up a match, choosing a map, saved games.
//
// Such a screen is enlarged until its content fills an iPad. Its lists only know whole rows; here they
// follow the finger and glide on like any list on iPad, and so does the tech tree, which a mouse moves
// by its scroll bar only. Sliders and text fields tell where they are. The game draws these screens and handles their
// input on a thread of their own, so the functions below fall into two groups: those that stand in for
// the game's own ones in its method tables run on that thread, the others on the game's. What both
// need is in AoePageLists, behind its lock.
#include <pthread.h>
#include "GameBridgeCore.h"
#include "GamePages.h"

enum {
    AoeAtPageAspect = 0x60, AoeAtPageScale = 0x68,          // entries of a screen's method table
    AoeAtListDraw = 0x49d10e8,
    AoeFnPageAspect = 0x171a0, AoeFnPageScale = 0xb70080,
    AoeFnListDraw = 0x2ab41f4, AoeFnCellDraw = 0x2ab5518, AoeFnCellWidget = 0x2aa8aac, AoeFnCellIcons = 0x2aa9c64,
    AoeAtCellWidget = 0x49d0e38, AoeAtCellIcons = 0x49d0f08,
    AoeAtSliderDraw = 0x49d2a78, AoeFnSliderDraw = 0x2adeae4,
    AoeAtFieldUpdate = 0x49d39b0, AoeFnFieldUpdate = 0x2af4ea8,
    AoeAtTreeUpdate = 0x4a2a340, AoeFnTreeUpdate = 0x37f497c,
    AoeAtOptions = 0x4a26bb8,                               // method table of the options
};
static const uint32_t AoeAtCellDraw[] = { 0x49d1150, 0x49d1208, 0x49d12d8, 0x49d13c0, 0x49d14a8, 0x49d1578, 0x4a173b0 };

static const double AoeRowGlide = 0.5;      // s; time constant of a thrown list, as on iPad
static const double AoeRowSettle = 0.07;    // s; the same for the last bit to a whole row
static const double AoePageGone = 0.25;     // s; a list not drawn for so long is not on screen any more
static const double AoeSliderNear = 0.022;  // of the screen height; so far beside a slider still takes hold of it

// --- Size of a screen, on its own thread ---

// Only screens whose layout has its origin in the middle, see MenuLayouts.h.
static inline const AoeGamePage *AoeGamePageOf(const AoeGame *g, void *page) {
    uint8_t *methods = AOE_AT(uint8_t *, page, 0);
    for (int i = 0; i < AoeGamePageCount; i++)
        if (AoeGamePages[i].methods && methods == g->base + AoeGamePages[i].methods + 0x10) return &AoeGamePages[i];
    return NULL;
}
static inline double AoePageZoomOf(const AoeGame *g, void *page) {
    if (AOE_AT(float, page, 0x2c) != 1920 || AOE_AT(float, page, 0x30) != 1080) return 1;
    float w = AOE_AT(float, page, 0x158), h = AOE_AT(float, page, 0x15c);
    if (!(w > 0) || !(h > 0)) return 1;
    const AoeGamePage *p = AoeGamePageOf(g, page);
    if (p) return AoePageZoom(p->reach, 3840.0 * h / w);
    for (int i = 0; i < AoeGameDialogCount; i++)
        if (AOE_AT(uint8_t *, page, 0) == g->base + AoeGameDialogs[i].methods + 0x10) return AoeDialogZoom(&AoeGameDialogs[i], 3840.0 * h / w);
    return 1;
}
// A screen marks the button the arrow keys start from with a white frame as soon as it opens, which says
// nothing to a finger. Fields and lists keep their mark: it tells where letters go.
static inline void AoeDropMark(const AoeGame *g, void *page) {
    static const unsigned kinds[] = { 0x49cfe68, 0x49d0460, 0x49d08d0 };       // button, check box, drop-down
    void *marked = AOE_AT(void *, page, 0xc8);
    for (int i = 0; marked && i < 3; i++)
        if (AOE_AT(uint8_t *, marked, 0) == g->base + kinds[i] + 0x10) { g->stopFocus(page); return; }
}
// 1: a 16:9 picture in the middle of the screen; 2: the whole screen, from the page's origin on.
static inline int AoePageAspectOf(const AoeGame *g, void *page) { return AoePageZoomOf(g, page) > 1 ? 2 : 1; }

// --- Lists ---

typedef struct {
    void *list, *parent;    // to tell them apart; never followed on the game's thread
    double x, y, w, h;      // 0..1 of the screen, as the next two
    double bar, pitch;      // left edge of the scroll bar, 1 without one; height of a row
    int rows, shown, first;
    uint32_t z;
    double seen;
    bool across;            // the tech tree: moves to the side, and `pitch` is a width
} AoePageList;

typedef struct { void *slider; double x, y, w, knob, seen; } AoePageSlider;     // y of its line, x and w of the way of its knob
typedef struct { void *field; double x, y, w, h, seen; bool waits; } AoePageField;     // waits: for a tap before the keyboard comes

typedef enum { AoeRowsRest, AoeRowsHeld, AoeRowsGlide } AoeRowState;
enum { AoeMaxPageLists = 48, AoeMaxPageSliders = 32, AoeTreeRows = 10000 };
typedef struct {
    pthread_mutex_t lock;
    AoePageList list[AoeMaxPageLists];
    int n;
    // The one that moves, with those beside it: a choice of maps is six lists next to each other.
    AoeRowState state;
    AoePageList moving;
    double from, to, since, tau;    // in rows; at `to` while held
    int still;                      // times a list was drawn at `to` since
    AoePageSlider slider[AoeMaxPageSliders];
    int sliders;
    AoePageField field;             // the one that is written in
    bool edge;                      // the last touch was at the left or right edge, where a mouse moves the tech tree
} AoePageLists;

static inline int AoeLastRow(const AoePageList *l) { return l->rows > l->shown ? l->rows - l->shown : 0; }
static inline double AoeRowIn(const AoePageList *l, double row) { return fmin(fmax(row, 0), AoeLastRow(l)); }
static inline bool AoeMovesWith(const AoePageList *a, const AoePageList *b) {
    return a->parent == b->parent && fabs(a->pitch - b->pitch) < 1e-6 && fabs(a->y - b->y) < 1e-6 && fabs(a->h - b->h) < 1e-6;
}
static inline double AoeRowNow(const AoePageLists *p, double now) {
    return p->state == AoeRowsGlide ? p->to + (p->from - p->to) * exp(-(now - p->since) / p->tau) : p->to;
}

// On the game's thread: the list under a point, the topmost if there are several. Nothing lies above the
// tech tree, but lists of the match are still drawn behind it.
static inline bool AoePageListAt(AoePageLists *p, double x, double y, double now, AoePageList *found) {
    bool any = false;
    pthread_mutex_lock(&p->lock);
    for (int i = 0; i < p->n; i++) {
        const AoePageList *l = &p->list[i];
        if (now - l->seen > AoePageGone || !AoeLastRow(l)) continue;
        if (any && (found->across || (!l->across && l->z < found->z))) continue;
        if (x < l->x || y < l->y || x >= l->x + l->w || y >= l->y + l->h) continue;
        *found = *l;
        any = true;
    }
    pthread_mutex_unlock(&p->lock);
    return any;
}

// The slider a finger means, `wide` being the width of the screen in heights.
static inline bool AoePageSliderAt(AoePageLists *p, double x, double y, double wide, double now, AoePageSlider *found) {
    double best = AoeSliderNear;
    pthread_mutex_lock(&p->lock);
    for (int i = 0; i < p->sliders; i++) {
        const AoePageSlider *s = &p->slider[i];
        double beside = fmax(s->x - x, x - s->x - s->w) * wide, off = fmax(fabs(y - s->y), beside);
        if (now - s->seen > AoePageGone || off > best) continue;
        best = off;
        *found = *s;
    }
    pthread_mutex_unlock(&p->lock);
    return best < AoeSliderNear;
}

static inline bool AoePageFieldNow(AoePageLists *p, double now, AoePageField *found) {
    pthread_mutex_lock(&p->lock);
    *found = p->field;
    pthread_mutex_unlock(&p->lock);
    return found->field && now - found->seen < AoePageGone;
}

// The finger takes hold of the list. Returns the row at its upper edge.
static inline double AoeRowsTake(AoePageLists *p, const AoePageList *l, double now) {
    pthread_mutex_lock(&p->lock);
    double row = p->state != AoeRowsRest && AoeMovesWith(&p->moving, l) ? AoeRowNow(p, now) : l->first;
    p->state = AoeRowsHeld;
    p->still = 0;
    p->moving = *l;
    p->to = row = AoeRowIn(l, row);
    pthread_mutex_unlock(&p->lock);
    return row;
}

static inline void AoeRowsMove(AoePageLists *p, double row) {
    pthread_mutex_lock(&p->lock);
    if (p->state == AoeRowsHeld) p->to = AoeRowIn(&p->moving, row);
    pthread_mutex_unlock(&p->lock);
}

// Lets go at `speed` rows/s. The list comes to rest with a whole row at its upper edge.
static inline void AoeRowsThrow(AoePageLists *p, double speed, double now) {
    pthread_mutex_lock(&p->lock);
    if (p->state == AoeRowsHeld) {
        bool thrown = fabs(speed) * p->moving.pitch > 0.08;     // of the screen height per second
        p->from = p->to;
        p->to = round(AoeRowIn(&p->moving, thrown ? p->from + speed * AoeRowGlide : p->from));
        // As fast at first as the finger was
        double same = thrown && (p->to - p->from) * speed > 0 ? (p->to - p->from) / speed : AoeRowSettle;
        p->tau = fmin(fmax(same, AoeRowSettle), 1.5 * AoeRowGlide);
        p->since = now;
        p->state = AoeRowsGlide;
    }
    pthread_mutex_unlock(&p->lock);
}

// Whether a list glides under this point, which a finger then only stops.
static inline bool AoeRowsGliding(AoePageLists *p, double x, double y, double now, AoePageList *found) {
    pthread_mutex_lock(&p->lock);
    bool glides = p->state == AoeRowsGlide && fabs(AoeRowNow(p, now) - p->to) * p->moving.pitch > 0.004;
    pthread_mutex_unlock(&p->lock);
    return glides && AoePageListAt(p, x, y, now, found) && AoeMovesWith(found, &p->moving);
}

// --- Drawing a list, on the screens' thread ---

// The game hands these back through a pointer, which C does for anything this large.
typedef struct { float x, y, rest[6]; } AoePageVec;
static inline AoePageVec AoePageAsk(void *object, size_t entry) { return AOE_METHOD(object, entry, AoePageVec, void *)(object); }

typedef struct { void *list; float extra, shift, x, y, w, h; } AoeRowDraw;      // a list between two rows
typedef enum { AoeCellPlain, AoeCellWidget, AoeCellIcons } AoeCellKind;
typedef void (*AoeCellDraw)(void *cell, void *list, const void *look, const float *at, uint32_t z, const float *clip, int selected);

// From units of a page to 0..1 of the screen: p * scale + from
typedef struct { double sx, sy, x, y; } AoePagePlace;
static inline AoePagePlace AoePlaceOf(void *page) {
    AoePageVec pre = AoePageAsk(page, 0x70), scale = AoePageAsk(page, 0x60), post = AoePageAsk(page, 0x68);
    double w = AOE_AT(float, page, 0x158), h = AOE_AT(float, page, 0x15c);
    return (AoePagePlace){ scale.x / w, scale.y / h, (pre.x * scale.x + post.x) / w, (pre.y * scale.y + post.y) / h };
}
static inline bool AoePageOnScreen(void *page) {
    return page && AOE_AT(float, page, 0x158) > 0 && AOE_AT(float, page, 0x15c) > 0 && __atomic_load_n(&AOE_AT(int32_t, page, 0x108), __ATOMIC_ACQUIRE) == 5;
}
static inline uint64_t AoeFlagsOf(void *widget) { return __atomic_load_n(&AOE_AT(uint64_t, widget, 0x2e0), __ATOMIC_ACQUIRE); }

static inline AoePageList AoeReadList(void *list, void *page, uint32_t z, double now) {
    AoePagePlace to = AoePlaceOf(page);
    AoePageVec at = AoePageAsk(list, 0x58);
    AoePageList l = { .list = list, .parent = AOE_AT(void *, list, 0xd8), .bar = 1, .z = z, .seen = now };
    l.x = (at.x + AOE_AT(float, list, 0x3c8)) * to.sx + to.x;
    l.y = (at.y + AOE_AT(float, list, 0x3cc)) * to.sy + to.y;
    l.w = AOE_AT(float, list, 0x3d0) * to.sx;
    l.h = AOE_AT(float, list, 0x3d4) * to.sy;
    l.pitch = (AOE_AT(float, list, 0x3e8) + 2 * AOE_AT(float, list, 0x3e4)) * to.sy;
    l.rows = (int)((AOE_AT(uint8_t *, list, 0x458) - AOE_AT(uint8_t *, list, 0x450)) / 8);
    l.shown = AOE_AT(int32_t, list, 0x3fc);
    l.first = AOE_AT(int32_t, list, 0x3f8);
    void *bar = AOE_AT(void *, list, 0x380);
    if (bar && !(AoeFlagsOf(bar) & 0xc)) l.bar = AoePageAsk(bar, 0x58).x * to.sx + to.x;
    return l;
}

// Remembers what was drawn last under this address, in place of what was not drawn for longest when all are taken.
#define AOE_REMEMBER(all, n, most, key, one) do { \
        int i_ = 0, old_ = 0; \
        for (; i_ < (n) && (all)[i_].key != (one).key; i_++) if ((all)[i_].seen < (all)[old_].seen) old_ = i_; \
        if (i_ == (n)) { if ((n) < (most)) (n)++; else i_ = old_; } \
        (all)[i_] = (one); \
    } while (0)

// The options build their drop-down lists themselves, with rows too low for a finger.
static inline void AoeFingerRows(const AoeGame *g, void *list, void *page) {
    if (AOE_AT(float, list, 0x3e8) != 40 || !AOE_AT(uint8_t, list, 0x394) || AOE_AT(uint8_t *, page, 0) != g->base + AoeAtOptions) return;
    float edges = 2 * AOE_AT(float, list, 0x3e0), pitch = 72 + 2 * AOE_AT(float, list, 0x3e4), most = 10 * pitch + edges;
    float all = (float)((AOE_AT(uint8_t *, list, 0x470) - AOE_AT(uint8_t *, list, 0x468)) / 4) * pitch + edges;
    AOE_AT(float, list, 0x3e8) = 72;
    AOE_AT(float, list, 0x390) = most;
    AOE_AT(float, list, 0x3d4) = AOE_AT(float, list, 0x44) = fminf(all, most);
    AOE_AT(int32_t, list, 0x3fc) = (int32_t)(AOE_AT(float, list, 0x3d4) / pitch);
}

// Stands in for the function that draws a list.
//
// The game draws row by row from the list's upper edge, as long as a row begins above the lower edge,
// and cuts every cell off at the edges. For a list between two rows it is told of edges one row
// further out, so that it draws enough of them, and AoeDrawCell puts each cell where it belongs.
static inline void AoeDrawList(const AoeGame *g, AoePageLists *p, AoeRowDraw *d, void *list, uint32_t z, double now) {
    void *page = AOE_AT(void *, list, 0xd0);
    if (page) AoeFingerRows(g, list, page);
    float size = AOE_AT(float, list, 0x3e8), pitch = size + 2 * AOE_AT(float, list, 0x3e4), edge = AOE_AT(float, list, 0x3e0);
    if (!page || !(size > 1) || (AoeFlagsOf(list) & 9)) { g->drawList(list, z); return; }
    AoePageList l = AoeReadList(list, page, z, now);

    pthread_mutex_lock(&p->lock);
    AOE_REMEMBER(p->list, p->n, AoeMaxPageLists, list, l);
    bool moves = p->state != AoeRowsRest && AoeMovesWith(&p->moving, &l);
    double row = moves ? AoeRowIn(&l, AoeRowNow(p, now)) : 0;
    if (moves && p->state == AoeRowsGlide) {
        if (fabs(row - AoeRowIn(&l, p->to)) * l.pitch < 0.0003) {
            row = AoeRowIn(&l, p->to);
            if (++p->still > 60) p->state = AoeRowsRest;        // by now every list of the group is there
        }
    }
    pthread_mutex_unlock(&p->lock);
    if (!moves) { g->drawList(list, z); return; }

    double pixel = AoePageAsk(page, 0x60).y;                    // rows move by whole pixels, or letters shimmer
    int first = (int)floor(row + 1e-6);
    float shift = pixel > 0 ? (float)(round((row - first) * pitch * pixel) / pixel) : 0;
    int32_t *shown = &AOE_AT(int32_t, list, 0x3fc), few = *shown;
    if (shift <= 0) {
        g->setFirstRow(list, first);                            // puts the scroll bar right as well
        g->drawList(list, z);
        return;
    }
    *shown = few + 1;                                           // what lives in the row below is awake, too
    g->setFirstRow(list, first);
    *shown = few;
    void *bar = AOE_AT(void *, list, 0x380);
    float along = AoeLastRow(&l) ? (float)(row / AoeLastRow(&l)) : 0;
    if (bar) __atomic_store(&AOE_AT(float, bar, 0x3d4), &along, __ATOMIC_RELEASE);
    AoePageVec at = AoePageAsk(list, 0x58);
    *d = (AoeRowDraw){ list, pitch, shift, at.x + AOE_AT(float, list, 0x3c8) + edge, at.y + AOE_AT(float, list, 0x3cc) + edge,
                       AOE_AT(float, list, 0x3d0) - 2 * edge, AOE_AT(float, list, 0x3d4) - 2 * edge };
    AOE_AT(float, list, 0x3e0) = edge - pitch;
    g->drawList(list, z);
    AOE_AT(float, list, 0x3e0) = edge;
    d->list = NULL;
}

// What a widget asks for the edges it is cut off at.
typedef struct { void **methods; float at[4]; } AoeEdges;
static inline float *AoeEdgesAt(void *edges) { return ((AoeEdges *)edges)->at; }

// Stands in for the functions that draw a cell; `draw` is the one it replaces. A cell made of widgets, like
// the picture of a map, does not mind the edges it is given; its widgets ask for them themselves.
static inline void AoeDrawCell(const AoeRowDraw *d, AoeCellDraw draw, AoeCellKind kind, void *cell, void *list, const void *look, const float *at,
                               uint32_t z, const float *clip, int selected) {
    if (!d->list || d->list != list) { draw(cell, list, look, at, z, clip, selected); return; }
    float r[4] = { at[0] + d->extra, at[1] + d->extra - d->shift, at[2], at[3] }, c[4];
    if (fabsf(r[2] - d->w - 2 * d->extra) < 0.01f) r[2] = d->w;     // the last column is as wide as the list
    c[0] = fmaxf(r[0], d->x);
    c[1] = fmaxf(r[1], d->y);
    c[2] = fminf(r[0] + r[2], d->x + d->w) - c[0];
    c[3] = fminf(r[1] + r[3], d->y + d->h) - c[1];
    if (!(c[2] > 0 && c[3] > 0)) return;
    void *widget[8], *was[8], *methods[0x48 / 8 + 1] = { NULL };
    AoeEdges edges = { methods, { d->x, d->y, d->w, d->h } };
    int n = 0;
    methods[0x48 / 8] = (void *)AoeEdgesAt;
    if (kind != AoeCellPlain && AOE_AT(void *, cell, 0x18)) widget[n++] = AOE_AT(void *, cell, 0x18);
    if (kind == AoeCellIcons)
        for (void **w = AOE_AT(void **, cell, 0x20); w != AOE_AT(void **, cell, 0x28) && n < 8; w++) if (*w) widget[n++] = *w;
    for (int i = 0; i < n; i++) { was[i] = AOE_AT(void *, widget[i], 0xe0); AOE_AT(void *, widget[i], 0xe0) = &edges; }
    draw(cell, list, look, r, z, c, selected);
    for (int i = 0; i < n; i++) AOE_AT(void *, widget[i], 0xe0) = was[i];
}

// --- Sliders, text fields and the tech tree, on the screens' thread ---

// After a slider was drawn, which works out where its parts are.
static inline void AoeNoteSlider(AoePageLists *p, void *slider, double now) {
    void *page = AOE_AT(void *, slider, 0xd0);
    if (!AoePageOnScreen(page) || (AoeFlagsOf(slider) & 0xd)) return;
    AoePagePlace to = AoePlaceOf(page);
    AoePageSlider s = { .slider = slider, .seen = now };
    s.x = AOE_AT(float, slider, 0x3d8) * to.sx + to.x;
    s.w = AOE_AT(float, slider, 0x3e0) * to.sx;
    s.y = (AOE_AT(float, slider, 0x3dc) + AOE_AT(float, slider, 0x3e4) / 2) * to.sy + to.y;
    s.knob = (AOE_AT(float, slider, 0x408) + AOE_AT(float, slider, 0x410) / 2) * to.sx + to.x;
    pthread_mutex_lock(&p->lock);
    AOE_REMEMBER(p->slider, p->sliders, AoeMaxPageSliders, slider, s);
    pthread_mutex_unlock(&p->lock);
}

// Once per frame for every text field. A whole screen marks its first field when it opens, and nobody wants
// a keyboard over a list of saved games then; a small dialog with a field is there to be written in.
static inline void AoeNoteField(const AoeGame *g, AoePageLists *p, void *field, double now) {
    void *page = AOE_AT(void *, field, 0xd0);
    if ((AoeFlagsOf(field) & 0x8d) != 0x80 || !AoePageOnScreen(page)) return;
    AoePagePlace to = AoePlaceOf(page);
    AoePageVec at = AoePageAsk(field, 0x58);
    AoePageField f = { field, at.x * to.sx + to.x, at.y * to.sy + to.y, AOE_AT(float, field, 0x40) * to.sx, AOE_AT(float, field, 0x44) * to.sy,
                       now, AoeGamePageOf(g, page) != NULL };
    pthread_mutex_lock(&p->lock);
    p->field = f;
    pthread_mutex_unlock(&p->lock);
}

// Before the tech tree is laid out: it is a list to the side with very many rows, and its scroll bar says
// where it stands.
static inline void AoeMoveTree(const AoeGame *g, AoePageLists *p, void *page, double now) {
    void *panel = AOE_AT(void *, page, 0x330), *bar = g->findWidget(page, "ScrollBar");
    double picture = AOE_AT(float, page, 0x144);
    if (!panel || !bar || !(picture > 0) || !AoePageOnScreen(page)) return;
    if (__atomic_load_n(&p->edge, __ATOMIC_ACQUIRE)) AOE_AT(int32_t, page, 0x488) = 0;
    AoePagePlace to = AoePlaceOf(page);
    double left = AOE_AT(float, panel, 0x380), seen = (2 * AOE_AT(float, page, 0x138) + AOE_AT(float, page, 0x140)) * 2160 / picture;
    double way = AOE_AT(int32_t, g->base, AoeAtTreeWidth) + left + 100 - seen;      // units from one end to the other
    if (!(way > 1)) return;
    float at;
    __atomic_load(&AOE_AT(float, bar, 0x3d4), &at, __ATOMIC_ACQUIRE);
    AoePageList l = { .list = page, .parent = page, .bar = 1, .rows = AoeTreeRows + 1, .shown = 1, .seen = now, .across = true };
    l.x = fmax(left * to.sx + to.x, 0);
    l.w = 1 - l.x;
    l.h = AoePageAsk(bar, 0x58).y * to.sy + to.y;                                   // down to the scroll bar
    l.pitch = way * to.sx / AoeTreeRows * AOE_AT(float, page, 0x158) / AOE_AT(float, page, 0x15c);
    l.first = (int)lrintf(at * AoeTreeRows);
    pthread_mutex_lock(&p->lock);
    AOE_REMEMBER(p->list, p->n, AoeMaxPageLists, list, l);
    bool moves = p->state != AoeRowsRest && p->moving.list == page;
    double row = moves ? AoeRowNow(p, now) : 0;
    if (moves && p->state == AoeRowsGlide && fabs(row - p->to) * l.pitch < 0.0003) { row = p->to; p->state = AoeRowsRest; }
    pthread_mutex_unlock(&p->lock);
    at = (float)(row / AoeTreeRows);
    if (moves) __atomic_store(&AOE_AT(float, bar, 0x3d4), &at, __ATOMIC_RELEASE);
}
