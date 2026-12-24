#pragma once
// Touch for the game's older screens (GamePages.h): setting up a match, choosing a map, saved games.
//
// Such a screen is enlarged until its content fills an iPad. Its lists only know whole rows; here they
// follow the finger and glide on like any list on iPad. The game draws these screens and handles their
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
};
static const uint32_t AoeAtCellDraw[] = { 0x49d1150, 0x49d1208, 0x49d12d8, 0x49d13c0, 0x49d14a8, 0x49d1578, 0x4a173b0 };

static const double AoeRowGlide = 0.5;      // s; time constant of a thrown list, as on iPad
static const double AoeRowSettle = 0.07;    // s; the same for the last bit to a whole row
static const double AoePageGone = 0.25;     // s; a list not drawn for so long is not on screen any more

// --- Size of a screen, on its own thread ---

// Only screens whose layout has its origin in the middle, see MenuLayouts.h.
static inline double AoePageZoomOf(const AoeGame *g, void *page) {
    if (AOE_AT(float, page, 0x2c) != 1920 || AOE_AT(float, page, 0x30) != 1080) return 1;
    float w = AOE_AT(float, page, 0x158), h = AOE_AT(float, page, 0x15c);
    uint8_t *methods = AOE_AT(uint8_t *, page, 0);
    if (!(w > 0) || !(h > 0)) return 1;
    for (int i = 0; i < AoeGamePageCount; i++)
        if (AoeGamePages[i].methods && methods == g->base + AoeGamePages[i].methods + 0x10) return AoePageZoom(AoeGamePages[i].reach, 3840.0 * h / w);
    return 1;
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
} AoePageList;

typedef enum { AoeRowsRest, AoeRowsHeld, AoeRowsGlide } AoeRowState;
enum { AoeMaxPageLists = 48 };
typedef struct {
    pthread_mutex_t lock;
    AoePageList list[AoeMaxPageLists];
    int n;
    // The one that moves, with those beside it: a choice of maps is six lists next to each other.
    AoeRowState state;
    AoePageList moving;
    double from, to, since, tau;    // in rows; at `to` while held
    int still;                      // times a list was drawn at `to` since
} AoePageLists;

static inline int AoeLastRow(const AoePageList *l) { return l->rows > l->shown ? l->rows - l->shown : 0; }
static inline double AoeRowIn(const AoePageList *l, double row) { return fmin(fmax(row, 0), AoeLastRow(l)); }
static inline bool AoeMovesWith(const AoePageList *a, const AoePageList *b) {
    return a->parent == b->parent && fabs(a->pitch - b->pitch) < 1e-6 && fabs(a->y - b->y) < 1e-6 && fabs(a->h - b->h) < 1e-6;
}
static inline double AoeRowNow(const AoePageLists *p, double now) {
    return p->state == AoeRowsGlide ? p->to + (p->from - p->to) * exp(-(now - p->since) / p->tau) : p->to;
}

// On the game's thread: the list under a point, the topmost if there are several.
static inline bool AoePageListAt(AoePageLists *p, double x, double y, double now, AoePageList *found) {
    bool any = false;
    pthread_mutex_lock(&p->lock);
    for (int i = 0; i < p->n; i++) {
        const AoePageList *l = &p->list[i];
        if (now - l->seen > AoePageGone || !AoeLastRow(l) || (any && l->z < found->z)) continue;
        if (x < l->x || y < l->y || x >= l->x + l->w || y >= l->y + l->h) continue;
        *found = *l;
        any = true;
    }
    pthread_mutex_unlock(&p->lock);
    return any;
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
typedef void (*AoeCellDraw)(void *cell, void *list, const void *look, const float *at, uint32_t z, const float *clip, int selected);

static inline AoePageList AoeReadList(void *list, void *page, uint32_t z, double now) {
    AoePageVec pre = AoePageAsk(page, 0x70), scale = AoePageAsk(page, 0x60), post = AoePageAsk(page, 0x68), at = AoePageAsk(list, 0x58);
    double sx = scale.x / AOE_AT(float, page, 0x158), sy = scale.y / AOE_AT(float, page, 0x15c);
    AoePageList l = { .list = list, .parent = AOE_AT(void *, list, 0xd8), .bar = 1, .z = z, .seen = now };
    l.x = (at.x + AOE_AT(float, list, 0x3c8) + pre.x) * sx + post.x / AOE_AT(float, page, 0x158);
    l.y = (at.y + AOE_AT(float, list, 0x3cc) + pre.y) * sy + post.y / AOE_AT(float, page, 0x15c);
    l.w = AOE_AT(float, list, 0x3d0) * sx;
    l.h = AOE_AT(float, list, 0x3d4) * sy;
    l.pitch = (AOE_AT(float, list, 0x3e8) + 2 * AOE_AT(float, list, 0x3e4)) * sy;
    l.rows = (int)((AOE_AT(uint8_t *, list, 0x458) - AOE_AT(uint8_t *, list, 0x450)) / 8);
    l.shown = AOE_AT(int32_t, list, 0x3fc);
    l.first = AOE_AT(int32_t, list, 0x3f8);
    void *bar = AOE_AT(void *, list, 0x380);
    if (bar && !(__atomic_load_n(&AOE_AT(uint64_t, bar, 0x2e0), __ATOMIC_ACQUIRE) & 0xc)) {
        AoePageVec b = AoePageAsk(bar, 0x58);
        l.bar = (b.x + pre.x) * sx + post.x / AOE_AT(float, page, 0x158);
    }
    return l;
}

// Stands in for the function that draws a list.
//
// The game draws row by row from the list's upper edge, as long as a row begins above the lower edge,
// and cuts every cell off at the edges. For a list between two rows it is told of edges one row
// further out, so that it draws enough of them, and AoeDrawCell puts each cell where it belongs.
static inline void AoeDrawList(const AoeGame *g, AoePageLists *p, AoeRowDraw *d, void *list, uint32_t z, double now) {
    void *page = AOE_AT(void *, list, 0xd0);
    float size = AOE_AT(float, list, 0x3e8), pitch = size + 2 * AOE_AT(float, list, 0x3e4), edge = AOE_AT(float, list, 0x3e0);
    if (!page || !(size > 1) || (__atomic_load_n(&AOE_AT(uint64_t, list, 0x2e0), __ATOMIC_ACQUIRE) & 9)) { g->drawList(list, z); return; }
    AoePageList l = AoeReadList(list, page, z, now);

    pthread_mutex_lock(&p->lock);
    int i = 0, old = 0;
    for (; i < p->n && p->list[i].list != list; i++) if (p->list[i].seen < p->list[old].seen) old = i;
    if (i == p->n) { if (p->n < AoeMaxPageLists) p->n++; else i = old; }
    p->list[i] = l;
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

// Stands in for the functions that draw a cell; `draw` is the one it replaces.
static inline void AoeDrawCell(const AoeRowDraw *d, AoeCellDraw draw, void *cell, void *list, const void *look, const float *at,
                               uint32_t z, const float *clip, int selected) {
    if (!d->list || d->list != list) { draw(cell, list, look, at, z, clip, selected); return; }
    float r[4] = { at[0] + d->extra, at[1] + d->extra - d->shift, at[2], at[3] }, c[4];
    if (fabsf(r[2] - d->w - 2 * d->extra) < 0.01f) r[2] = d->w;     // the last column is as wide as the list
    c[0] = fmaxf(r[0], d->x);
    c[1] = fmaxf(r[1], d->y);
    c[2] = fminf(r[0] + r[2], d->x + d->w) - c[0];
    c[3] = fminf(r[1] + r[3], d->y + d->h) - c[1];
    if (c[2] > 0 && c[3] > 0) draw(cell, list, look, r, z, c, selected);
}
