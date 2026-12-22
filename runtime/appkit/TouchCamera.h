#pragma once
// Pure-C camera math for direct touch: the map point under the fingers stays under the fingers.
// Unit-tested in tests/test_touch_model.py.
//
// The game looks at its square tile grid from 45 degrees, 30 degrees above the ground, without
// perspective. With `tw` = width of one tile on screen in pixels, one tile along +u moves
// (tw/2, -tw/4) and one tile along +v moves (tw/2, +tw/4).
#include "TouchModel.h"
#include <stdint.h>

#define AOE_FLING_GLIDE 0.34        // s; time constant of map momentum
#define AOE_FLING_START 90.0        // px/s needed at lift
#define AOE_FLING_REST 14.0         // px/s at which the map stands still
#define AOE_FLING_MAX 9000.0

static inline AoeVec AoeTilesFor(AoeVec px, double tw) {
    double a = 2 * px.x / tw, b = 4 * px.y / tw;
    return (AoeVec){ (a - b) / 2, (a + b) / 2 };
}
static inline AoeVec AoePixelsFor(AoeVec tiles, double tw) {
    return (AoeVec){ (tiles.x + tiles.y) * tw / 2, (tiles.y - tiles.x) * tw / 4 };
}

// What the fingers do. Written by the UI thread, read once per game frame.
typedef struct {
    uint32_t grab;      // a new number takes a new hold of the map (finger added or lifted)
    uint32_t lift;      // a new number lets go with `velocity`
    bool held;
    AoeVec at;          // middle of the fingers, 0..1 of the view
    double scale;       // finger spread relative to the grab
    AoeVec velocity;    // view widths / heights per second
} AoeCamInput;

typedef struct {
    double x, y;        // camera, in tiles
    double tw;          // tile width on screen, px
    double twMin, twMax;
    double w, h;        // view size, px
} AoeCamView;

typedef struct {
    uint32_t grab, lift;
    bool holding;
    AoeVec point;       // map point under the fingers
    double tw0, scale;
    AoeVec glide;       // px/s
    double tick;
    AoeCamView want;
} AoeCam;

static inline AoeVec AoeCamOffset(const AoeCamInput *in, const AoeCamView *v) {
    return (AoeVec){ (in->at.x - 0.5) * v->w, (in->at.y - 0.5) * v->h };
}

static inline void AoeCamAnchor(AoeCam *c, const AoeCamInput *in, const AoeCamView *v) {
    AoeVec t = AoeTilesFor(AoeCamOffset(in, v), v->tw);
    c->point = (AoeVec){ v->x + t.x, v->y + t.y };
    c->tw0 = v->tw;
    c->scale = in->scale;
}

static inline double AoeCamSpeed(const AoeCam *c) { return AoeVecLen(c->glide); }

// One game frame. Returns true when `*v` was changed; the caller applies it and then reports
// what the game made of it through AoeCamSettle.
static inline bool AoeCamStep(AoeCam *c, const AoeCamInput *in, AoeCamView *v, double now) {
    double dt = now - c->tick;
    c->tick = now;
    if (dt < 0) dt = 0;
    if (dt > 0.1) dt = 0.1;
    if (in->lift != c->lift) {
        // The last finger movement may arrive together with the lift.
        bool final = c->holding && in->grab == c->grab;
        c->lift = in->lift;
        if (final) {
            AoeVec t = AoeTilesFor(AoeCamOffset(in, v), v->tw);
            v->x = c->point.x - t.x;
            v->y = c->point.y - t.y;
        }
        c->holding = false;
        AoeVec g = { in->velocity.x * v->w, in->velocity.y * v->h };
        double s = AoeVecLen(g);
        if (s < AOE_FLING_START) g = (AoeVec){0, 0};
        else if (s > AOE_FLING_MAX) { g.x *= AOE_FLING_MAX / s; g.y *= AOE_FLING_MAX / s; }
        c->glide = g;
        c->want = *v;
        if (!in->held) return final;
    }
    if (in->held) {
        c->glide = (AoeVec){0, 0};
        if (!c->holding || in->grab != c->grab) {
            c->holding = true;
            c->grab = in->grab;
            AoeCamAnchor(c, in, v);
            c->want = *v;
            return false;
        }
        double tw = c->tw0 * in->scale / (c->scale > 0 ? c->scale : 1);
        if (tw < v->twMin) tw = v->twMin;
        if (tw > v->twMax) tw = v->twMax;
        AoeVec t = AoeTilesFor(AoeCamOffset(in, v), tw);
        double x = c->point.x - t.x, y = c->point.y - t.y;
        bool changed = fabs(x - v->x) > 1e-5 || fabs(y - v->y) > 1e-5 || fabs(tw - v->tw) > 1e-4;
        v->x = x; v->y = y; v->tw = tw;
        c->want = *v;
        return changed;
    }
    c->holding = false;
    double s = AoeCamSpeed(c);
    if (s <= 0) return false;
    if (s < AOE_FLING_REST) { c->glide = (AoeVec){0, 0}; return false; }
    double k = exp(-dt / AOE_FLING_GLIDE), d = AOE_FLING_GLIDE * (1 - k);
    AoeVec t = AoeTilesFor((AoeVec){ c->glide.x * d, c->glide.y * d }, v->tw);
    c->glide.x *= k; c->glide.y *= k;
    v->x -= t.x; v->y -= t.y;
    c->want = *v;
    return true;
}

// The game keeps the camera on the map. Take what it allowed as the new truth: turning back from
// the border then works at once, and momentum slides along the border instead of sticking to it.
static inline void AoeCamSettle(AoeCam *c, const AoeCamInput *in, const AoeCamView *got) {
    bool u = fabs(got->x - c->want.x) > 0.01, w = fabs(got->y - c->want.y) > 0.01;
    bool z = fabs(got->tw - c->want.tw) > 0.01 * got->tw ||
             (c->holding && fabs(c->want.tw - c->tw0 * in->scale / (c->scale > 0 ? c->scale : 1)) > 0.01 * got->tw);
    if (!u && !w && !z) return;
    if (c->holding) { AoeCamAnchor(c, in, got); return; }
    AoeVec t = AoeTilesFor(c->glide, got->tw);
    if (u) t.x = 0;
    if (w) t.y = 0;
    c->glide = AoePixelsFor(t, got->tw);
}

// Release speed from the last finger positions, like a scroll view: the average over the most
// recent 80 ms, nothing when the finger rested before lifting.
enum { AoeTrailLength = 16 };
typedef struct { AoeVec at[AoeTrailLength]; double t[AoeTrailLength]; int count; } AoeTrail;

static inline void AoeTrailAdd(AoeTrail *r, AoeVec p, double t) {
    int i = r->count++ % AoeTrailLength;
    r->at[i] = p;
    r->t[i] = t;
}
static inline AoeVec AoeTrailVelocity(const AoeTrail *r, double now) {
    int n = r->count < AoeTrailLength ? r->count : AoeTrailLength;
    if (n < 2) return (AoeVec){0, 0};
    int last = (r->count - 1) % AoeTrailLength, first = last;
    if (now - r->t[last] > 0.06) return (AoeVec){0, 0};
    for (int k = 1; k < n; k++) {
        int i = (r->count - 1 - k) % AoeTrailLength;
        if (r->t[last] - r->t[i] > 0.08) break;
        first = i;
    }
    double dt = r->t[last] - r->t[first];
    if (dt < 0.004) return (AoeVec){0, 0};
    return (AoeVec){ (r->at[last].x - r->at[first].x) / dt, (r->at[last].y - r->at[first].y) / dt };
}
