#pragma once
// The game's older screens: setting up a match, choosing a map, saved games, the editor's lists. They
// are laid out on a page of 3840 x 2160 in widgetui/*.json and drawn as large as a 16:9 picture
// allows, which leaves them small on an iPad with bars above and below. Their content keeps clear of
// the left and right edge, so on a squarer screen a page can be enlarged until its content fills it.
// MenuLayouts.h moves the origin of such a page to its middle, GameBridgePages.h does the scaling.
#include <stdbool.h>

enum { AoeGroupRowPage = 2592 };        // height of a page from which on groups of units get their row

typedef struct {
    const char *name;       // file in widgetui
    int reach;              // how far the content goes from the middle, 0 = the page keeps its size
    unsigned methods;       // the screen's method table in the executable, see GameBridgeCore.h
} AoeGamePage;

static const AoeGamePage AoeGamePages[] = {
    { "screensingleplayercreate", 1440, 0x4a29fe0 }, { "screenmapselection", 1440, 0x4a21f40 },
    { "InstalledModsScreen", 1440, 0x4a1f518 }, { "MyModsScreen", 1440, 0x4a268c8 }, { "LeaderboardScreen", 1440, 0x4a1f740 },
    { "campaigneditor", 1440, 0x4a1b5d8 }, { "scenariobriefing", 1440, 0x4a29720 }, { "screenempirebrowser", 1440, 0x4a1d678 },
    { "screenempireinspector", 1440, 0x4a1dbd0 }, { "screenempireinvites", 1440, 0x4a1e1e0 }, { "screenhistory", 1440, 0x4a1ebe0 },
    { "screenhotkeymenu", 1440, 0x4a1ed60 }, { "screenloadgametransition", 1440, 0x4a1fd00 }, { "screenloadscenario", 1440, 0x4a1fe00 },
    { "screenloadscenariotransition", 1440, 0x4a202b0 }, { "screenmultiplayerbrowser", 1440, 0x4a22a78 },
    { "screenmultiplayerlobbyclient", 1440, 0x4a23a80 }, { "screenmultiplayerlobbyspectator", 1440, 0x4a25390 },
    { "screenoptions", 1440, 0x4a26ba8 }, { "screensavegame", 1440, 0x4a28ce8 }, { "screensavescenario", 1440, 0x4a291a0 },
    { "screenselectscenario", 1440, 0x4a29b20 }, { "screenmultiplayerlobbyhost", 1520, 0x4a24540 },
    { "screenachievements", 1540, 0x4a1aac0 }, { "screenmultiplayermatchmaking", 1600, 0x4a255b8 },
    { "screenloadgame", 1650, 0x4a1f940 }, { "screenrestoregame", 1650, 0x4a28680 },
    { "BrowseModsScreen", 0, 0 }, { "ScreenCredits", 0, 0 }, { "scenarioslideshow", 0, 0 }, { "screenmainmenu", 0, 0 },
    { "screenmultiplayerlobbytransition", 0, 0 }, { "screenplayerprofileinspector", 0, 0 }, { "screentechtree", 0, 0 },
};
enum { AoeGamePageCount = sizeof(AoeGamePages) / sizeof(*AoeGamePages) };

// Its dialogs, in the middle of the screen. In a match most of them follow the size of the panels, these do not.
typedef struct { int width, height; unsigned methods; bool keeps; } AoeGameDialog;     // keeps: fills an iPad already, only its scale is ours
static const AoeGameDialog AoeGameDialogs[] = {
    { 950, 1400, 0x4a147c8, true },                                 // menu of a match
    { 1280, 720, 0x4a175d8, false },                                // yes or no
    { 1560, 800, 0x4a13058, false }, { 1560, 800, 0x4a13158, false }, { 1560, 800, 0x4a13258, false }, { 1560, 800, 0x4a13358, false },
    { 1560, 800, 0x4a13458, false }, { 1560, 800, 0x4a13558, false }, { 1560, 800, 0x4a13658, false }, { 1560, 800, 0x4a13758, false },
    { 1820, 1180, 0x4a13958, false }, { 1820, 1233, 0x4a14390, false }, { 1660, 1200, 0x4a12d58, false },      // clans
    { 1660, 1160, 0x4a152b8, false }, { 1660, 1160, 0x4a153b8, false }, { 1280, 720, 0x4a15ee0, false },       // lobby
    { 1280, 720, 0x4a16068, false }, { 1464, 800, 0x4a16668, false }, { 1280, 720, 0x4a16868, false },
    { 1280, 800, 0x4a16968, false }, { 1830, 1310, 0x4a17268, false },
};
enum { AoeGameDialogCount = sizeof(AoeGameDialogs) / sizeof(*AoeGameDialogs) };

// How much a page is enlarged on a screen that is `height` high at a width of 3840.
static inline double AoePageZoom(int reach, double height) {
    if (reach <= 0) return 1;
    double zoom = height / 2160, most = 1920.0 / reach;
    if (zoom > most) zoom = most;
    return zoom > 1.02 ? zoom : 1;
}

// The same for a dialog: half as large again on an iPad, as the panels of a match are.
static inline double AoeDialogZoom(const AoeGameDialog *d, double height) {
    double zoom = 1 + 1.5 * (height / 2160 - 1), wide = 3700.0 / d->width, high = (height - 80) / d->height;
    if (zoom > wide) zoom = wide;
    if (zoom > high) zoom = high;
    return zoom > 1.5 ? 1.5 : zoom > 1.02 ? zoom : 1;
}
