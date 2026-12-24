#!/usr/bin/env python3
"""Unit tests for the menu layouts that fit the screen (compiles runtime/common/MenuLayouts.h)."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CC = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")

PROGRAM = r"""
#include <assert.h>
#include "MenuLayouts.h"
#undef NDEBUG
static const char *Background = "<Page>\n<Canvas Width=\"3840\" Height=\"2160\">\n<Rectangle Width=\"5120\" Height=\"2160\" Canvas.Left=\"-640\"/>\n</Canvas></Page>";

int main(void) {
    // 4:3 iPads in both directions, the 11 inch one, and screens the game's own page fits
    assert(AoeLayoutHeight(1376, 1032) == 2880 && AoeLayoutHeight(1200, 1600) == 2880);
    assert(AoeLayoutHeight(1210, 834) == 2647);
    assert(AoeLayoutHeight(1920, 1080) == 0 && AoeLayoutHeight(2778, 1284) == 0 && AoeLayoutHeight(0, 0) == 0);

    char *t = AoeLayoutFor("screen/screendefaultbackground.xaml", Background, 2880);
    assert(t && strcmp(t, "<Page>\n<Canvas Width=\"3840\" Height=\"2880\">\n<Rectangle Width=\"6826\" Height=\"2880\" Canvas.Left=\"-1493\"/>\n</Canvas></Page>") == 0);
    free(t);

    // A file the rules were not written for stays as it is, and so does one without rules.
    assert(!AoeLayoutFor("screen/screendefaultbackground.xaml", "<Page></Page>", 2880));
    char twice[1024];
    snprintf(twice, sizeof(twice), "%s%s", Background, Background);
    assert(!AoeLayoutFor("screen/screendefaultbackground.xaml", twice, 2880));
    assert(!AoeLayoutFor("screen/other.xaml", Background, 2880));

    // Pictures the game draws itself: every one of them, nothing else of the file.
    #define PICTURE(w, h) "{\"ViewPort\": {\"width\": 3840, \"height\": 2160},\r\n\"Image\": {\"width\": " w ",\r\n  \"height\": " h ", \"noclip\": true}}"
    t = AoeLayoutFor("widgetui/screenmainmenu.json", PICTURE("5120", "2160") PICTURE("5120", "2160"), 2880);
    assert(t && strcmp(t, PICTURE("6826", "2880") PICTURE("6826", "2880")) == 0);
    free(t);
    assert(!AoeLayoutFor("widgetui/screenmainmenu.json", PICTURE("5120", "2000"), 2880));
    assert(!AoeLayoutFor("widgetui/screenmainmenu.json", PICTURE("5120", "2160") "\"x\": 5120", 2880));
    assert(!AoeLayoutFor("widgetui/screenmainmenu.json", PICTURE("4000", "2160"), 2880));

    // Rules of a file are listed together, so that every file is changed once and completely.
    size_t files = 0;
    char f[80];
    for (const char *name; (name = AoeLayoutFile(files)); files++) {
        snprintf(f, sizeof(f), "%s", name);
        for (size_t i = 0; i < files; i++) assert(strcmp(AoeLayoutFile(i), f) != 0);
    }
    assert(files > 1);

    char value[32];
    AoeLayoutValue("100+9@", 5, 2880, value, sizeof(value));
    assert(strcmp(value, "164") == 0);
    AoeLayoutValue("100+9@", 5, 2160, value, sizeof(value));
    assert(strcmp(value, "100") == 0);
    puts("ok");
    return 0;
}
"""


class MenuLayoutTests(unittest.TestCase):
    @unittest.skipUnless(CC, "needs a C compiler")
    def test_layouts(self):
        with tempfile.TemporaryDirectory() as d:
            src, exe = Path(d) / "t.c", Path(d) / "t"
            src.write_text(PROGRAM)
            subprocess.run([CC, "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-g", "-fsanitize=address,undefined",
                            "-I", str(ROOT / "runtime/common"), str(src), "-o", str(exe)], check=True)
            r = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual((r.returncode, r.stdout.strip()), (0, "ok"), r.stderr)


if __name__ == "__main__":
    unittest.main()
