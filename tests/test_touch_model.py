#!/usr/bin/env python3
"""Unit tests for the touch camera and tap rules (compiles runtime/appkit/TouchModel.h)."""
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

    // Tap rules.
    AoeTapInput t = { .cursor = AoeCursorNeutral, .smartTap = true };
    CHECK(!AoeTapIsOrder(t));
    t.cursor = AoeCursorContext;   CHECK(AoeTapIsOrder(t));
    t.smartTap = false;            CHECK(!AoeTapIsOrder(t));
    t.smartTap = true; t.commandPending = true; CHECK(!AoeTapIsOrder(t));
    t.orderHeld = true;            CHECK(AoeTapIsOrder(t));
    t.cursor = AoeCursorTargeting; CHECK(!AoeTapIsOrder(t));
    t = (AoeTapInput){ .cursor = AoeCursorUnknown, .smartTap = true };
    CHECK(!AoeTapIsOrder(t));
    t.pencilArmed = true;          CHECK(AoeTapIsOrder(t));
    puts("OK");
    return 0;
}
"""


@unittest.skipUnless(CC, "no C compiler")
class TouchModelTest(unittest.TestCase):
    def test_model(self):
        with tempfile.TemporaryDirectory() as tmp:
            src, exe = Path(tmp) / "t.c", Path(tmp) / "t"
            src.write_text(PROGRAM, encoding="utf-8")
            subprocess.run([CC, "-std=c11", "-Wall", "-Werror", "-Wno-unused-function", "-O1",
                            "-I", str(ROOT / "runtime/appkit"), str(src), "-o", str(exe), "-lm"], check=True)
            out = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(out.stdout.strip(), "OK")
            self.assertEqual(out.returncode, 0)


if __name__ == "__main__":
    unittest.main()
