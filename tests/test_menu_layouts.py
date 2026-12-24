#!/usr/bin/env python3
"""Unit tests for the files changed on their way to the game: menus, texts, mods (compiles headers of runtime/common)."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CC = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")

PROGRAM = r"""
#define _GNU_SOURCE
#include <assert.h>
#include "MenuLayouts.h"
#include "TouchTexts.h"
#include "ModPanels.h"
#undef NDEBUG
static const char *Background = "<Page>\n<Canvas Width=\"3840\" Height=\"2160\">\n<Rectangle Width=\"5120\" Height=\"2160\" Canvas.Left=\"-640\"/>\n</Canvas></Page>";

int main(int argc, char **argv) {
    // A mod that brings panels for a match: its folder is shown to be empty, other folders are not.
    assert(argc == 2);
    char path[512];
    static const struct { const char *folder; bool hidden; } mods[] = {
        { "mods/subscribed/1_Panels/widgetui", true }, { "mods/subscribed/1_Panels/widgetui/textures/ingame", true },
        { "mods/subscribed/1_Panels", false }, { "mods/subscribed/1_Panels/resources", false }, { "mods/subscribed/1_Panels/widgetui2", false },
        { "mods/subscribed/2_Menu/widgetui", false }, { "mods/local/3/widgetui", false }, { "widgetui", false },
    };
    for (size_t i = 0; i < sizeof(mods) / sizeof(*mods); i++) {
        snprintf(path, sizeof(path), "%s/%s", argv[1], mods[i].folder);
        DIR *d = AoeOpenInsteadOfModPanels(path, argv[1]);
        assert((d != NULL) == mods[i].hidden);
        int n = 0;
        while (d && readdir(d)) n++;
        assert(!d || n == 2);
        if (d) closedir(d);
    }
    assert(!AoeOpenInsteadOfModPanels(NULL, argv[1]) && !AoeOpenInsteadOfModPanels(path, NULL));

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

    // The older screens. Their page starts in its middle and is enlarged; the picture behind is as large as
    // the page then. A screen that is enlarged less, or not at all, has a larger picture instead.
    #define PORT(x, y, at) "{\"ViewPort\": {\"xorigin\": " x ", \"yorigin\": " y ", \"width\": 3840, \"height\": 2160, \"alignment\": \"" at "\"}, "
    #define PICTURE(w, h) "\"Image\": {\"width\": " w ", \"height\": " h ", \"noclip\": true}"
    #define REST "\"Widgets\": [{\"ViewPort\": {\"xorigin\": 0, \"yorigin\": 0}}]"
    #define LISTS(line, high, back) "\"Name\": \"DropDownListBox\", \"height\": " high ", \"height\": " back ", \"linesize\": " line ", \"Name\": \"Other\", \"height\": 380, \"linesize\": 40, "
    t = AoeLayoutFor("widgetui/screenmapselection.json", PORT("0", "0", "TopLeft") REST PICTURE("5120", "2160") LISTS("40", "380", "380") LISTS("45", "530", "180") LISTS("52", "1200", "1100") LISTS("54", "380", "380") LISTS("40", "0", "0") LISTS("32", "900", "600"), 2880);
    assert(t && strcmp(t, PORT("1920", "1080", "CentreCentre") REST PICTURE("5120", "2160")
                       LISTS("72", "616", "616") LISTS("72", "764", "246") LISTS("72", "1060", "1060") LISTS("54", "380", "380") LISTS("40", "0", "0") LISTS("72", "1060", "1060")) == 0);
    free(t);
    t = AoeLayoutFor("widgetui/screenloadgame.json", "{\r\n \"ViewPort\" :\r\n {\t\"xorigin\": 0,\r\n\"yorigin\": 0, \"width\": 3840,\"height\": 2160, \"alignment\": \"TopLeft\"}, " REST PICTURE("5120", "2160"), 2880);
    assert(t && strstr(t, "{\r\n " "\"ViewPort\": {\"xorigin\": 1920") && strstr(t, PICTURE("5866", "2475")));   // 2880 / (1920 / 1650)
    free(t);
    t = AoeLayoutFor("widgetui/screenmainmenu.json", PORT("0", "0", "TopLeft") REST PICTURE("5120", "2160") PICTURE("5120", "2160"), 2880);
    assert(t && strcmp(t, PORT("0", "0", "TopLeft") REST PICTURE("6826", "2880") PICTURE("6826", "2880")) == 0);
    free(t);
    // Not written like the others: keeps its size, and its picture covers the screen.
    t = AoeLayoutFor("widgetui/screenmapselection.json", PORT("9", "0", "TopLeft") REST PICTURE("5120", "2160"), 2880);
    assert(t && strcmp(t, PORT("9", "0", "TopLeft") REST PICTURE("6826", "2880")) == 0);
    free(t);
    assert(!AoeLayoutFor("widgetui/screenmainmenu.json", PICTURE("5120", "2000"), 2880));
    assert(!AoeLayoutFor("widgetui/screenmainmenu.json", PICTURE("5120", "2160") "\"x\": 5120", 2880));
    assert(!AoeLayoutFor("widgetui/screenmainmenu.json", PICTURE("4000", "2160") LISTS("20", "380", "380") LISTS("400", "380", "380"), 2880));
    // The groups of a match get a line of their own, eleven of them and then the next one above it.
    char groups[6000], *to = groups;
    to += snprintf(to, 400, "{\"xopen\": 2404, \"Name\": \"Button1\", \"xorigin\": 5, \"Name\": \"GroupButtons\", \"Anchor\": {\"xorigin\": 590, \"yorigin\": 412, \"alignment\": \"TopRight\"}");
    for (int i = 0; i < 21; i++) to += snprintf(to, 200, ", {\"Name\": \"Button%d\", \"xorigin\": %d, \"yorigin\": %d}", i, i == 20 ? -80 : i % 5 * 80, -80 - i / 5 * 80);
    snprintf(to, 100, ", \"Name\": \"Button0\", \"xorigin\": 7, \"yorigin\": 8}");
    t = AoeLayoutFor("widgetui/commandpanel.json", groups, 2880);
    assert(t && strstr(t, "\"xorigin\": 5, \"Name\": \"GroupButtons\", \"Anchor\": {\"xorigin\": 1554, \"yorigin\": 381, "));
    assert(strstr(t, "\"Button0\", \"xorigin\": 0, \"yorigin\": -80}") && strstr(t, "\"Button10\", \"xorigin\": 800, \"yorigin\": -80}"));
    assert(strstr(t, "\"Button11\", \"xorigin\": 0, \"yorigin\": -160}") && strstr(t, "\"Button20\", \"xorigin\": 720, \"yorigin\": -160}, \"Name\": \"Button0\", \"xorigin\": 7, \"yorigin\": 8}"));
    free(t);
    assert(!AoeLayoutFor("widgetui/commandpanel.json", groups, 2400) && !AoeLayoutFor("widgetui/commandpanel.json", groups + 20, 2880));
    *strstr(groups, "\"Button9\"") = ' ';
    assert(!AoeLayoutFor("widgetui/commandpanel.json", groups, 2880));

    // The tech tree: its strip and the panel beside it reach the edges of the screen in three parts each.
    #define SPOT(x, y, w) "\"xorigin\": " x ", \"yorigin\": " y ",\n \"width\": " w ", \"height\": 2160"
    #define PIECE(name, look, port, image) "{\"Widget\": {\"Name\": \"" name "\", \"ViewPort\": {" port "}, \"Image\": {" image "}, \"StateMaterials\": {\"StateNormal\": {\n\"Material\": \"" look "\"}}"
    #define TREE(middle) "{\"Name\": \"ScreenTechTree\", \"Widgets\": [{\"Widget\": {\"Name\": \"Background\", \"Image\": {" SPOT("773.5", "1080", "17147") "}, \"Material\": \"None\", \"ChildWidgets\": [" \
        PIECE("BackgroundLeft", "BackgroundLeftTechTree", "", SPOT("281", "1080", "2240")) "}}, " PIECE("BackgroundRight", "BackgroundRightTechTree", "", SPOT("14600", "1080", "2240")) "}}, " \
        PIECE("BackgroundMiddle", "BackgroundMiddleTechTree", "", SPOT("1400", "1080", middle)) "}}]}}, " LISTS("50", "300", "300") \
        PIECE("BackgroundLeft", "BackgroundLeftTechTree", SPOT("-820", "0", "2510"), SPOT("0", "0", "2240")) "}}, " \
        PIECE("DisplayBox", "TechTreePanel", SPOT("100", "0", "1612"), "") ", \"ChildWidgets\": [{\"Widget\": {\"Name\": \"}\"}}]}}, " PIECE("CivIcon", "TechTreePanel", "", "") "}}]}"
    t = AoeLayoutFor("widgetui/screentechtree.json", TREE("13200"), 2880);
    assert(t && AoeLayoutCount(t, "\"Widget\": ") == 1 + 5 * 3 + 3 && AoeLayoutCount(t, "TechTreePanel") == 4 && AoeLayoutCount(t, "\"BlockFocus\": true") == 3);
    assert(AoeLayoutCount(t, "{") == AoeLayoutCount(t, "}") - 1 && strstr(t, "\"Name\": \"Background\"") && strstr(t, LISTS("72", "394", "394")));
    assert(strstr(t, "\"BackgroundMiddleAbove\", \"ViewPort\": {\"xorigin\": 1400, \"yorigin\": -360, \"width\": 13200, \"height\": 840, \"alignment\": \"TopLeft\"}, "
                     "\"Image\": {\"xorigin\": 0, \"yorigin\": 0, \"width\": 13200, \"height\": 3780, \"alignment\": \"TopLeft\"}, \"Wrap\": {\"width\": 1200, \"height\": 0}, "));
    assert(strstr(t, "\"BackgroundLeft\", \"ViewPort\": {\"xorigin\": -820, \"yorigin\": 480, \"width\": 2510, \"height\": 1080, \"alignment\": \"TopLeft\"}, "
                     "\"Image\": {\"xorigin\": 0, \"yorigin\": -480, \"width\": 2240, \"height\": 2160, "));
    assert(strstr(t, "\"DisplayPictureBelow\", \"ViewPort\": {\"xorigin\": 100, \"yorigin\": 1560, \"width\": 1612, \"height\": 960, \"alignment\": \"TopLeft\"}, "
                     "\"Image\": {\"xorigin\": 0, \"yorigin\": -2496, \"width\": 1612, \"height\": 3456, "));
    const char *box = strstr(t, "\"DisplayBox\"");
    assert(box && strstr(box, "\"Material\": \"None\"}}, \"ChildWidgets\": [{\"Widget\": {\"Name\": \"}\"}}]}}, {\"Widget\": {\"Name\": \"CivIcon\""));
    free(t);
    // Written another way, only its lists change.
    t = AoeLayoutFor("widgetui/screentechtree.json", TREE("13000"), 2880);
    assert(t && AoeLayoutCount(t, "\"Widget\": ") == 8 && !strstr(t, "Above") && strstr(t, LISTS("72", "394", "394")));
    free(t);
    assert(!AoeLayoutFor("widgetui/other.json", PICTURE("5120", "2160"), 2880));
    assert(AoePageZoom(1440, 2880) > 1.333 && AoePageZoom(1440, 2880) < 1.334 && AoePageZoom(1440, 2647) < 1.23);
    // Dialogs: as much as the screen has room for
    AoeGameDialog small = { 950, 1400, 0, true }, wide = { 2800, 800, 0, false }, high = { 900, 2500, 0, false };
    assert(AoeDialogZoom(&small, 2880) == 1.5 && AoeDialogZoom(&small, 2160) == 1 && AoeDialogZoom(&small, 1700) == 1 && AoeDialogZoom(&small, 2647) < 1.35);
    assert(AoeDialogZoom(&wide, 2880) < 1.33 && AoeDialogZoom(&high, 2880) == 1.12);
    assert(AoePageZoom(1650, 2880) < 1.17 && AoePageZoom(0, 2880) == 1 && AoePageZoom(1440, 2160) == 1 && AoePageZoom(1440, 1700) == 1);

    // Clicks become taps, and options about mouse buttons keep their names.
    static const char *say[][2] = {
        { "3085 \"Click where you want to unpack.\"", "3085 \"Tap where you want to unpack.\"" },
        { "3095 \"Click where you want to build the building.\"", "3095 \"Drag it into place, lift to build.\"" },
        { "3096 \"Click and drag where you want to build the wall.\"", "3096 \"Drag where you want to build the wall.\"" },
        { "1 \"To trade, click the Ship then right-click another Dock\"", "1 \"To trade, tap the Ship then tap another Dock\"" },
        { "2 \"<b>Toggle<b>\\nClick to toggle. Double-click it. Clicked\"", "2 \"<b>Toggle<b>\\nTap to toggle. Double-tap it. Clicked\"" },
        { "3 \"by clicking a Monk and RIGHT-clicking the relic, clicked.\"", "3 \"by tapping a Monk and tapping the relic, tapped.\"" },
        { "4 \"left-clicking selects, right-clicking commands\"", NULL }, { "5 \"One-Click Garrisoning\"", NULL },
        { "6 \"Right Click Garrison\" 7 \"Click-Drag Scrolling Button\"", NULL }, { "IDS_CLICK_A \"Alt Click Garrison\"", NULL },
        { "8 \"Villager Double-Click\" \"Clickers\" \"Right click to ban\"", NULL }, { "9 \"Nothing\"", NULL },
    };
    for (size_t i = 0; i < sizeof(say) / sizeof(*say); i++) {
        t = AoeTouchText(say[i][0], false);
        if (say[i][1] ? !t || strcmp(t, say[i][1]) : t != NULL) { printf("%s -> %s\n", say[i][0], t ? t : "unchanged"); return 1; }
        free(t);
    }

    // Hotkeys are for keyboards.
    static const char tip[] = "3 \"Click\" 4 \"(Hotkey: %s)\" 5 \"Turn Help On (Hotkey: F1)\"";
    t = AoeTouchText(tip, false);
    assert(t && strcmp(t, "3 \"Tap\" 4 \" \" 5 \"Turn Help On (Hotkey: F1)\"") == 0);
    free(t);
    t = AoeTouchText(tip, true);
    assert(t && strcmp(t, "3 \"Tap\" 4 \"(Hotkey: %s)\" 5 \"Turn Help On (Hotkey: F1)\"") == 0);
    free(t);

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
            for f in ("mods/subscribed/1_Panels/widgetui/CommandPanel.json", "mods/subscribed/1_Panels/widgetui/textures/ingame/a.png",
                      "mods/subscribed/2_Menu/widgetui/screenmainmenu.json", "widgetui/commandpanel.json"):
                (Path(d) / f).parent.mkdir(parents=True, exist_ok=True)
                (Path(d) / f).touch()
            subprocess.run([CC, "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-g", "-fsanitize=address,undefined",
                            "-I", str(ROOT / "runtime/common"), str(src), "-o", str(exe)], check=True)
            r = subprocess.run([str(exe), d], capture_output=True, text=True)
            self.assertEqual((r.returncode, r.stdout.strip()), (0, "ok"), r.stderr)


if __name__ == "__main__":
    unittest.main()
