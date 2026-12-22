// Fixes two critical iPadOS hardware issues discovered on real devices:
// 1. CFCalendarDecompose/ComposeAbsoluteTime leaks ~40 MB/min on iPadOS when
//    called from non-autoreleasepool engine threads -> C localtime_r/mktime fast
//    path + @autoreleasepool fallback.
// 2. std::locale("en_US.UTF-8") throws uncaught std::runtime_error on match start
//    because iPadOS has no named POSIX locale database -> fall back to "C" locale.
#import <Foundation/Foundation.h>
#include <locale>
#include <new>
#include <stdexcept>
#include <stdarg.h>
#include <math.h>
#include <time.h>
#include <string.h>
#include "AoeCompat.h"

// --- 1. std::locale fallback ---

extern "C" void AoeOrigLocaleFromName(void *, const char *) __asm__("__ZNSt3__16localeC1EPKc");
extern "C" void AoeOrigLocaleCategory(void *, const std::locale &, const char *, int)
    __asm__("__ZNSt3__16localeC1ERKS0_PKci");

static void AoeLocaleFromName(std::locale *self, const char *name) {
    try {
        new (self) std::locale(name);
        return;
    } catch (const std::runtime_error &) {
    }
    new (self) std::locale(std::locale::classic());
}

static void AoeLocaleCategory(std::locale *self, const std::locale &other, const char *name, int category) {
    try {
        new (self) std::locale(other, name, category);
        return;
    } catch (const std::runtime_error &) {
    }
    new (self) std::locale(other);
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } AoeLocaleInterpose[] = {
    {(const void *)AoeLocaleFromName, (const void *)AoeOrigLocaleFromName},
    {(const void *)AoeLocaleCategory, (const void *)AoeOrigLocaleCategory},
};

// --- 2. CFCalendarDecompose / ComposeAbsoluteTime fast path ---

static NSCalendarUnit AoeCalUnit(char c) {
    switch (c) {
        case 'G': return NSCalendarUnitEra;
        case 'y': return NSCalendarUnitYear;
        case 'M': return NSCalendarUnitMonth;
        case 'd': return NSCalendarUnitDay;
        case 'H': return NSCalendarUnitHour;
        case 'm': return NSCalendarUnitMinute;
        case 's': return NSCalendarUnitSecond;
        case 'W': return NSCalendarUnitWeekOfMonth;
        case 'w': return NSCalendarUnitWeekOfYear;
        case 'Y': return NSCalendarUnitYearForWeekOfYear;
        case 'E': return NSCalendarUnitWeekday;
        case 'F': return NSCalendarUnitWeekdayOrdinal;
        case 'Q': return NSCalendarUnitQuarter;
        default: return 0;
    }
}

static NSInteger AoeCalGet(NSDateComponents *c, char u) {
    switch (u) {
        case 'G': return c.era; case 'y': return c.year; case 'M': return c.month; case 'd': return c.day;
        case 'H': return c.hour; case 'm': return c.minute; case 's': return c.second;
        case 'W': return c.weekOfMonth; case 'w': return c.weekOfYear; case 'Y': return c.yearForWeekOfYear;
        case 'E': return c.weekday; case 'F': return c.weekdayOrdinal; default: return c.quarter;
    }
}

static void AoeCalSet(NSDateComponents *c, char u, NSInteger v) {
    switch (u) {
        case 'G': c.era = v; break; case 'y': c.year = v; break; case 'M': c.month = v; break; case 'd': c.day = v; break;
        case 'H': c.hour = v; break; case 'm': c.minute = v; break; case 's': c.second = v; break;
        case 'W': c.weekOfMonth = v; break; case 'w': c.weekOfYear = v; break; case 'Y': c.yearForWeekOfYear = v; break;
        case 'E': c.weekday = v; break; case 'F': c.weekdayOrdinal = v; break; default: c.quarter = v; break;
    }
}

static BOOL AoeCalIsLocalGregorian(CFCalendarRef cal) {
    static _Thread_local CFCalendarRef cached;
    static _Thread_local BOOL cachedResult;
    if (cached == cal) return cachedResult;
    @autoreleasepool {
        NSCalendar *ns = (__bridge NSCalendar *)cal;
        cachedResult = [ns.calendarIdentifier isEqualToString:NSCalendarIdentifierGregorian] &&
                       [ns.timeZone isEqualToTimeZone:NSTimeZone.systemTimeZone];
    }
    cached = cal;
    return cachedResult;
}

static const double kAoeRefToUnix = 978307200.0;

static BOOL AoeCalFastDecompose(CFCalendarRef cal, CFAbsoluteTime at, const char *desc, va_list args) {
    for (const char *p = desc; *p; p++) if (!strchr("GyMdHmsE", *p)) return NO;
    if (!AoeCalIsLocalGregorian(cal) || at != at) return NO;
    time_t secs = (time_t)floor(at + kAoeRefToUnix);
    struct tm lt;
    if (!localtime_r(&secs, &lt) || lt.tm_year + 1900 < 1) return NO;
    for (const char *p = desc; *p; p++) {
        int *out = va_arg(args, int *);
        int v = 0;
        switch (*p) {
            case 'G': v = 1; break; case 'y': v = lt.tm_year + 1900; break; case 'M': v = lt.tm_mon + 1; break;
            case 'd': v = lt.tm_mday; break; case 'H': v = lt.tm_hour; break; case 'm': v = lt.tm_min; break;
            case 's': v = lt.tm_sec; break; case 'E': v = lt.tm_wday + 1; break;
        }
        if (out) *out = v;
    }
    return YES;
}

static BOOL AoeCalFastCompose(CFCalendarRef cal, CFAbsoluteTime *at, const char *desc, va_list args) {
    if (strcmp(desc, "yMdHms") != 0 || !AoeCalIsLocalGregorian(cal)) return NO;
    struct tm lt{};
    lt.tm_year = va_arg(args, int) - 1900;
    lt.tm_mon = va_arg(args, int) - 1;
    lt.tm_mday = va_arg(args, int);
    lt.tm_hour = va_arg(args, int);
    lt.tm_min = va_arg(args, int);
    lt.tm_sec = va_arg(args, int);
    lt.tm_isdst = -1;
    if (lt.tm_year < -1899) return NO;
    struct tm req = lt, earlier = lt;
    time_t secs = mktime(&lt);
    if (secs == (time_t)-1) return NO;
    earlier.tm_isdst = 1;
    time_t dst = mktime(&earlier);
    struct tm chk;
    if (dst != (time_t)-1 && dst < secs && localtime_r(&dst, &chk) &&
        chk.tm_year == req.tm_year && chk.tm_mon == req.tm_mon && chk.tm_mday == req.tm_mday &&
        chk.tm_hour == req.tm_hour && chk.tm_min == req.tm_min && chk.tm_sec == req.tm_sec) {
        secs = dst;
    }
    *at = (double)secs - kAoeRefToUnix;
    return YES;
}

static Boolean AoeCalDecompose(CFCalendarRef cal, CFAbsoluteTime at, const char *desc, ...) {
    if (!cal || !desc) return false;
    NSCalendarUnit units = 0;
    for (const char *p = desc; *p; p++) {
        NSCalendarUnit u = AoeCalUnit(*p);
        if (!u) return false;
        units |= u;
    }
    va_list args, fast;
    va_start(args, desc);
    va_copy(fast, args);
    BOOL done = AoeCalFastDecompose(cal, at, desc, fast);
    va_end(fast);
    if (done) { va_end(args); return true; }
    @autoreleasepool {
        NSDateComponents *parts = [(__bridge NSCalendar *)cal components:units
                                                                fromDate:[NSDate dateWithTimeIntervalSinceReferenceDate:at]];
        for (const char *p = desc; *p; p++) {
            int *out = va_arg(args, int *);
            if (out) *out = (int)AoeCalGet(parts, *p);
        }
    }
    va_end(args);
    return true;
}

static Boolean AoeCalCompose(CFCalendarRef cal, CFAbsoluteTime *at, const char *desc, ...) {
    if (!cal || !at || !desc) return false;
    for (const char *p = desc; *p; p++) if (!AoeCalUnit(*p)) return false;
    Boolean ok = false;
    va_list args, fast;
    va_start(args, desc);
    va_copy(fast, args);
    BOOL done = AoeCalFastCompose(cal, at, desc, fast);
    va_end(fast);
    if (done) { va_end(args); return true; }
    @autoreleasepool {
        NSDateComponents *parts = [NSDateComponents new];
        for (const char *p = desc; *p; p++) AoeCalSet(parts, *p, va_arg(args, int));
        NSDate *date = [(__bridge NSCalendar *)cal dateFromComponents:parts];
        if (date) { *at = date.timeIntervalSinceReferenceDate; ok = true; }
    }
    va_end(args);
    return ok;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } AoeCalendarInterpose[] = {
    {(const void *)AoeCalDecompose, (const void *)CFCalendarDecomposeAbsoluteTime},
    {(const void *)AoeCalCompose, (const void *)CFCalendarComposeAbsoluteTime},
};
