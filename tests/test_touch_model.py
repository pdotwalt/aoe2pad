#!/usr/bin/env python3
"""Unit tests for the touch camera, the tap rules and the game bridge (compiles the headers in runtime)."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CC = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")

PROGRAM = r"""
#include <stdio.h>
#include <stdlib.h>
#include "TouchModel.h"
int camera(void);
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); return 1; } } while (0)

typedef struct { double gate, x, y, releasedAt; bool scrollingAtRelease; } Game;

// Stands in for the game: scrolls only after its gate, with its own curve.
static double run(double gate, bool signal, double drag, double fling, double fps, Game *g) {
    const double W = 1376, S = 16.0 / 9.0, t0 = 10;
    AoePan p; AoePanPress(&p, t0);
    double sent = 0;
    *g = (Game){ .gate = gate };
    for (int i = 1; i < 4000; i++) {
        double now = t0 + i / fps;
        bool live = now - t0 > gate;
        if (p.tracking && sent < drag) { AoePanDrag(&p, 6, 0); sent += 6; }
        else if (p.tracking) AoePanLift(&p, (AoeVec){ fling, 0 });
        AoeVec o;
        if (!AoePanStep(&p, now, signal && live, W, S, &o)) {
            g->releasedAt = now - t0;
            g->scrollingAtRelease = live;
            return p.target.x;
        }
        double r = sqrt(o.x * o.x + o.y * S * o.y * S);
        if (live && r > 0) {
            double v = AoeScrollSpeedFor(r, W);
            g->x -= o.x / r * v / fps;      // the map moves against the pointer offset
            g->y -= o.y * S / r * v / fps;
        }
    }
    return -1;
}

int main(void) {
    // Curve and its inverse agree; the dead zone is respected.
    for (double v = 1; v <= AOE_SCROLL_VMAX; v += 7)
        CHECK(fabs(AoeScrollSpeedFor(AoeScrollRadiusFor(v, 1376), 1376) - v) < 0.01);
    CHECK(AoeScrollSpeedFor(0.049 * 1376, 1376) == 0);
    CHECK(AoeScrollRadiusFor(0, 1376) == 0);
    CHECK(AoeScrollRadiusFor(1e9, 1000) <= 150.001);

    // The map ends up where the finger dragged it, with and without a selection, at 60 and 120 fps.
    double rates[] = {60, 120};
    for (int i = 0; i < 2; i++) for (int sel = 0; sel < 2; sel++) {
        Game g; double want = run(sel ? 0.25 : 0.0, true, 240, 0, rates[i], &g);
        CHECK(fabs(want - 240) < 0.01);
        CHECK(fabs(g.x - want) < 20);
        CHECK(fabs(g.y) < 0.01);
        CHECK(g.scrollingAtRelease);
    }
    // A flick shorter than the game's gate must never release early: that would be an order.
    for (int s = 0; s < 2; s++) {
        Game g; run(0.25, s, 12, 0, 120, &g);
        CHECK(g.releasedAt >= AOE_SCROLL_GATE);
        CHECK(g.scrollingAtRelease);
    }
    // Momentum carries on after the lift and comes to rest; a slow lift throws nothing.
    Game a, b;
    double thrown = run(0, true, 120, 1200, 120, &a), slow = run(0, true, 120, 100, 120, &b);
    CHECK(thrown > 280 && thrown < 420);
    CHECK(fabs(slow - 120) < 0.01);
    CHECK(a.releasedAt < 1.5);

    // The finger never runs far ahead of the camera, and catching stops at once.
    AoePan p; AoePanPress(&p, 0);
    AoePanDrag(&p, 5000, 0);
    CHECK(p.target.x <= AOE_SCROLL_MAX_LEAD + 0.01);
    AoePanLift(&p, (AoeVec){ 1000, 0 });
    AoePanCatch(&p);
    AoeVec o;
    CHECK(!AoePanStep(&p, 1, true, 1376, 1.78, &o) && o.x == 0 && o.y == 0);

    // Pinch: no change, no notches; same magnification needs more notches when zoomed in.
    CHECK(AoeZoomNotches(1, 1) == 0);
    CHECK(AoeZoomNotches(1, 1.2) > 0 && AoeZoomNotches(1, 0.8) < 0);
    CHECK(AoeZoomNotches(2, 1.1) > AoeZoomNotches(1, 1.1));

    // Tap rules without the bridge.
    CHECK(!AoeTapIsOrder((AoeTapInput){ .cursor = AoeCursorNeutral }));
    CHECK(AoeTapIsOrder((AoeTapInput){ .cursor = AoeCursorContext }));
    CHECK(!AoeTapIsOrder((AoeTapInput){ .cursor = AoeCursorContext, .commandPending = true }));
    CHECK(!AoeTapIsOrder((AoeTapInput){ .cursor = AoeCursorTargeting }));
    CHECK(!AoeTapIsOrder((AoeTapInput){ .cursor = AoeCursorUnknown }));

    return camera();
}
"""

CAMERA = r"""
#include <stdio.h>
#include "TouchCamera.h"
#define CHECK(c) do { if (!(c)) { printf("FAIL camera line %d: %s\n", __LINE__, #c); return 1; } } while (0)

// Stands in for the game: keeps the camera on a 120 x 120 map.
static AoeCamView clamped(AoeCamView v) {
    v.x = fmin(fmax(v.x, 0), 119.5);
    v.y = fmin(fmax(v.y, 0), 119.5);
    return v;
}
static AoeVec shown(AoeVec tile, AoeCamView v) {
    AoeVec p = AoePixelsFor((AoeVec){ tile.x - v.x, tile.y - v.y }, v.tw);
    return (AoeVec){ p.x + v.w / 2, p.y + v.h / 2 };
}
static bool step(AoeCam *c, AoeCamInput *in, AoeCamView *v, double now) {
    AoeCamView w = *v;
    if (!AoeCamStep(c, in, &w, now)) return false;
    *v = clamped(w);
    AoeCamSettle(c, in, v);
    return true;
}

int camera(void) {
    AoeVec r = AoeTilesFor(AoePixelsFor((AoeVec){ 3.25, -1.5 }, 77), 77);
    CHECK(fabs(r.x - 3.25) < 1e-9 && fabs(r.y + 1.5) < 1e-9);

    // The point under the fingers stays there, whatever they do.
    AoeCam c = {0};
    AoeCamView v = { 60, 60, 192, 144, 240, 2400, 1800 };
    AoeCamInput in = { .grab = 1, .held = true, .at = { 0.3, 0.6 }, .scale = 1 };
    CHECK(!step(&c, &in, &v, 1));
    AoeVec at = { 0.3 * v.w, 0.6 * v.h }, d = AoeTilesFor((AoeVec){ at.x - v.w / 2, at.y - v.h / 2 }, v.tw);
    AoeVec tile = { v.x + d.x, v.y + d.y };
    for (int i = 1; i < 50; i++) {
        in.at = (AoeVec){ 0.3 + 0.005 * i, 0.6 - 0.006 * i };
        in.scale = 1 + 0.004 * i;
        CHECK(step(&c, &in, &v, 1 + i / 120.0));
        AoeVec p = shown(tile, v);
        CHECK(fabs(p.x - in.at.x * v.w) < 0.01 && fabs(p.y - in.at.y * v.h) < 0.01);
    }
    // A finger joins: nothing moves until the fingers do.
    AoeCamView before = v;
    in.grab = 2; in.at = (AoeVec){ 0.7, 0.2 }; in.scale = 1;
    CHECK(!step(&c, &in, &v, 2) && v.x == before.x && v.y == before.y && v.tw == before.tw);
    CHECK(!step(&c, &in, &v, 2.1));

    // Past the zoom limit the way back starts at once.
    in.scale = 5; step(&c, &in, &v, 2.2);
    CHECK(v.tw == v.twMax);
    in.scale = 4.8; step(&c, &in, &v, 2.3);
    CHECK(v.tw < v.twMax * 0.97);

    // Momentum: same distance at any frame rate, comes to rest, none after a slow lift.
    double dist[2];
    for (int k = 0; k < 2; k++) {
        double fps = k ? 120 : 30;
        AoeCam g = {0};
        AoeCamView w = { 60, 60, 192, 144, 240, 2400, 1800 };
        AoeCamInput n = { .lift = 1, .velocity = { 0.4, 0 } };      // 960 px/s
        int frames = 0;
        step(&g, &n, &w, 5);
        do { step(&g, &n, &w, 5 + ++frames / fps); } while (AoeCamSpeed(&g) > 0 && frames < 1000);
        dist[k] = shown((AoeVec){ 60, 60 }, w).x - w.w / 2;
        CHECK(frames / fps < 2);
    }
    CHECK(fabs(dist[0] - dist[1]) < 3 && fabs(dist[0] - 960 * AOE_FLING_GLIDE) < 8);
    AoeCam s = {0};
    AoeCamInput slow = { .lift = 1, .velocity = { 0.02, 0 } };
    step(&s, &slow, &v, 9);
    CHECK(AoeCamSpeed(&s) == 0);

    // Against the border momentum slides along it, and a drag back moves at once.
    AoeCam b = {0};
    AoeCamView e = { 0.2, 60, 192, 144, 240, 2400, 1800 };
    AoeCamInput t = { .lift = 1, .velocity = { 0.4, 0 } };
    for (int i = 0; i < 40; i++) step(&b, &t, &e, 20 + i / 60.0);
    CHECK(e.x == 0 && e.y < 59);
    t.held = true; t.grab = 7; t.at = (AoeVec){ 0.5, 0.5 }; t.scale = 1;
    step(&b, &t, &e, 30);
    t.at.x = 0.8; step(&b, &t, &e, 30.1);
    CHECK(e.x == 0);
    t.at.x = 0.78; step(&b, &t, &e, 30.2);
    CHECK(e.x > 0.2);

    // Release speed: the last 80 ms count, resting before the lift throws nothing.
    AoeTrail q = {0};
    for (int i = 0; i < 40; i++) AoeTrailAdd(&q, (AoeVec){ i < 30 ? 0 : (i - 30) * 0.01, 0 }, i / 120.0);
    CHECK(fabs(AoeTrailVelocity(&q, 39 / 120.0).x - 1.2) < 0.15);
    CHECK(AoeTrailVelocity(&q, 39 / 120.0 + 0.1).x == 0);
    q.count = 1;
    CHECK(AoeTrailVelocity(&q, 1).x == 0);
    puts("OK");
    return 0;
}
"""


@unittest.skipUnless(CC, "no C compiler")
class TouchModelTest(unittest.TestCase):
    def test_model(self):
        with tempfile.TemporaryDirectory() as tmp:
            src, cam, exe = Path(tmp) / "t.c", Path(tmp) / "c.c", Path(tmp) / "t"
            src.write_text(PROGRAM, encoding="utf-8")
            cam.write_text(CAMERA, encoding="utf-8")
            subprocess.run([CC, "-std=c11", "-Wall", "-Werror", "-Wno-unused-function", "-O1",
                            "-I", str(ROOT / "runtime/appkit"), str(src), str(cam), "-o", str(exe), "-lm"], check=True)
            out = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(out.stdout.strip(), "OK")
            self.assertEqual(out.returncode, 0)

    def run_with_stand_in(self, source):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "b"
            subprocess.run([CC, "-std=gnu11", "-Wall", "-Werror", "-Wno-unused-function", "-O1", "-I", str(ROOT / "runtime/appkit"),
                            "-I", str(ROOT / "runtime/common"), str(ROOT / "tests" / source), "-o", str(exe), "-lm", "-lpthread"], check=True)
            out = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(out.stdout.strip(), "OK")
            self.assertEqual(out.returncode, 0)

    def test_bridge(self):
        self.run_with_stand_in("touch_bridge_test.c")

    def test_pages(self):
        self.run_with_stand_in("touch_pages_test.c")


if __name__ == "__main__":
    unittest.main()
