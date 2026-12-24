#pragma once
// The game draws its menus on a 3840 x 2160 page, so an iPad shows them between two black bars. The
// layouts are files the game reads at the start. Here they are changed on their way to the game:
// the page gets the shape of the screen, and buttons the size of a finger. The files themselves stay
// as they are; a changed copy goes into the caches (DataTreeIndex.h hands it out).
//
// A rule names a text of the file and how often it has to be there. When the game was updated and one
// does not fit any more, the whole file stays the original.
//
// In the new text, @a+b@ is a plus b percent of the added height, @H@ the page's height, @W@ and @L@
// width and left edge of the background that covers it.
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "GamePages.h"

enum { AoePageWidth = 3840, AoePageHeight = 2160, AoeBackgroundWidth = 5120 };

typedef struct { const char *file, *find, *put; int times; } AoeLayoutRule;

#define AOE_LARGER "<Grid.LayoutTransform><ScaleTransform ScaleX=\"1.25\" ScaleY=\"1.25\" /></Grid.LayoutTransform>"
#define AOE_BACKDROP "<Canvas Width=\"3840\" Height=\"@H@\" x:Name=\"CanvasPage\"><Rectangle Fill=\"Black\" Width=\"3840\" Height=\"@H@\" />" \
    "<Image Source=\"{Binding ElementName=ImageBackground, Path=Source}\" Width=\"@W@\" Height=\"@H@\" Canvas.Left=\"@L@\" Opacity=\"0.35\" />"
static const AoeLayoutRule AoeLayoutRules[] = {
    // Behind all menus
    { "screen/screendefaultbackground.xaml", "<Canvas Width=\"3840\" Height=\"2160\"", "<Canvas Width=\"3840\" Height=\"@H@\"", 1 },
    { "screen/screendefaultbackground.xaml", "Width=\"5120\" Height=\"2160\" Canvas.Left=\"-640\"", "Width=\"@W@\" Height=\"@H@\" Canvas.Left=\"@L@\"", 1 },
    { "screen/screenmainmenubackground.xaml", "<Canvas Width=\"3840\" Height=\"2160\"", "<Canvas Width=\"3840\" Height=\"@H@\"", 1 },
    { "screen/screenmainmenubackground.xaml", "Width=\"5120\" Height=\"2160\"", "Width=\"@W@\" Height=\"@H@\"", 1 },
    { "screen/screenmainmenubackground.xaml", "Value=\"-640\"", "Value=\"@L@\"", 2 },

    // Main menu
    { "screen/screensimplemainmenu.xaml", "Height=\"2160\"", "Height=\"@H@\"", 16 },
    { "screen/screensimplemainmenu.xaml", "<RowDefinition Height=\"367\"", "<RowDefinition Height=\"@367+9@\"", 1 },
    { "screen/screensimplemainmenu.xaml", "Height=\"325\"", "Height=\"@325+9@\"", 7 },
    { "screen/screensimplemainmenu.xaml", "Height=\"264\"", "Height=\"@264+10@\"", 3 },
    { "screen/screensimplemainmenu.xaml", "Property=\"Height\" Value=\"264\"", "Property=\"Height\" Value=\"@264+10@\"", 1 },
    { "screen/screensimplemainmenu.xaml", "Style=\"{StaticResource ButtonLarge}\"", "Style=\"{StaticResource ButtonLarge}\" Height=\"@100+9@\"", 8 },
    // An iPad app is left with a swipe, not with a button.
    { "screen/screensimplemainmenu.xaml", "TextLocale=\"9207\"", "MaxHeight=\"0\" TextLocale=\"9207\"", 1 },
    { "screen/screensimplemainmenu.xaml", "MaxWidth=\"900\" x:Name=\"BuildLabel\"", "MaxWidth=\"900\" Opacity=\"0.5\" FontSize=\"30\" x:Name=\"BuildLabel\"", 1 },
    { "screen/screensimplemainmenu.xaml", "Source=\".\\..\\panel\\panelplayerlogin.xaml\" />",
      "Source=\".\\..\\panel\\panelplayerlogin.xaml\" RenderTransformOrigin=\"1,0\"><local:Age2Frame.RenderTransform>"
      "<ScaleTransform ScaleX=\"1.3\" ScaleY=\"1.3\" /></local:Age2Frame.RenderTransform></local:Age2Frame>", 1 },
    { "screen/screensimplemainmenu.xaml", "<Grid x:Name=\"Carousel\" Canvas.Right=\"32\" Canvas.Bottom=\"180\" />",
      "<Grid x:Name=\"Carousel\" Canvas.Right=\"32\" Canvas.Bottom=\"120\" RenderTransformOrigin=\"1,1\"><Grid.RenderTransform>"
      "<ScaleTransform ScaleX=\"1.3\" ScaleY=\"1.3\" /></Grid.RenderTransform></Grid>", 1 },
    { "panel/panelplayerlogin.xaml", "Height=\"2160\"", "Height=\"@H@\"", 4 },
    { "panel/panelevents.xaml", "Height=\"2160\"", "Height=\"@H@\"", 2 },
    { "panel/panelevents.xaml", "Canvas.Top=\"280\"", "Canvas.Top=\"370\"", 1 },

    // Pictures with places to tap on them keep their shape; above and below, a dark copy fills the screen.
    { "screen/screencampaignscenarioselection.xaml", "<Canvas Width=\"3840\" Height=\"2160\" x:Name=\"CanvasPage\">", AOE_BACKDROP, 1 },
    { "screen/screencampaignscenarioselection.xaml", "<Image x:Name=\"ImageBackground\" ", "<Image x:Name=\"ImageBackground\" Canvas.Top=\"@0+50@\" ", 1 },
    { "screen/screencampaignscenarioselection.xaml", "<Grid Width=\"3840\" Height=\"2160\">", "<Grid Width=\"3840\" Height=\"2160\" Canvas.Top=\"@0+50@\">", 1 },
    { "screen/screencampaignscenarioselection.xaml", "x:Name=\"ribbon\" Width=\"1000\" Height=\"2160\"", "x:Name=\"ribbon\" Width=\"1000\" Height=\"@H@\" Canvas.Top=\"-@0+50@\"", 1 },
    { "screen/screenartofwar.xaml", "<Canvas Width=\"3840\" Height=\"2160\" x:Name=\"CanvasPage\">", AOE_BACKDROP, 1 },
    { "screen/screenartofwar.xaml", "<Image x:Name=\"ImageBackground\" ", "<Image x:Name=\"ImageBackground\" Canvas.Top=\"@0+50@\" ", 1 },
    { "screen/screenartofwar.xaml", "<Grid Width=\"3840\" Height=\"2160\">", "<Grid Width=\"3840\" Height=\"2160\" Canvas.Top=\"@0+50@\">", 1 },
    { "screen/screenartofwar.xaml", "x:Name=\"ribbon\" Width=\"1000\" Height=\"2160\"", "x:Name=\"ribbon\" Width=\"1000\" Height=\"@H@\" Canvas.Top=\"-@0+50@\"", 1 },
    { "screen/screenhistoricalbattlesselection.xaml", "<Canvas Width=\"3840\" Height=\"2160\" x:Name=\"CanvasPage\">", AOE_BACKDROP, 1 },
    { "screen/screenhistoricalbattlesselection.xaml", "<Image x:Name=\"ImageBackground\" ", "<Image x:Name=\"ImageBackground\" Canvas.Top=\"@0+50@\" ", 1 },
    { "screen/screenhistoricalbattlesselection.xaml", "<Grid Width=\"3840\" Height=\"2160\">", "<Grid Width=\"3840\" Height=\"2160\" Canvas.Top=\"@0+50@\">", 1 },
    { "screen/screenhistoricalbattlesselection.xaml", "x:Name=\"ribbon\" Width=\"1000\" Height=\"2160\"", "x:Name=\"ribbon\" Width=\"1000\" Height=\"@H@\" Canvas.Top=\"-@0+50@\"", 1 },

    // Drop-down lists, everywhere
    { "systemresourcescombobox.xaml", "MaxDropDownHeight\" Value=\"800\"", "MaxDropDownHeight\" Value=\"1200\"", 5 },
    { "systemresourcescombobox.xaml", "<ContentPresenter />", "<ContentPresenter Margin=\"0,16\" />", 1 },
    { "systemresourcescombobox.xaml", "Height=\"80\"", "Height=\"@80+5@\"", 3 },

    // Skirmish
    { "screen/ScreenSinglePlayerCreate.xaml", "Height=\"2160\" Width=\"3840\" Source=", "Height=\"2160.0\" Width=\"3840\" Source=", 1 },
    { "screen/ScreenSinglePlayerCreate.xaml", "Height=\"2160\"", "Height=\"@H@\"", 3 },
    { "screen/ScreenSinglePlayerCreate.xaml", "<RowDefinition Height=\"1086\"/>", "<RowDefinition Height=\"@1086+62@\"/>", 1 },
    { "screen/ScreenSinglePlayerCreate.xaml", "Height=\"105\"", "Height=\"@105+4@\"", 4 },
    { "SystemResourcesCreatePlayerItem.xaml", "Height=\"66\"", "Height=\"@66+6@\"", 7 },
    { "SystemResourcesCreatePlayerItem.xaml", "<RowDefinition Height=\"10\"/>", "<RowDefinition Height=\"@10+1@\"/>", 1 },
    { "SystemResourcesCreatePlayerItem.xaml", "Height=\"50\"", "Height=\"@50+6@\"", 2 },
    { "SystemResourcesCreatePlayerItem.xaml", "Height=\"60\"", "Height=\"@60+6@\"", 1 },
    { "SystemResourcesCreatePlayerItem.xaml", "x:Name=\"PlayerNameComboBox\"", "x:Name=\"PlayerNameComboBox\" Height=\"@60+6@\"", 1 },
    { "tab/tabsingleplayercreategamesettings.xaml", "Margin=\"0,0,0,20\"", "Margin=\"0,0,0,@20+2@\"", 18 },
    { "tab/tabsingleplayercreatemapsettings.xaml", "Margin=\"0,0,0,20\"", "Margin=\"0,0,0,@20+2@\"", 6 },
    { "tab/tabsingleplayercreatemapsettings.xaml", "Height=\"66\"", "Height=\"@66+7@\"", 3 },

    // Dialogs, a quarter larger
    { "dialog/dialogingamemenu.xaml", "<Grid MinWidth=\"1100\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">",
      "<Grid MinWidth=\"1100\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">" AOE_LARGER, 1 },
    { "dialog/dialogsimplesettingsmenu.xaml", "<Grid MinWidth=\"1100\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">",
      "<Grid MinWidth=\"1100\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">" AOE_LARGER, 1 },
    { "dialog/dialogyesnoboxgeneral.xaml", "<Grid MinWidth=\"950\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">",
      "<Grid MinWidth=\"950\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">" AOE_LARGER, 1 },
    { "dialog/dialognoyesboxgeneral.xaml", "<Grid MinWidth=\"950\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">",
      "<Grid MinWidth=\"950\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">" AOE_LARGER, 1 },
    { "dialog/dialogsimplesingleplayer.xaml", "<Grid MinWidth=\"1200\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">",
      "<Grid MinWidth=\"1200\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">" AOE_LARGER, 1 },
    { "dialog/dialogsimplesingleplayer.xaml", "<Canvas Width=\"2200\" Height=\"2160\">", "<Canvas Width=\"2760\" Height=\"2160\">", 1 },
    { "dialog/dialogsimplesingleplayer.xaml", "<Grid Height=\"2160\" Width=\"2160\">", "<Grid Height=\"2160\" Width=\"2720\">", 1 },
    { "dialog/dialogsimplelearntoplay.xaml", "<Grid MinWidth=\"1200\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">",
      "<Grid MinWidth=\"1200\" MinHeight=\"100\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\">" AOE_LARGER, 1 },
    { "dialog/dialogsimplelearntoplay.xaml", "<Canvas Width=\"2200\" Height=\"2160\">", "<Canvas Width=\"2760\" Height=\"2160\">", 1 },
    { "dialog/dialogsimplelearntoplay.xaml", "<Grid Height=\"2160\" Width=\"2160\">", "<Grid Height=\"2160\" Width=\"2720\">", 1 },
};

#undef AOE_LARGER

// The older screens (GamePages.h) are files in widgetui, all written the same way.
#define AOE_PAGES "widgetui/"

// Height of the page for a screen, or 0 when the game's own page fits.
static int AoeLayoutHeight(double width, double height) {
    double w = width > height ? width : height, h = width > height ? height : width;
    int page = w > 0 ? (int)(AoePageWidth * h / w + 0.5) : 0;
    return page > AoePageHeight + 20 && page <= AoePageWidth ? page : 0;
}

static int AoeLayoutCount(const char *text, const char *find) {
    int n = 0;
    for (const char *p = text; (p = strstr(p, find)); p += strlen(find)) n++;
    return n;
}

static void AoeLayoutValue(const char *name, size_t len, int page, char *out, size_t size) {
    int width = AoeBackgroundWidth * page / AoePageHeight;
    if (len == 1 && *name == 'H') snprintf(out, size, "%d", page);
    else if (len == 1 && *name == 'W') snprintf(out, size, "%d", width);
    else if (len == 1 && *name == 'L') snprintf(out, size, "%d", (AoePageWidth - width) / 2);
    else {
        int base = 0, percent = 0;
        sscanf(name, "%d+%d@", &base, &percent);
        snprintf(out, size, "%d", base + (page - AoePageHeight) * percent / 100);
    }
}

// The end of `pattern` in the text at p, or NULL. A blank in the pattern stands for any space or none.
static const char *AoeMatch(const char *p, const char *pattern) {
    for (; *pattern; pattern++) {
        if (*pattern == ' ') p += strspn(p, " \t\r\n");
        else if (*p++ != *pattern) return NULL;
    }
    return p;
}

// Behind these screens lies a picture of 5120 x 2160 around the middle of the page. All of them as high
// as the page, in a new text; NULL when there is none, or one that is not written the usual way.
static char *AoePictureFor(const char *text, int page) {
    int pictures = AoeLayoutCount(text, "5120");
    size_t size = strlen(text) + 1;                 // enough, the new numbers are no longer
    char *out = pictures ? malloc(size) : NULL, *to = out;
    if (!out) return NULL;
    for (const char *p = text;;) {
        const char *hit = strstr(p, "\"width\": 5120"), *end = hit ? AoeMatch(hit, "\"width\": 5120, \"height\": 2160") : NULL;
        if (!hit) { strcpy(to, p); break; }
        if (!end) { free(out); return NULL; }
        memcpy(to, p, (size_t)(hit - p));
        to += hit - p;
        to += snprintf(to, size - (size_t)(to - out), "\"width\": %d, \"height\": %d", AoeBackgroundWidth * page / AoePageHeight, page);
        p = end;
        pictures--;
    }
    if (pictures == 0) return out;
    free(out);
    return NULL;
}

// The same page with its origin in the middle, from where it can be enlarged. By itself this changes
// nothing on screen. NULL when the page does not start as all of them do.
static char *AoeCentredPage(const char *text) {
    static const char Centre[] = "\"ViewPort\": {\"xorigin\": 1920, \"yorigin\": 1080, \"width\": 3840, \"height\": 2160, \"alignment\": \"CentreCentre\"";
    const char *first = strstr(text, "\"ViewPort\""), *widgets = strstr(text, "\"Widgets\"");
    const char *end = first && widgets && first < widgets ? AoeMatch(first,
        "\"ViewPort\" : { \"xorigin\" : 0, \"yorigin\" : 0, \"width\" : 3840, \"height\" : 2160, \"alignment\" : \"TopLeft\"") : NULL;
    char *out = end ? malloc(strlen(text) + sizeof(Centre)) : NULL;
    if (!out) return NULL;
    memcpy(out, text, (size_t)(first - text));
    strcpy(out + (first - text), Centre);
    strcat(out + (first - text), end);
    return out;
}

// The number after "what": between p and end, and where it is; -1 when there is none.
static int AoeNumber(const char *p, const char *end, const char *what, const char **at) {
    char find[40];
    snprintf(find, sizeof(find), "\"%s\": ", what);
    p = strstr(p, find);
    if (!p || p >= end) return -1;
    *at = p + strlen(find);
    return **at >= '0' && **at <= '9' ? atoi(*at) : -1;
}

// Drop-down lists have rows of 32 to 53 units. Each is as high as a finger in a new text, with as many rows
// as before: the list gives its height, what lies behind it once more, and then that of a row. NULL when
// there is nothing to change.
static char *AoeTallerRows(const char *text) {
    enum { Row = 72, Between = 2, Edges = 16, Most = 14 };
    static const char List[] = "\"Name\": \"DropDownListBox\"";
    size_t room = strlen(text) + 8 * (size_t)AoeLayoutCount(text, List) + 1;
    char *out = malloc(room), *to = out;
    bool changed = false;
    if (!out) return NULL;
    const char *p = text, *next = strstr(text, List);
    while (next) {
        const char *list = next + sizeof(List) - 1, *at[3];
        next = strstr(list, List);
        const char *end = next ? next : list + strlen(list);
        int size = AoeNumber(list, end, "linesize", &at[2]);
        int box = size >= 32 && size <= 53 ? AoeNumber(list, at[2], "height", &at[0]) : -1, back = box > 0 ? AoeNumber(at[0], at[2], "height", &at[1]) : -1;
        if (box < 100 || back < 100 || box > 1200 || back > 1200) continue;
        int was[3] = { box, back, size };
        for (int i = 0; i < 3; i++) {
            int rows = (was[i] - Edges) / (size + Between);
            memcpy(to, p, (size_t)(at[i] - p));
            to += at[i] - p;
            to += snprintf(to, room - (size_t)(to - out), "%d", i == 2 ? Row : (rows < Most ? rows : Most) * (Row + Between) + Edges + 8);
            p = at[i] + strspn(at[i], "0123456789");
        }
        changed = true;
    }
    memcpy(to, p, strlen(p) + 1);
    if (changed) return out;
    free(out);
    return NULL;
}

// The tech tree is a strip of parchment, 2160 units high, and the panel at its left another. On a squarer
// screen both reach its edges: their uppermost and lowest parts, up to the joints, are drawn that much
// longer. The ages in the middle stay in line with the buildings and units on them.
typedef struct { const char *name, *was, *material, *piece, *more; int x, width, reach; } AoeTreePicture;
static const AoeTreePicture AoeTreePictures[] = {
    { "BackgroundLeft", "\"xorigin\": 281, \"yorigin\": 1080, \"width\": 2240, \"height\": 2160", "BackgroundLeftTechTree", "BackgroundLeft", "", -839, 2240, 2240 },
    { "BackgroundRight", "\"xorigin\": 14600, \"yorigin\": 1080, \"width\": 2240, \"height\": 2160", "BackgroundRightTechTree", "BackgroundRight", "", 14600, 2240, 2240 },
    { "BackgroundMiddle", "\"xorigin\": 1400, \"yorigin\": 1080, \"width\": 13200, \"height\": 2160", "BackgroundMiddleTechTree", "BackgroundMiddle",
      ", \"Wrap\": {\"width\": 1200, \"height\": 0}", 1400, 13200, 13200 },
    { "BackgroundLeft", "\"xorigin\": -820, \"yorigin\": 0, \"width\": 2510, \"height\": 2160", "BackgroundLeftTechTree", "BackgroundLeft",
      ", \"ZPlaneLocalOffset\": -1, \"BlockFocus\": true", -820, 2240, 2510 },
    // This one also holds the text: it stays, without its picture.
    { "DisplayBox", "\"xorigin\": 100, \"yorigin\": 0, \"width\": 1612, \"height\": 2160", "TechTreePanel", "DisplayPicture", "", 100, 1612, 1612 },
};
enum { AoeTreePictureCount = sizeof(AoeTreePictures) / sizeof(*AoeTreePictures) };

// The first place between p and end where the pattern matches (AoeMatch), or NULL.
static const char *AoeFind(const char *p, const char *end, const char *pattern) {
    for (; p < end; p++) if (*p == *pattern && AoeMatch(p, pattern)) return p;
    return NULL;
}

// The widget with this name, from its brace to the one that closes it; false when there is none.
static bool AoeWidgetNamed(const char *text, const char *name, const char **from, const char **to) {
    char find[64];
    snprintf(find, sizeof(find), "\"Name\": \"%s\"", name);
    const char *p = AoeFind(text, text + strlen(text), find);
    while (p && p > text && !AoeMatch(p, "{ \"Widget\"")) p--;
    if (!p || p == text) return false;
    *from = p;
    int deep = 0;
    for (bool quoted = false; *p; p++) {
        if (*p == '"') quoted = !quoted;
        else if (!quoted && *p == '{') deep++;
        else if (!quoted && *p == '}' && --deep == 0) { *to = p + 1; return true; }
    }
    return false;
}

// The three parts of a picture for a page this high. A widget shows of its picture what lies inside of it.
static int AoeTreePieces(const AoeTreePicture *t, int page, char *to, size_t room) {
    static const char *const names[] = { "Above", "", "Below" };
    const double High = 2160, Upper = 480, Lower = 1560, over = (page - High) / 2;      // inside the first and the last age
    const double from[] = { -over, Upper, Lower, High + over };
    int n = 0;
    for (int i = 0; i < 3; i++) {
        double high = High * (i == 0 ? 1 + over / Upper : i == 2 ? 1 + over / (High - Lower) : 1);
        double y = i == 0 ? 0 : i == 1 ? -Upper : from[3] - high - Lower;
        n += snprintf(to + n, room - (size_t)n, "%s{\"Widget\": {\"Type\": \"Base\", \"Name\": \"%s%s\", \"ViewPort\": {\"xorigin\": %d, \"yorigin\": %.6g, "
                      "\"width\": %d, \"height\": %.6g, \"alignment\": \"TopLeft\"}, \"Image\": {\"xorigin\": 0, \"yorigin\": %.6g, \"width\": %d, \"height\": %.6g, "
                      "\"alignment\": \"TopLeft\"}%s, \"StateMaterials\": {\"StateNormal\": {\"Material\": \"%s\"}}}}", i ? ", " : "", t->piece, names[i],
                      t->x, from[i], t->reach, from[i + 1] - from[i], y, t->width, high, t->more, t->material);
    }
    return n;
}

static char *AoeTreeBackdrop(const char *text, int page) {
    enum { Room = 2000 };                           // for the parts of one picture
    size_t room = strlen(text) + Room * AoeTreePictureCount;
    char *out = AoeFind(text, text + strlen(text), "\"Name\": \"ScreenTechTree\"") ? malloc(room) : NULL, *to = out;
    if (!out) return NULL;
    const char *p = text;
    for (int i = 0; i < AoeTreePictureCount; i++) {
        const AoeTreePicture *t = &AoeTreePictures[i];
        const char *from, *end, *look = NULL;
        char find[64];
        snprintf(find, sizeof(find), "\"Material\": \"%s\"", t->material);
        if (AoeWidgetNamed(p, t->name, &from, &end) && AoeFind(from, end, t->was)) look = AoeFind(from, end, find);
        if (!look) { free(out); return NULL; }
        memcpy(to, p, (size_t)(from - p));
        to += from - p;
        to += AoeTreePieces(t, page, to, Room);
        p = end;
        if (strcmp(t->name, t->piece) == 0) continue;
        to += snprintf(to, room - (size_t)(to - out), ", %.*s\"Material\": \"None\"", (int)(look - from), from);
        p = AoeMatch(look, find);
    }
    strcpy(to, p);
    return out;
}

// In a match, the groups of units and the button that makes one stand between the panel of commands and the
// map. A squarer screen has no room there, they would cover the corner of the map. They get a line of their
// own along the lower edge of the panel, below what it tells about units. NULL when it is another file.
static char *AoeGroupRow(const char *text) {
    enum { Groups = 21, InRow = 11, Size = 80, Left = 850, Top = 301, Right = 2404 };    // Right: "xopen"
    size_t room = strlen(text) + 16 * (Groups + 1) + 1;
    const char *p = text, *from = strstr(text, "\"Name\": \"GroupButtons\"");
    if (!from || !strstr(text, "\"xopen\": 2404") || !strstr(from, "\"alignment\": \"TopRight\"")) return NULL;
    char *out = malloc(room), *to = out;
    for (int i = -1; out && i < Groups; i++) {
        char name[40];
        snprintf(name, sizeof(name), "\"Name\": \"Button%d\"", i);
        if (i >= 0) from = strstr(from, name);
        for (int y = 0; y < 2; y++) {
            static const char *const what[] = { "\"xorigin\": ", "\"yorigin\": " };
            const char *at = from ? strstr(from, what[y]) : NULL;
            if (!at || at - from > 400) { free(out); return NULL; }
            at += strlen(what[y]);
            memcpy(to, p, (size_t)(at - p));
            to += at - p;
            int put = i < 0 ? (y ? Top + Size : Right - Left) : y ? -Size * (1 + i / InRow) : i % InRow * Size;
            to += snprintf(to, room - (size_t)(to - out), "%d", put);
            p = from = at + strspn(at, "-0123456789");
        }
    }
    if (out) memcpy(to, p, strlen(p) + 1);
    return out;
}

// One of the older screens for a page this high, to be freed; NULL when nothing changes.
static char *AoeOldScreenFor(const AoeGamePage *g, const char *original, int page) {
    double zoom = AoePageZoom(g->reach, page);
    char *text = zoom > 1 ? AoeCentredPage(original) : NULL;
    int cover = (int)(page / (text ? zoom : 1) + 0.999);
    bool changed = text != NULL;
    if (!text && !(text = strdup(original))) return NULL;
    for (int i = 0; i < 3; i++) {
        char *better = i == 0 ? (cover > AoePageHeight ? AoePictureFor(text, cover) : NULL) : i == 1 ? AoeTallerRows(text) : AoeTreeBackdrop(text, page);
        if (better) { free(text); text = better; changed = true; }
    }
    if (changed) return text;
    free(text);
    return NULL;
}

// The layout for a page this high, to be freed; NULL when there is nothing to change or the file is
// not the one the rules were written for.
static char *AoeLayoutFor(const char *file, const char *original, int page) {
    char *text = NULL;
    size_t pages = sizeof(AOE_PAGES) - 1;
    if (strcmp(file, AOE_PAGES "commandpanel.json") == 0) return page >= AoeGroupRowPage ? AoeGroupRow(original) : NULL;
    if (strncmp(file, AOE_PAGES, pages) == 0) {
        for (int i = 0; i < AoeGamePageCount; i++) {
            size_t n = strlen(AoeGamePages[i].name);
            if (strncmp(file + pages, AoeGamePages[i].name, n) == 0 && file[pages + n] == '.') return AoeOldScreenFor(&AoeGamePages[i], original, page);
        }
        return NULL;
    }
    for (size_t i = 0; i < sizeof(AoeLayoutRules) / sizeof(*AoeLayoutRules); i++) {
        const AoeLayoutRule *r = &AoeLayoutRules[i];
        if (strcmp(r->file, file) != 0) continue;
        if (!text && !(text = strdup(original))) return NULL;
        int times = AoeLayoutCount(text, r->find);
        if (times != r->times) {
            fprintf(stderr, "[AoE2Pad] layout %s stays the original: \"%.60s\" %d times, not %d\n", file, r->find, times, r->times);
            free(text);
            return NULL;
        }
        char put[1024];
        size_t n = 0;
        for (const char *p = r->put; *p && n + 16 < sizeof(put);) {
            const char *end = *p == '@' ? strchr(p + 1, '@') : NULL;
            if (!end) { put[n++] = *p++; continue; }
            AoeLayoutValue(p + 1, (size_t)(end - p - 1), page, put + n, sizeof(put) - n);
            n += strlen(put + n);
            p = end + 1;
        }
        put[n] = 0;
        size_t find = strlen(r->find);
        char *out = malloc(strlen(text) + (size_t)times * n + 1), *to = out;
        if (!out) { free(text); return NULL; }
        for (const char *p = text;;) {
            const char *hit = strstr(p, r->find);
            if (!hit) { strcpy(to, p); break; }
            memcpy(to, p, (size_t)(hit - p));
            to += hit - p;
            memcpy(to, put, n);
            to += n;
            p = hit + find;
        }
        free(text);
        text = out;
    }
    return text;
}

// The n-th file that is changed, below resources/_common/wpfg or in widgetui, or NULL after the last one.
static const char *AoeLayoutFile(size_t n) {
    for (size_t i = 0; i < sizeof(AoeLayoutRules) / sizeof(*AoeLayoutRules); i++) {
        bool first = i == 0 || strcmp(AoeLayoutRules[i].file, AoeLayoutRules[i - 1].file) != 0;
        if (first && n-- == 0) return AoeLayoutRules[i].file;
    }
    static _Thread_local char name[80];
    if (n == AoeGamePageCount) return AOE_PAGES "commandpanel.json";
    if (n > AoeGamePageCount) return NULL;
    snprintf(name, sizeof(name), AOE_PAGES "%s.json", AoeGamePages[n].name);
    return name;
}
