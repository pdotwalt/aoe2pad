#pragma once
// The game's older screens: setting up a match, choosing a map, saved games, the editor's lists. They
// are laid out on a page of 3840 x 2160 in widgetui/*.json and drawn as large as a 16:9 picture
// allows, which leaves them small on an iPad with bars above and below. Their content keeps clear of
// the left and right edge, so on a squarer screen a page can be enlarged until its content fills it.
// MenuLayouts.h moves the origin of such a page to its middle, GameBridgePages.h does the scaling.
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
    { "screenmultiplayerlobbytransition", 0, 0 }, { "screenplayerprofileinspector", 0, 0 },
};
enum { AoeGamePageCount = sizeof(AoeGamePages) / sizeof(*AoeGamePages) };

// How much a page is enlarged on a screen that is `height` high at a width of 3840.
static inline double AoePageZoom(int reach, double height) {
    if (reach <= 0) return 1;
    double zoom = height / 2160, most = 1920.0 / reach;
    if (zoom > most) zoom = most;
    return zoom > 1.02 ? zoom : 1;
}
