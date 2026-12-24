#pragma once
// The game explains itself in clicks. On an iPad its English texts speak of taps instead; the files
// stay as they are, changed copies are handed to the game (DataTreeIndex.h).
//
// Options about mouse buttons keep their names, and hotkeys are told where a keyboard is.
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#define AOE_TEXTS "resources/en/strings/key-value/"
static const char *const AoeTextFiles[] = {
    "key-value-strings-utf8.txt", "key-value-paphos-strings-utf8.txt", "PDLC2-campaign-key-value-strings-utf8.txt",
    "PDLC3-campaign-key-value-strings-utf8.txt", "PDLC4-campaign-key-value-strings-utf8.txt", "PDLC6-campaign-key-value-strings-utf8.txt",
    "paphos-campaign-key-value-strings-utf8.txt", "paris-campaign-key-value-strings-utf8.txt", "peru-campaign-key-value-strings-utf8.txt",
    "portland-campaign-key-value-strings-utf8.txt", "providence-campaign-key-value-strings-utf8.txt",
};

typedef struct { const char *find, *put; } AoeWording;

// Sentences that need more than another verb: placing a building, and the first lessons.
static const AoeWording AoeSentences[] = {
    { "Click where you want to build the building.", "Drag it into place, lift to build." },
    { "by moving your mouse to the sides of the screen. For example, move your mouse to the very bottom of the screen to scroll down.",
      "by dragging it with a finger. For example, drag the map up to scroll down." },
    { "click near the units and drag around them. Then RIGHT-click to move them.", "hold a finger near the units, then drag around them. Then tap to move them." },
    { "by moving the mouse to the very top of the screen.", "by dragging the map down." },
    { "by moving your mouse to the very bottom of the screen. Select your soldiers by clicking near them and dragging a box around them.",
      "by dragging the map up. Select your soldiers by holding a finger near them, then dragging a box around them." },
    { "by either moving your mouse to the screen's edge, using the arrow keys, or by holding RIGHT-click.", "by dragging the map to the left." },
};

static const AoeWording AoeNoHotkey = { "\"(Hotkey: %s)\"", "\" \"" };     // after the name in a tooltip

// Longer ones first.
static const AoeWording AoeWords[] = {
    { "Click and drag", "Drag" }, { "click and drag", "drag" },
    { "RIGHT-clicking", "tapping" }, { "RIGHT-click", "tap" }, { "Right-click", "Tap" }, { "right-click", "tap" },
    { "Double-click", "Double-tap" }, { "double-click", "double-tap" },
    { "Clicking", "Tapping" }, { "clicking", "tapping" }, { "clicked", "tapped" }, { "Click", "Tap" }, { "click", "tap" },
};

static bool AoeIsLetter(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'); }

// Whether a word starts at p: "One-Click", "Right Click" and names in capitals are options, and in
// "\nClick" the n belongs to the line break.
static bool AoeWordStarts(const char *text, const char *p) {
    if (p == text) return true;
    if (p >= text + 2 && p[-1] == 'n' && p[-2] == '\\') return true;
    if (p[-1] == '-' || p[-1] == '_' || AoeIsLetter(p[-1])) return false;
    static const char *const before[] = { "Right ", "Left ", "right ", "left ", "Alt " };
    for (size_t i = 0; i < sizeof(before) / sizeof(*before); i++) {
        size_t n = strlen(before[i]);
        if ((size_t)(p - text) >= n && strncmp(p - n, before[i], n) == 0) return false;
    }
    return true;
}
static bool AoeWordEnds(const char *p) { return !AoeIsLetter(*p) && *p != '_' && !(*p == '-' && AoeIsLetter(p[1])); }

// The text of a file with taps instead of clicks, to be freed; NULL when it says nothing of the kind.
static char *AoeTouchText(const char *original, bool keyboard) {
    size_t size = strlen(original) + 1024, changed = 0;     // only the sentences can grow, by less
    char *out = strstr(original, "lick") ? malloc(size) : NULL, *to = out;
    if (!out) return NULL;
    for (const char *p = original; *p;) {
        const AoeWording *hit = NULL;
        if (*p == 'C' || *p == 'c' || *p == 'b')
            for (size_t i = 0; !hit && i < sizeof(AoeSentences) / sizeof(*AoeSentences); i++)
                if (strncmp(p, AoeSentences[i].find, strlen(AoeSentences[i].find)) == 0) hit = &AoeSentences[i];
        if (*p == '"' && !keyboard && strncmp(p, AoeNoHotkey.find, strlen(AoeNoHotkey.find)) == 0) hit = &AoeNoHotkey;
        if (!hit && strchr("CcRrDd", *p) && AoeWordStarts(original, p))
            for (size_t i = 0; !hit && i < sizeof(AoeWords) / sizeof(*AoeWords); i++) {
                size_t n = strlen(AoeWords[i].find);
                if (strncmp(p, AoeWords[i].find, n) == 0 && AoeWordEnds(p + n)) hit = &AoeWords[i];
            }
        size_t put = hit ? strlen(hit->put) : 1;
        if ((size_t)(to - out) + put + 1 > size) { free(out); return NULL; }
        memcpy(to, hit ? hit->put : p, put);
        to += put;
        p += hit ? strlen(hit->find) : 1;
        changed += hit != NULL;
    }
    *to = 0;
    if (changed) return out;
    free(out);
    return NULL;
}
