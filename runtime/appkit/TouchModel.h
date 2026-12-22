#pragma once
// Pure-C math and decisions behind the native touch controls (no UIKit, unit-tested in
// tests/test_touch_model.py).
//
// Camera model of AoE2:DE's right-drag scroll, per frame:
//   d  = (pointer - press) / view width            (y is stretched by 16:9 / view aspect)
//   r  = |d| - 0.05                                 (dead zone)
//   v  = vmax * (min(r, 0.1) / 0.1)^2               (pure square, saturates at 15 % of width)
// With units selected the game only starts scrolling 250 ms after the press; releasing earlier
// issues an order at the press point.
#include <math.h>
#include <stdbool.h>

#define AOE_SCROLL_DEAD 0.05
#define AOE_SCROLL_RAMP 0.10
#define AOE_SCROLL_VMAX 1800.0      // pt/s at saturation (default in-game scroll speed)
#define AOE_SCROLL_GATE 0.30        // s; 250 ms game gate plus two slow frames
#define AOE_SCROLL_CATCHUP 0.05     // s; proportional follow time
#define AOE_SCROLL_MAX_LEAD 320.0   // pt the finger may run ahead of the camera
#define AOE_FLING_TAU 0.20          // s; momentum decay
#define AOE_FLING_MIN 140.0         // pt/s needed to start momentum
#define AOE_FLING_STOP 30.0         // pt/s at which momentum ends
#define AOE_ZOOM_STEP 0.125         // zoom change per wheel notch

typedef struct { double x, y; } AoeVec;

static inline double AoeVecLen(AoeVec v) { return sqrt(v.x * v.x + v.y * v.y); }

static inline double AoeScrollRadiusFor(double speed, double width) {
    double f = speed / AOE_SCROLL_VMAX;
    if (f <= 0) return 0;
    if (f > 1) f = 1;
    return width * (AOE_SCROLL_DEAD + AOE_SCROLL_RAMP * sqrt(f));
}

// Forward model (what the game does with a pointer offset); used by tests.
static inline double AoeScrollSpeedFor(double radius, double width) {
    double r = radius / width - AOE_SCROLL_DEAD;
    if (r <= 0) return 0;
    if (r > AOE_SCROLL_RAMP) r = AOE_SCROLL_RAMP;
    r /= AOE_SCROLL_RAMP;
    return AOE_SCROLL_VMAX * r * r;
}

typedef struct {
    bool pressed;       // right button is down in the game
    bool tracking;      // fingers are still on the glass
    bool live;          // game is actually scrolling
    double pressedAt, tick;
    AoeVec target, moved, velocity, fling;
} AoePan;

static inline void AoePanPress(AoePan *p, double now) {
    *p = (AoePan){ .pressed = true, .tracking = true, .pressedAt = now, .tick = now };
}

static inline void AoePanDrag(AoePan *p, double dx, double dy) {
    p->target.x += dx;
    p->target.y += dy;
    AoeVec lead = { p->target.x - p->moved.x, p->target.y - p->moved.y };
    double len = AoeVecLen(lead);
    if (len > AOE_SCROLL_MAX_LEAD) {
        p->target.x = p->moved.x + lead.x / len * AOE_SCROLL_MAX_LEAD;
        p->target.y = p->moved.y + lead.y / len * AOE_SCROLL_MAX_LEAD;
    }
}

static inline void AoePanLift(AoePan *p, AoeVec v) {
    p->tracking = false;
    double s = AoeVecLen(v);
    if (s < AOE_FLING_MIN) { p->fling = (AoeVec){0, 0}; return; }
    double k = s > AOE_SCROLL_VMAX ? AOE_SCROLL_VMAX / s : 1.0;
    p->fling = (AoeVec){ v.x * k, v.y * k };
}

// Finger lands during momentum: stop where the camera is now.
static inline void AoePanCatch(AoePan *p) {
    p->fling = p->velocity = (AoeVec){0, 0};
    p->target = p->moved;
}

// One display frame. Returns false when the right button should be released.
// `offset` receives the pointer offset from the press point.
static inline bool AoePanStep(AoePan *p, double now, bool gameScrolling, double width,
                              double yStretch, AoeVec *offset) {
    double dt = now - p->tick;
    p->tick = now;
    if (dt < 0) dt = 0;
    if (dt > 0.05) dt = 0.05;
    if (p->live) {
        p->moved.x += p->velocity.x * dt;
        p->moved.y += p->velocity.y * dt;
    } else if (gameScrolling || now - p->pressedAt >= AOE_SCROLL_GATE) {
        p->live = true;
    }
    if (!p->tracking && AoeVecLen(p->fling) > 0) {
        AoePanDrag(p, p->fling.x * dt, p->fling.y * dt);
        double k = exp(-dt / AOE_FLING_TAU);
        p->fling.x *= k;
        p->fling.y *= k;
        if (AoeVecLen(p->fling) < AOE_FLING_STOP) p->fling = (AoeVec){0, 0};
    }
    AoeVec need = { p->target.x - p->moved.x, p->target.y - p->moved.y };
    double dist = AoeVecLen(need);
    offset->x = offset->y = 0;
    p->velocity = (AoeVec){0, 0};
    if (dist >= 1.0) {
        double speed = dist / AOE_SCROLL_CATCHUP;
        if (speed > AOE_SCROLL_VMAX) speed = AOE_SCROLL_VMAX;
        p->velocity = (AoeVec){ need.x / dist * speed, need.y / dist * speed };
        double r = AoeScrollRadiusFor(speed, width);
        offset->x = -need.x / dist * r;             // map follows the finger
        offset->y = -need.y / dist * r / yStretch;
        return true;
    }
    if (p->tracking || AoeVecLen(p->fling) > 0) return true;
    // Never release before the gate: the game would turn it into an order.
    return now - p->pressedAt < AOE_SCROLL_GATE;
}

// Wheel notches for a pinch scale change at the current (estimated) zoom level.
static inline double AoeZoomNotches(double zoom, double ratio) {
    return zoom * (ratio - 1.0) / AOE_ZOOM_STEP * 1.2;
}

// --- What a tap means ---

typedef enum {
    AoeCursorUnknown,   // not identified: never guess an order
    AoeCursorNeutral,   // arrow
    AoeCursorContext,   // hovering something the selection can act on -> right click
    AoeCursorTargeting, // a command waits for its target -> left click
    AoeCursorBlank      // hidden while drag-scrolling
} AoeCursorKind;

typedef struct {
    AoeCursorKind cursor;
    bool smartTap;       // user option
    bool commandPending; // a HUD/rail command was just chosen
    bool orderHeld;      // ORDER key held or latched
    bool pencilArmed;    // Pencil has selected something
} AoeTapInput;

static inline bool AoeTapIsOrder(AoeTapInput in) {
    if (in.cursor == AoeCursorTargeting) return false;
    if (in.orderHeld) return true;
    if (in.commandPending) return false;
    if (in.smartTap && in.cursor == AoeCursorContext) return true;
    return in.pencilArmed;
}
