// Drives the touch bridge without an iPad: fingers go in as AoeAct, the stand-in game notes what
// reaches it. Compiled and run by test_touch_model.py.
#include "simulator/StandInGame.h"

static char Notes[8000];
static int Failed;
static void standInNote(const char *line) {
    if (Notes[0]) strncat(Notes, " | ", sizeof(Notes) - strlen(Notes) - 1);
    strncat(Notes, line, sizeof(Notes) - strlen(Notes) - 1);
}
static void expect(int line, bool ok, const char *what) {
    if (ok) return;
    Failed++;
    printf("FAIL line %d: %s\n   got: %s\n", line, what, Notes);
}
#define CHECK(c) expect(__LINE__, (c), #c)
#define SEES(s) expect(__LINE__, strstr(Notes, s) != NULL, "should see: " s)
#define NOT(s) expect(__LINE__, strstr(Notes, s) == NULL, "should not see: " s)
#define ONLY(s) expect(__LINE__, strcmp(Notes, s) == 0, "should be only: " s)

static AoeGame G;
static AoeGameInput In;
static AoeActs UiIn;
static AoeCam Cam;
static AoeHand Hand;
static AoeUi Ui;
static double Now = 100;
static const double W = 1376, H = 1032;

static int keyAsked(int key) { return AoeUiKey(&G, &Ui, key); }
static void frames(int n) {
    for (int i = 0; i < n; i++) {
        Now += 1 / 60.0;
        AoeUiFrame(&G, &Ui, &UiIn, Now);
        UiIn.n = 0;
        AoeGameFrame(&G, View_, &Cam, &Hand, &In, Now);
        In.acts.n = 0;
    }
}
static void act(AoeActKind k, double x, double y, int count, int modifiers) {
    AoeActAdd(AoeActIsForMap(k) ? &In.acts : &UiIn, (AoeAct){ k, count, modifiers, { x / W, y / H }, Now });
}
static void fresh(uint8_t *unit, int mode) {
    frames(240);
    choose(unit);
    AOE_AT(int32_t, Game_, 0xa88) = mode;
    AOE_AT(int32_t, SettingNode, 0x14) = 1;
    AOE_AT(uint8_t, Screen_, 0xcd4) = 0;
    Notes[0] = 0;
}
static void command(int c) { act(AoeActCommand, 0, 0, c, 0); frames(1); }
static void touchAt(double x, double y, AoeZone zone) { act(AoeActTouch, x, y, zone, 0); }
// A finger on a menu: down, on to (x2, y2) in steps, up.
static void drag(double x, double y, double x2, double y2, int steps, bool rest) {
    touchAt(x, y, AoeZoneMenu);
    frames(1);
    for (int i = 1; i <= steps; i++) { act(AoeActSlide, x + (x2 - x) * i / steps, y + (y2 - y) * i / steps, 0, 0); frames(1); }
    if (rest) frames(10);
    act(AoeActRelease, x2, y2, 0, 0);
    frames(1);
}
static double offset(uint8_t *list) { return AOE_AT(float, list, list == Side_ ? 0x1d4 : 0x1e0); }
static bool close_(double a, double b, double by) { return fabs(a - b) <= by; }

// The panels of a match: fingers get larger ones where the screen has room, on top of the player's choice.
static void panelSize(void) {
    fresh(NULL, 0);
    CHECK(close_(AoePanelFit(2400, 1800), 1.5, 0.001) && AoePanelFit(3840, 2160) == 1 && AoePanelFit(3440, 1440) == 1);
    CHECK(close_(AoePanelFit(2420, 1668), 1.34, 0.01) && close_(AoePanelFit(1000, 1000), 1.5, 0.001) && AoePanelFit(0, 0) == 1);
    static const struct { float game, want; } ask[] = { { 1, 1.5f }, { 0.8f, 1.2f }, { 1.25f, 3840 / 2392.0f }, { 1, 1.5f } };
    AoePanelScale p = { 0 };
    float *at = AoePanelScaleAt(&G);
    for (size_t i = 0; i < sizeof(ask) / sizeof(*ask); i++) {
        *at = ask[i].game;                      // the player moves the slider in the options
        for (int n = 0; n < 3; n++) AoeFitPanels(&G, &p, 2400, 1800);
        CHECK(close_(*at, ask[i].want, 0.001));
    }
    AoeFitPanels(&G, &p, 3840, 2160);
    CHECK(*at == 1);                            // a screen as wide as a PC's: as the game has it
    // The list of scores: 360 units above the bottom, a line for every player.
    CHECK(AoeScoreTop(&G, 0.9375, 1800) == 0);
    Players = 8;
    CHECK(close_(AoeScoreTop(&G, 0.9375, 1800), 1800 - 794 * 0.9375, 0.01) && AoeScoreTop(&G, 0, 1800) == 0);
    Players = 0;
    *at = 0;
    AoeFitPanels(&G, &p, 2400, 1800);
    CHECK(*at == 0);                            // not set up yet
    *at = 1;
}

static void map(void) {
    fresh(NULL, 0);
    act(AoeActTap, UnitX, UnitY, 1, 0); frames(1); ONLY("select");
    act(AoeActTap, UnitX, UnitY, 2, 0); frames(1); SEES("select all of that kind");
    fresh(NULL, 0);
    act(AoeActTap, HouseX, HouseY, 2, 0); frames(1); ONLY("select");    // the game has nothing for a double tap here
    fresh(Knight, 0);
    act(AoeActTap, 500, 300, 1, 0); act(AoeActTap, 510, 300, 1, AoeShift); frames(1);
    ONLY("move to 500,300 | move to 510,300 shift");
    CHECK(AOE_AT(int32_t, SettingNode, 0x14) == 1);                     // the player's mouse setting
    fresh(Villager, 0);
    act(AoeActTap, HouseX, HouseY, 1, 0); frames(1); ONLY("select");
    CHECK(AOE_AT(void *, Player, 0x290) == House);
    fresh(House, 0);
    act(AoeActTap, 500, 300, 1, 0); frames(1); ONLY("deselect");
    fresh(Knight, 0);
    act(AoeActOrder, 500, 300, 1, AoeShift); frames(1); ONLY("order to 500,300 shift");

    // Box: from the first point to the last; let go without a result when it is broken off.
    fresh(NULL, 0);
    act(AoeActBox, 300, 200, 0, 0);
    for (int i = 0; i < 9; i++) { act(AoeActDrag, 300 + i * 20, 200 + i * 10, 0, 0); frames(1); }
    act(AoeActLift, 480, 300, 0, 0); frames(1);
    ONLY("box from 300,200 | box 300,200 to 480,300");
    CHECK(Hand == AoeHandFree);
    fresh(Knight, 0);
    act(AoeActBox, 300, 200, 0, AoeShift); act(AoeActDrag, 400, 300, 0, 0); frames(3);
    act(AoeActAbort, 400, 300, 0, 0); frames(1);
    ONLY("box from 300,200 shift | box dropped");
    CHECK(AOE_AT(int32_t, Player, 0x474) == 1 && AOE_AT(int32_t, View_, 0x218) == 0);
    act(AoeActLift, 400, 300, 0, 0); act(AoeActDrag, 1, 1, 0, 0); frames(1);
    ONLY("box from 300,200 shift | box dropped");                       // nothing left to end

    // Placing, walls, targets
    fresh(Villager, 7);
    act(AoeActTap, 500, 300, 1, 0); frames(1); ONLY("set down 500,300 | built 500,300");
    fresh(Villager, 0x15);
    act(AoeActPress, 300, 200, 0, 0); act(AoeActDrag, 350, 250, 0, 0); frames(1);
    act(AoeActLift, 400, 260, 0, 0); frames(1);
    ONLY("set down 300,200 | drag 350,250 | built 400,260");
    fresh(Knight, 0);
    command(AoeCmdAttackMove);
    AoeGameState s;
    AoeReadState(&G, View_, &Cam, &s);
    CHECK(s.inMatch && !s.menu && s.mode == AoeModeTarget && s.selection == AoeSelArmy && s.areas == 2);
    act(AoeActTap, 500, 300, 1, 0); frames(1); ONLY("attack move | set down 500,300 | target 500,300");
    fresh(Knight, 137);
    act(AoeActOrder, 1, 1, 1, 0); act(AoeActBox, 1, 1, 0, 0); frames(1); ONLY("");
    act(AoeActCancel, 0, 0, 0, 0); frames(1); ONLY("mode 0");
    CHECK(AOE_AT(int32_t, Player, 0x474) == 1);
    act(AoeActCancel, 0, 0, 0, 0); frames(1);
    CHECK(AOE_AT(int32_t, Player, 0x474) == 0);

    // Every command
    static const struct { int c; const char *want; } all[] = {
        { AoeCmdAttackMove, "attack move" }, { AoeCmdPatrol, "patrol" }, { AoeCmdGarrison, "garrison" }, { AoeCmdStop, "stop" },
        { AoeCmdTurn, "turn 1" }, { AoeCmdIdle, "idle 1" }, { AoeCmdAllIdle, "all idle" }, { AoeCmdTown, "go to 71 -1" },
        { AoeCmdAllTowns, "all of 71" }, { AoeCmdArmy, "visible army" }, { AoeCmdWholeArmy, "whole army" },
        { AoeCmdGroup + 1, "group 1" }, { AoeCmdGroup + 3, "group 3" }, { AoeCmdSetGroup + 1, "make group 1" }, { AoeCmdSetGroup + 3, "make group 3" },
    };
    for (size_t i = 0; i < sizeof(all) / sizeof(*all); i++) {
        fresh(Knight, 0);
        command(all[i].c);
        expect(__LINE__, strcmp(Notes, all[i].want) == 0, all[i].want);
    }

    // What was tapped while the game stood still does not go off later, but a box still ends.
    fresh(Knight, 0);
    act(AoeActTap, 500, 300, 1, 0); act(AoeActCommand, 0, 0, AoeCmdStop, 0); act(AoeActBox, 1, 1, 0, 0);
    Now += 2;
    frames(1); ONLY("");
    act(AoeActBox, 300, 200, 0, 0); frames(1);
    act(AoeActLift, 400, 300, 0, 0);
    Now += 2;
    frames(1); ONLY("box from 300,200 | box 300,200 to 400,300");
    // More than the queue holds: old wishes are dropped, the last ones arrive.
    fresh(Knight, 0);
    for (int i = 0; i < 100; i++) act(AoeActTap, i + 100, 300, 1, 0);
    frames(1); SEES("move to 199,300"); NOT("move to 100,300");
    // No scrolling at the screen edge while fingers are in use, and the setting survives.
    CHECK(AOE_AT(uint8_t, Prefs, 0x381) == 1);
    // A building being placed is drawn while it is pointed at. What a mouse does stays the game's business.
    CHECK(!pointed());
    In.pointing = true; frames(1); CHECK(pointed());
    In.pointing = false; frames(1); CHECK(!pointed());
    In.touch = false; AOE_AT(uint8_t, App_, 0x95) = 1; frames(1); CHECK(pointed());
    In.touch = true; frames(1); CHECK(!pointed());
}

static void menus(void) {
    // A tap: highlighted, down for one frame, up, and nothing stays behind.
    fresh(NULL, 0);
    Ui_.panelTakes = 0;
    touchAt(900, 700, AoeZoneMenu); frames(3); ONLY("");
    CHECK(Ui_.x == 900 && Ui_.y == 700);
    act(AoeActRelease, 900, 700, 0, 0); frames(1); ONLY("menu down 900,700");
    frames(1); ONLY("menu down 900,700 | menu up 900,700 | menu left alone");
    CHECK(Ui_.x < 0 && !Ui_.pressed);
    // Twice, a little off: the game gets the same spot.
    touchAt(906, 704, AoeZoneMenu); act(AoeActRelease, 906, 704, 0, 0); frames(3);
    SEES("menu left alone | menu down 900,700 | menu up 900,700 | menu left alone");
    // Where no menu takes input, nothing is searched for: that would light up the panels of the match.
    Ui_.menuTakes = 0; Ui_.panelTakes = 1;
    fresh(NULL, 0);
    touchAt(1125, 530, AoeZoneMenu); frames(1);
    CHECK(strstr(Notes, "panel at 1125,530") && !strstr(strstr(Notes, "panel at") + 1, "panel at"));
    act(AoeActRelease, 1125, 530, 0, 0); frames(3);
    Ui_.menuTakes = 1; Ui_.panelTakes = 0;

    // Right beside a button counts for the button; further away, and on it, the finger's own place.
    double near = 0.012 * PxH / Scale, far = 0.022 * PxH / Scale;
    double beside[][2] = { {1125, 530 + near * 0.8}, {1125, 500 - near * 0.8}, {1100 - far * 0.9, 515}, {1150 + far * 0.6, 500 - far * 0.6} };
    for (int i = 0; i < 4; i++) {
        fresh(NULL, 0);
        touchAt(beside[i][0], beside[i][1], AoeZoneMenu); frames(1);
        CHECK(Ui_.x >= 1100 && Ui_.x < 1150 && Ui_.y >= 500 && Ui_.y < 530);
        double x = Ui_.x, y = Ui_.y;
        act(AoeActRelease, beside[i][0], beside[i][1], 0, 0); frames(3);
        char down[64];
        snprintf(down, sizeof(down), "menu down %d,%d | menu up %d,%d", (int)lrint(x), (int)lrint(y), (int)lrint(x), (int)lrint(y));
        CHECK(strstr(Notes, down));
    }
    fresh(NULL, 0);
    touchAt(1125, 530 + far * 1.3, AoeZoneMenu); frames(1); CHECK(fabs(Ui_.y - (530 + far * 1.3)) < 1);
    act(AoeActLetGo, 1125, 560, 0, 0); frames(2);
    touchAt(1102, 528, AoeZoneMenu); frames(1); CHECK(fabs(Ui_.x - 1102) < 1 && fabs(Ui_.y - 528) < 1);
    act(AoeActLetGo, 1102, 528, 0, 0); frames(2);
    // Four taps within one frame are four presses.
    fresh(NULL, 0);
    for (int i = 0; i < 4; i++) { touchAt(700 + 90 * i, 800, AoeZoneMenu); act(AoeActRelease, 700 + 90 * i, 800, 0, 0); }
    frames(12);
    SEES("menu down 700,800 | menu up 700,800"); SEES("menu down 790,800 | menu up 790,800");
    SEES("menu down 880,800 | menu up 880,800"); SEES("menu down 970,800 | menu up 970,800");
    // Broken off, for example by leaving the app: nothing is pressed.
    fresh(NULL, 0);
    touchAt(900, 700, AoeZoneMenu); frames(2); act(AoeActLetGo, 900, 700, 0, 0); frames(3);
    ONLY("menu left alone");

    // The list moves with the finger, point for point, and presses nothing.
    fresh(NULL, 0);
    drag(200, 500, 200, 300, 20, true);
    CHECK(close_(offset(List_), 190, 0.6));         // the first 10 only decide what the finger means
    frames(200);
    CHECK(close_(offset(List_), 190, 0.6));         // it rested before the lift
    NOT("menu down");
    CHECK(Counts[0][0] == 1 && Counts[0][1] == 1);
    // Back past the top stops at the top.
    drag(200, 250, 200, 590, 10, true);
    CHECK(offset(List_) == 0);
    // Thrown: glides on, slows down, comes to rest, and gives the list back.
    drag(200, 500, 200, 300, 10, false);
    double at = offset(List_);
    frames(10);
    double a = offset(List_) - at;
    frames(10);
    double b = offset(List_) - at - a;
    CHECK(a > 40 && b > 0.5 * a && b < 0.9 * a);
    CHECK(Counts[0][1] == 2);
    // A finger stops it without pressing, and drags on from there.
    touchAt(200, 500, AoeZoneMenu); frames(2);
    at = offset(List_);
    frames(10);
    CHECK(offset(List_) == at);
    act(AoeActSlide, 200, 450, 0, 0); frames(8);
    CHECK(close_(offset(List_), at + 50, 0.6));
    act(AoeActRelease, 200, 450, 0, 0); frames(200);
    CHECK(close_(offset(List_), at + 50, 0.6));
    NOT("menu down");
    CHECK(Counts[0][1] == 1);
    // The list goes away while it glides: hands off.
    drag(200, 500, 200, 300, 10, false);
    frames(2);
    at = offset(List_);
    Counts[0][0] = 0; Counts[0][1]--;
    frames(5);
    CHECK(offset(List_) == at);
    SEES("freed 8");
    Counts[0][0] = Counts[0][1] = 1;

    // A list that counts in entries, one drawn at twice its size
    fresh(NULL, 0);
    drag(500, 500, 500, 300, 20, true);
    CHECK(close_(offset(Entries_), 190.0 / 40, 0.05));
    AOE_AT(float, List_, 0x1e0) = 0;
    drag(300, 700, 200, 700, 10, true);
    CHECK(close_(offset(Side_), 45, 0.4) && offset(List_) == 0);
    drag(200, 700, 200, 660, 4, true);              // the other way moves the list around it
    CHECK(close_(offset(List_), 30, 0.6) && close_(offset(Side_), 45, 0.4));
    NOT("menu down");

    // Slider and scroll bar take the finger from where it landed.
    fresh(NULL, 0);
    drag(750, 320, 900, 325, 3, false);
    frames(2);
    ONLY("menu down 750,320 | menu drag 800,322 | menu drag 850,324 | menu drag 900,325 | menu up 900,325 | menu left alone");
    fresh(NULL, 0);
    drag(390, 250, 390, 400, 3, false);
    frames(2);
    SEES("menu down 390,250"); SEES("menu up 390,400"); NOT("wheel");
    // No list and no slider: a sideways or resting finger presses, an upright one turns the wheel.
    fresh(NULL, 0);
    drag(900, 700, 1100, 705, 2, false); frames(2);
    SEES("menu down 900,700"); SEES("menu up 1100,705");
    fresh(NULL, 0);
    touchAt(900, 700, AoeZoneMenu); frames(20); ONLY("menu down 900,700");
    act(AoeActSlide, 950, 750, 0, 0); frames(1); act(AoeActRelease, 950, 750, 0, 0); frames(3);
    ONLY("menu down 900,700 | menu drag 950,750 | menu up 950,750 | menu left alone");
    fresh(NULL, 0);
    touchAt(200, 400, AoeZoneMenu); frames(30); ONLY("");       // resting on a list waits
    act(AoeActRelease, 200, 400, 0, 0); frames(3); SEES("menu down 200,400");
    fresh(NULL, 0);
    drag(900, 700, 900, 590, 11, false); frames(2);
    SEES("menu wheel -120 | menu wheel -120 | menu wheel -120 | menu left alone"); NOT("menu down");

    // Pencil above the glass
    fresh(NULL, 0);
    act(AoeActHover, 900, 700, 0, 0); frames(1);
    CHECK(Ui_.x == 900 && Ui_.y == 700);
    act(AoeActUnhover, 900, 700, 0, 0); frames(1);
    CHECK(Ui_.x < 0);

    // What the controls are told when they ask for the button and for Shift
    fresh(NULL, 0);
    CHECK(keyAsked(1) == 0 && keyAsked(0x10) == 0);
    act(AoeActTouch, 900, 700, AoeZoneMenu, AoeShift); frames(1);
    CHECK(keyAsked(1) == 0 && keyAsked(0x10) == -0x8000);
    act(AoeActRelease, 900, 700, 0, AoeShift); frames(1);
    CHECK(keyAsked(1) == -0x8000 && keyAsked(0x11) == 0);
    frames(1); SEES("menu up 900,700"); NOT("WITHOUT");
    CHECK(keyAsked(1) == 0 && keyAsked(0x10) == 0);
    touchAt(900, 700, AoeZoneMenu); frames(20); CHECK(keyAsked(1) == -0x8000);
    act(AoeActLetGo, 900, 700, 0, 0); frames(1); CHECK(keyAsked(1) == 0);

    // A video is skipped, and what is behind it is not pressed.
    fresh(NULL, 0);
    AOE_AT(void *, Program, 0) = Base + AoeAtMovie;
    touchAt(900, 700, AoeZoneMenu); act(AoeActRelease, 900, 700, 0, 0); frames(3);
    ONLY("video skipped");
    AOE_AT(void *, Program, 0) = NULL;
}

static void panels(void) {
    fresh(NULL, 0);
    Ui_.panelTakes = 1; Ui_.menuTakes = 0;
    // A button goes down with the finger, which may roll a little, and counts when it lifts. No tooltip flashes.
    touchAt(200, 900, AoeZonePanel); frames(1); ONLY("panel at 200,900 | panel down 200,900");
    act(AoeActSlide, 207, 903, 0, 0); frames(1);
    CHECK(Ui.quiet);
    act(AoeActRelease, 207, 903, 0, AoeShift); frames(3);
    ONLY("panel at 200,900 | panel down 200,900 | panel at 200,900 | panel up 200,900 shift | panel left alone");
    CHECK(Ui.quiet);
    // Slid off, it counts where it lifts
    fresh(NULL, 0);
    touchAt(200, 900, AoeZonePanel); act(AoeActSlide, 300, 900, 0, 0); act(AoeActRelease, 300, 900, 0, 0); frames(3);
    ONLY("panel at 200,900 | panel down 200,900 | panel at 300,900 | panel up 300,900 | panel left alone");
    // Resting reads the tooltip
    fresh(NULL, 0);
    touchAt(200, 900, AoeZonePanel); frames(10); CHECK(Ui.quiet); frames(30); CHECK(!Ui.quiet);
    act(AoeActLetGo, 200, 900, 0, 0); frames(2);
    ONLY("panel at 200,900 | panel down 200,900 | panel dropped");
    CHECK(!Ui_.panelPressed);
    act(AoeActTouch, 200, 900, AoeZonePanel, 0); act(AoeActRelease, 200, 900, 0, 0); frames(2); CHECK(Ui.quiet);
    act(AoeActHover, 200, 900, 0, 0); frames(1); CHECK(!Ui.quiet);          // the Pencil above a button reads it at once
    act(AoeActUnhover, 200, 900, 0, 0); frames(1);
    // Minimap: pressed as long as the finger is there
    fresh(NULL, 0);
    touchAt(1200, 900, AoeZoneMinimap); frames(1); ONLY("panel down 1200,900");
    act(AoeActSlide, 1220, 910, 0, 0); frames(1);
    act(AoeActRelease, 1220, 910, 0, 0); frames(3);
    ONLY("panel down 1200,900 | panel at 1220,910 | panel up 1220,910 | panel left alone");
    // Broken off, or a second finger before the first one's end arrived: never stuck.
    fresh(NULL, 0);
    touchAt(1200, 900, AoeZoneMinimap); frames(2); act(AoeActLetGo, 1200, 900, 0, 0); frames(2);
    CHECK(!Ui_.panelPressed);
    touchAt(1200, 900, AoeZoneMinimap); frames(2); touchAt(200, 900, AoeZonePanel); frames(2);
    act(AoeActLetGo, 200, 900, 0, 0); frames(2);
    CHECK(!Ui_.panelPressed);
    // Game menu key
    fresh(NULL, 0);
    act(AoeActGameMenu, 0, 0, 0, 0); frames(1); ONLY("game menu");
    AOE_AT(uint8_t, Screen_, 0xcd4) = 1;
    act(AoeActGameMenu, 0, 0, 0, 0); frames(1); ONLY("game menu");
    Ui_.menuTakes = 1;
}

int main(void) {
    Scale = 2; PxW = W * Scale; PxH = H * Scale;
    buildGame(calloc(1, 0x5b00000));
    G = standInGame();
    AOE_AT(void *, Base, AoeAtKeyQuery) = (void *)keyAsked;
    In.touch = true;
    map();
    panelSize();
    menus();
    panels();
    if (!Failed) puts("OK");
    return Failed != 0;
}
