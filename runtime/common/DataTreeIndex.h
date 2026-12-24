#pragma once
// In-memory read-only case-insensitive index for AgeOfEmpires2Data.
// iPadOS APFS is case-sensitive and AoE2:DE fires ~2.2M stat() calls at boot
// (1.7M misses, 0.8M case mismatches). Answering from RAM cuts boot from ~3 min
// to ~25-30 seconds and prevents missing unit sprites.
#include <dirent.h>
#include <errno.h>
#include <fts.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include "MenuLayouts.h"
#include "TouchTexts.h"

enum { AoeTreeUnknown = 0, AoeTreePresent = 1, AoeTreeAbsent = 2 };

typedef struct {
    uint64_t hash;
    char *key;
    char *canonical;
    int ambiguous;
    _Atomic int cached;
    struct stat st;
} AoeTreeEntry;

static AoeTreeEntry *AoeTreeTable;
static size_t AoeTreeMask;
static char AoeTreeRoot[PATH_MAX];
static size_t AoeTreeRootLen;
static _Atomic int AoeTreeDisabled;
static pthread_once_t AoeTreeOnce = PTHREAD_ONCE_INIT;
static pthread_mutex_t AoeTreeFillLock = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local int AoeTreeBuilding;

static uint64_t AoeTreeHash(const char *s) {
    uint64_t h = 1469598103934665603ULL;
    for (; *s; s++) h = (h ^ (unsigned char)*s) * 1099511628211ULL;
    return h;
}

static void AoeTreeLower(char *s) {
    for (; *s; s++) if (*s >= 'A' && *s <= 'Z') *s += 32;
}

static const char *AoeTreeStripPrivate(const char *path) {
    return strncmp(path, "/private/var/", 13) == 0 ? path + 8 : path;
}

static AoeTreeEntry *AoeTreeSlot(const char *key, uint64_t hash) {
    for (size_t i = hash & AoeTreeMask;; i = (i + 1) & AoeTreeMask) {
        AoeTreeEntry *e = &AoeTreeTable[i];
        if (!e->key || (e->hash == hash && strcmp(e->key, key) == 0)) return e;
    }
}

static void AoeTreeInsert(const char *canonical) {
    char key[PATH_MAX];
    strlcpy(key, canonical, sizeof(key));
    AoeTreeLower(key);
    uint64_t h = AoeTreeHash(key);
    AoeTreeEntry *e = AoeTreeSlot(key, h);
    if (e->key) {
        if (strcmp(e->canonical ? e->canonical : "", canonical) != 0) e->ambiguous = 1;
        return;
    }
    e->hash = h;
    e->key = strdup(key);
    e->canonical = strdup(canonical);
}

// Hands the game a changed copy of one of its files, kept in `dir`.
static bool AoeTreeUseCopy(const char *dir, const char *file, char *(*change)(const char *file, const char *text, int page), int page) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s/%s", AoeTreeRoot, file);
    AoeTreeLower(path);
    AoeTreeEntry *e = AoeTreeSlot(path, AoeTreeHash(path));
    FILE *f = e->key && !e->ambiguous ? fopen(e->canonical, "rb") : NULL;
    if (!f) return false;
    size_t size = 4 << 20;          // the largest one has 2 MB
    char *text = malloc(size);
    size_t len = text ? fread(text, 1, size - 1, f) : 0;
    fclose(f);
    if (text) text[len] = 0;
    char *changed = len && len < size - 1 && strlen(text) == len ? change(file, text, page) : NULL;
    free(text);
    if (!changed) return false;
    int end = snprintf(path, sizeof(path), "%s/%s", dir, file);
    for (int i = (int)strlen(dir) + 1; i < end && i < (int)sizeof(path); i++) if (path[i] == '/') path[i] = '-';
    f = fopen(path, "wb");
    bool ok = f && fputs(changed, f) >= 0;
    if (f && fclose(f) != 0) ok = false;
    free(changed);
    char *use = ok ? strdup(path) : NULL;
    if (!use) return false;
    free(e->canonical);
    e->canonical = use;
    return true;
}

static char *AoeTreeLayout(const char *file, const char *text, int page) {
    static const char wpf[] = "resources/_common/wpfg/";
    return AoeLayoutFor(strncmp(file, wpf, sizeof(wpf) - 1) == 0 ? file + sizeof(wpf) - 1 : file, text, page);
}
static char *AoeTreeText(const char *file, const char *text, int page) {
    (void)file; (void)page;
    return AoeTouchText(text, getenv("AOE2PAD_KEYBOARD") != NULL);
}

// Gives the game menus that fit this screen (MenuLayouts.h) and texts that speak of taps (TouchTexts.h).
static void AoeTreeUseCopies(void) {
    const char *dir = getenv("AOE2PAD_LAYOUT_DIR"), *height = getenv("AOE2PAD_PAGE_HEIGHT"), *file;
    int page = height ? atoi(height) : 0, layouts = 0, texts = 0;
    char path[PATH_MAX];
    if (!dir) return;
    for (size_t n = 0; page && (file = AoeLayoutFile(n)); n++) {
        bool old = strncmp(file, AOE_PAGES, sizeof(AOE_PAGES) - 1) == 0;
        snprintf(path, sizeof(path), "%s%s", old ? "" : "resources/_common/wpfg/", file);
        layouts += AoeTreeUseCopy(dir, path, AoeTreeLayout, page);
    }
    for (size_t n = 0; n < sizeof(AoeTextFiles) / sizeof(*AoeTextFiles); n++) {
        snprintf(path, sizeof(path), AOE_TEXTS "%s", AoeTextFiles[n]);
        texts += AoeTreeUseCopy(dir, path, AoeTreeText, 0);
    }
    fprintf(stderr, "[AoE2Pad] %d menu layouts for a page of 3840x%d, %d texts\n", layouts, page, texts);
}

static void AoeTreeBuildIndex(void) {
    const char *configured = getenv("AOE2PAD_DATA_INDEX_ROOT");
    if (!configured || !*configured) {
        atomic_store(&AoeTreeDisabled, 1);
        return;
    }
    strlcpy(AoeTreeRoot, AoeTreeStripPrivate(configured), sizeof(AoeTreeRoot));
    AoeTreeRootLen = strlen(AoeTreeRoot);
    while (AoeTreeRootLen > 1 && AoeTreeRoot[AoeTreeRootLen - 1] == '/') {
        AoeTreeRoot[--AoeTreeRootLen] = 0;
    }

    char target[PATH_MAX];
    if (!realpath(configured, target)) {
        atomic_store(&AoeTreeDisabled, 1);
        return;
    }

    // Single-pass index build: AoE2:DE has ~21.5k files, so 65536 slots keeps load factor <35%.
    size_t capacity = 65536;
    AoeTreeTable = calloc(capacity, sizeof(*AoeTreeTable));
    AoeTreeMask = capacity - 1;
    if (!AoeTreeTable) {
        atomic_store(&AoeTreeDisabled, 1);
        return;
    }

    size_t count = 1;
    AoeTreeInsert(AoeTreeRoot);
    size_t targetLen = strlen(target);
    char *roots[] = {target, NULL};
    FTS *walk = fts_open(roots, FTS_PHYSICAL | FTS_NOSTAT, NULL);
    if (!walk) {
        atomic_store(&AoeTreeDisabled, 1);
        return;
    }
    for (FTSENT *node; (node = fts_read(walk));) {
        if (node->fts_info == FTS_DP || node->fts_level == 0) continue;
        // Rehash if Enhanced Graphics / mods push entry count above 50% load factor.
        if (count * 2 >= capacity) {
            size_t newCap = capacity * 2;
            AoeTreeEntry *newTab = calloc(newCap, sizeof(*newTab));
            if (newTab) {
                size_t newMask = newCap - 1;
                for (size_t i = 0; i < capacity; i++) {
                    if (!AoeTreeTable[i].key) continue;
                    size_t j = AoeTreeTable[i].hash & newMask;
                    while (newTab[j].key) j = (j + 1) & newMask;
                    newTab[j] = AoeTreeTable[i];
                }
                free(AoeTreeTable);
                AoeTreeTable = newTab;
                capacity = newCap;
                AoeTreeMask = newMask;
            }
        }
        char canonical[PATH_MAX];
        snprintf(canonical, sizeof(canonical), "%s%s", AoeTreeRoot, node->fts_path + targetLen);
        AoeTreeInsert(canonical);
        count++;
    }
    fts_close(walk);
    AoeTreeUseCopies();
    fprintf(stderr, "[AoE2Pad] DataTreeIndex ready entries=%zu root=%s\n", count, AoeTreeRoot);
}

static void AoeTreeBuild(void) {
    AoeTreeBuilding = 1;
    AoeTreeBuildIndex();
    AoeTreeBuilding = 0;
}

static int AoeTreeLookup(const char *path, AoeTreeEntry **found) {
    if (!path || path[0] != '/' || AoeTreeBuilding || atomic_load(&AoeTreeDisabled)) return AoeTreeUnknown;
    static _Atomic int armed;
    if (!atomic_load(&armed)) {
        if (!getenv("AOE2PAD_DATA_INDEX_ROOT")) return AoeTreeUnknown;
        atomic_store(&armed, 1);
    }
    pthread_once(&AoeTreeOnce, AoeTreeBuild);
    if (atomic_load(&AoeTreeDisabled)) return AoeTreeUnknown;

    const char *stripped = AoeTreeStripPrivate(path);
    if (strncasecmp(stripped, AoeTreeRoot, AoeTreeRootLen) != 0 ||
        (stripped[AoeTreeRootLen] && stripped[AoeTreeRootLen] != '/')) {
        return AoeTreeUnknown;
    }
    if (strstr(stripped, "//") || strstr(stripped, "/./") || strstr(stripped, "/../")) return AoeTreeUnknown;

    char key[PATH_MAX];
    if (strlcpy(key, stripped, sizeof(key)) >= sizeof(key)) return AoeTreeUnknown;
    size_t len = strlen(key);
    while (len > 1 && key[len - 1] == '/') key[--len] = 0;
    if ((len >= 2 && strcmp(key + len - 2, "/.") == 0) || (len >= 3 && strcmp(key + len - 3, "/..") == 0)) {
        return AoeTreeUnknown;
    }
    AoeTreeLower(key);
    AoeTreeEntry *e = AoeTreeSlot(key, AoeTreeHash(key));
    if (!e->key) return AoeTreeAbsent;
    if (e->ambiguous) return AoeTreeUnknown;
    *found = e;
    return AoeTreePresent;
}

static void AoeTreeNoteWrite(const char *path) {
    AoeTreeEntry *e = NULL;
    if (AoeTreeLookup(path, &e) != AoeTreeUnknown) {
        atomic_store(&AoeTreeDisabled, 1);
        fprintf(stderr, "[AoE2Pad] DataTreeIndex disabled after write inside tree\n");
    }
}

static int AoeTreeStat(const char *path, struct stat *buf, int *outErrno) {
    AoeTreeEntry *e = NULL;
    int kind = AoeTreeLookup(path, &e);
    if (kind == AoeTreeAbsent) {
        *outErrno = ENOENT;
        return -1;
    }
    if (kind != AoeTreePresent || strcmp(e->canonical, AoeTreeRoot) == 0) return -2;
    if (atomic_load_explicit(&e->cached, memory_order_acquire)) {
        *buf = e->st;
        return 0;
    }
    struct stat fresh;
    if (stat(e->canonical, &fresh) != 0) return -2;
    pthread_mutex_lock(&AoeTreeFillLock);
    e->st = fresh;
    atomic_store_explicit(&e->cached, 1, memory_order_release);
    pthread_mutex_unlock(&AoeTreeFillLock);
    *buf = fresh;
    return 0;
}
