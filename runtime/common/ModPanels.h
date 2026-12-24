#pragma once
// Mods can bring their own panels for a match: rows of small buttons for a mouse, laid out for a wide
// screen, which lie on top of each other once they are large enough for a finger. The game keeps its
// own panels then. It finds out what a mod brings by listing its folders, so such a mod's widgetui
// folder is shown to be empty; everything else of the mod is used, and its files stay as they are.
#include <dirent.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>

// The length of the path up to a mod's widgetui folder, 0 if it leads somewhere else.
static size_t AoeModPanelFolder(const char *path) {
    const char *p = path ? strcasestr(path, "/mods/") : NULL;
    if (!p) return 0;
    p += 6;
    if (strncasecmp(p, "subscribed/", 11) == 0) p += 11;
    else if (strncasecmp(p, "local/", 6) == 0) p += 6;
    else return 0;
    const char *mod = strchr(p, '/');
    if (!mod || mod == p || strncasecmp(mod, "/widgetui", 9) != 0 || (mod[9] && mod[9] != '/')) return 0;
    return (size_t)(mod + 9 - path);
}

static bool AoeHidesModPanels(const char *path) {
    static const char *const panels[] = { "commandpanel.json", "mappanel.json", "menupanel.json", "resourcepanel.json" };
    size_t n = AoeModPanelFolder(path);
    char folder[PATH_MAX];
    if (!n || n >= sizeof(folder)) return false;
    memcpy(folder, path, n);
    folder[n] = 0;
    DIR *d = opendir(folder);
    bool found = false;
    for (struct dirent *e; d && !found && (e = readdir(d));)
        for (size_t i = 0; i < sizeof(panels) / sizeof(*panels); i++) found |= strcasecmp(e->d_name, panels[i]) == 0;
    if (d) closedir(d);
    return found;
}

// An empty folder in place of the mod's, or NULL when the path is none of those.
static DIR *AoeOpenInsteadOfModPanels(const char *path, const char *ours) {
    if (!ours || !*ours || !AoeHidesModPanels(path)) return NULL;
    char empty[PATH_MAX];
    if (snprintf(empty, sizeof(empty), "%s/no-panels", ours) >= (int)sizeof(empty)) return NULL;
    mkdir(empty, 0700);
    return opendir(empty);
}
