// Bridges two iPadOS filesystem differences for Feral's AoE2:DE binary:
// 1. Feral's IceLinkerDynamic::Load hashes `../Frameworks/libsteam_api.dylib`
//    before dlopen(). We unwrap the untouched Mac copy into Caches for stat/open/fopen
//    and redirect dlopen() to the retargeted iOS copy in Frameworks/.
// 2. Serves read-only queries inside AgeOfEmpires2Data from DataTreeIndex (RAM)
//    so case-sensitive iPadOS APFS resolves every asset and skips ~2.15M stat() misses.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <dirent.h>
#include <unistd.h>
#include "AoeCompat.h"
#include "DataTreeIndex.h"
#include "ModPanels.h"

static _Thread_local int AoeSteamDlopenReentry;

static NSString *AoeUnwrappedOriginalSteamAPIPath(void) {
    static NSString *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bundle = NSBundle.mainBundle.bundlePath;
        NSString *wrappedPath = [bundle stringByAppendingPathComponent:@"OriginalSteamAPI.wrapped"];
        NSData *wrapped = [NSData dataWithContentsOfFile:wrappedPath options:NSDataReadingMappedIfSafe error:nil];
        if (wrapped.length > 16 && memcmp(wrapped.bytes, "AOE2PAD-MOD-001\n", 16) == 0) {
            NSData *raw = [wrapped subdataWithRange:NSMakeRange(16, wrapped.length - 16)];
            NSString *cacheDir = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
            NSString *outPath = [cacheDir stringByAppendingPathComponent:@"OriginalSteamAPI.dylib"];
            if (![[NSData dataWithContentsOfFile:outPath] isEqualToData:raw]) {
                [raw writeToFile:outPath atomically:YES];
            }
            cached = outPath;
        }
    });
    return cached;
}

static BOOL AoeMatchesAdjacentSteamAPI(const char *path, char *out, size_t outSize) {
    static const char suffix[] = "/Frameworks/libsteam_api.dylib";
    if (!path) return NO;
    size_t len = strlen(path), sfxLen = sizeof(suffix) - 1;
    if (len <= sfxLen || strcmp(path + len - sfxLen, suffix) != 0) return NO;
    if (!strstr(path, "/Bundle/Application/")) return NO;
    NSString *orig = AoeUnwrappedOriginalSteamAPIPath();
    if (!orig.length) return NO;
    int n = snprintf(out, outSize, "%s", orig.fileSystemRepresentation);
    return n > 0 && (size_t)n < outSize;
}

static void *AoeDlopen(const char *path, int flags) {
    if (AoeSteamDlopenReentry || !path || !strstr(path, "libsteam_api.dylib")) {
        return dlopen(path, flags);
    }
    char ignored[PATH_MAX];
    if (!AoeMatchesAdjacentSteamAPI(path, ignored, sizeof(ignored))) {
        return dlopen(path, flags);
    }
    AoeSteamDlopenReentry = 1;
    NSString *iosLib = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/libsteam_api_ios.dylib"];
    void *handle = dlopen(iosLib.fileSystemRepresentation, flags);
    AOE_LOG("dlopen(libsteam_api) -> %s loaded=%d", iosLib.lastPathComponent.UTF8String, handle != NULL);
    AoeSteamDlopenReentry = 0;
    return handle;
}

static int AoeStat(const char *path, struct stat *buf) {
    char orig[PATH_MAX];
    if (AoeMatchesAdjacentSteamAPI(path, orig, sizeof(orig))) return stat(orig, buf);
    int err = 0;
    int t = AoeTreeStat(path, buf, &err);
    if (t != -2) { if (t < 0) errno = err; return t; }
    return stat(path, buf);
}

static int AoeLstat(const char *path, struct stat *buf) {
    int err = 0;
    int t = AoeTreeStat(path, buf, &err);
    if (t != -2) { if (t < 0) errno = err; return t; }
    return lstat(path, buf);
}

static int AoeAccess(const char *path, int mode) {
    if (!(mode & (W_OK | X_OK))) {
        AoeTreeEntry *e = NULL;
        int kind = AoeTreeLookup(path, &e);
        if (kind == AoeTreeAbsent) { errno = ENOENT; return -1; }
        if (kind == AoeTreePresent) return 0;
    }
    return access(path, mode);
}

static DIR *AoeOpendir(const char *path) {
    DIR *instead = AoeOpenInsteadOfModPanels(path, getenv("AOE2PAD_LAYOUT_DIR"));
    if (instead) return instead;
    AoeTreeEntry *e = NULL;
    int kind = AoeTreeLookup(path, &e);
    if (kind == AoeTreeAbsent) { errno = ENOENT; return NULL; }
    if (kind == AoeTreePresent) return opendir(e->canonical);
    return opendir(path);
}

static int AoeOpen(const char *path, int flags, ...) {
    int mode = 0;
    if (flags & O_CREAT) {
        va_list ap;
        va_start(ap, flags);
        mode = va_arg(ap, int);
        va_end(ap);
    }
    char orig[PATH_MAX];
    if ((flags & O_ACCMODE) == O_RDONLY && !(flags & (O_CREAT | O_TRUNC)) &&
        AoeMatchesAdjacentSteamAPI(path, orig, sizeof(orig))) {
        return open(orig, flags);
    }
    if ((flags & O_ACCMODE) != O_RDONLY || (flags & (O_CREAT | O_TRUNC))) {
        AoeTreeNoteWrite(path);
    } else {
        AoeTreeEntry *e = NULL;
        int kind = AoeTreeLookup(path, &e);
        if (kind == AoeTreeAbsent) { errno = ENOENT; return -1; }
        if (kind == AoeTreePresent) return open(e->canonical, flags);
    }
    return (flags & O_CREAT) ? open(path, flags, mode) : open(path, flags);
}

extern FILE *AoeOrigFopenPlain(const char *, const char *) __asm__("_fopen");
extern FILE *AoeOrigFopenExt(const char *, const char *) __asm__("_fopen$DARWIN_EXTSN");

static FILE *AoeFopenCommon(FILE *(*fn)(const char *, const char *), const char *path, const char *mode) {
    BOOL ro = mode && mode[0] == 'r' && !strchr(mode, '+');
    char orig[PATH_MAX];
    if (ro && AoeMatchesAdjacentSteamAPI(path, orig, sizeof(orig))) return fn(orig, mode);
    if (!ro) {
        AoeTreeNoteWrite(path);
    } else {
        AoeTreeEntry *e = NULL;
        int kind = AoeTreeLookup(path, &e);
        if (kind == AoeTreeAbsent) { errno = ENOENT; return NULL; }
        if (kind == AoeTreePresent) return fn(e->canonical, mode);
    }
    return fn(path, mode);
}

static FILE *AoeFopenPlain(const char *p, const char *m) { return AoeFopenCommon(AoeOrigFopenPlain, p, m); }
static FILE *AoeFopenExt(const char *p, const char *m) { return AoeFopenCommon(AoeOrigFopenExt, p, m); }

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } AoeFileBridgeInterpose[] = {
    {(const void *)AoeDlopen, (const void *)dlopen},
    {(const void *)AoeStat, (const void *)stat},
    {(const void *)AoeLstat, (const void *)lstat},
    {(const void *)AoeAccess, (const void *)access},
    {(const void *)AoeOpendir, (const void *)opendir},
    {(const void *)AoeOpen, (const void *)open},
    {(const void *)AoeFopenPlain, (const void *)AoeOrigFopenPlain},
    {(const void *)AoeFopenExt, (const void *)AoeOrigFopenExt},
};
