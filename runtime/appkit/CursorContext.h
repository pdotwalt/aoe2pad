#pragma once
// Recognises which of the game's own cursors is showing, by comparing its bitmap with the .cur
// files in the installed game data. Tells touch input what is under the finger without reading
// game memory. Included by AppKitMisc.m only. Main thread.
#import <UIKit/UIKit.h>
#include "TouchModel.h"

enum { AoeCursorSide = 16, AoeCursorBytes = AoeCursorSide * AoeCursorSide * 4 };

@interface AoeCursorTemplate : NSObject {
@public
    uint8_t px[AoeCursorBytes];
}
@property(nonatomic, copy) NSString *name;
@end
@implementation AoeCursorTemplate @end

static BOOL AoeCursorRaster(CGImageRef img, uint8_t *out) {
    memset(out, 0, AoeCursorBytes);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(out, AoeCursorSide, AoeCursorSide, 8, AoeCursorSide * 4, cs,
                                             (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!ctx) return NO;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, AoeCursorSide, AoeCursorSide), img);
    CGContextRelease(ctx);
    return YES;
}

static uint32_t AoeLE32(const uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

// Single-image, uncompressed 32-bit .cur (the only kind the game ships).
static AoeCursorTemplate *AoeLoadCur(NSString *path) {
    NSData *d = [NSData dataWithContentsOfFile:path];
    const uint8_t *b = d.bytes;
    if (d.length < 62) return nil;
    size_t w = b[6] ?: 256, h = b[7] ?: 256, off = AoeLE32(b + 18);
    if (off + 40 > d.length) return nil;
    size_t hdr = AoeLE32(b + off);
    if ((b[off + 14] | b[off + 15] << 8) != 32 || AoeLE32(b + off + 16) != 0) return nil;
    if (hdr > d.length || off + hdr + w * h * 4 > d.length) return nil;
    const uint8_t *src = b + off + hdr;
    NSMutableData *rgba = [NSMutableData dataWithLength:w * h * 4];
    uint8_t *dst = rgba.mutableBytes;
    for (size_t y = 0; y < h; y++) {
        for (size_t x = 0; x < w; x++) {
            const uint8_t *s = src + ((h - 1 - y) * w + x) * 4;
            uint8_t *t = dst + (y * w + x) * 4;
            t[0] = s[2] * s[3] / 255; t[1] = s[1] * s[3] / 255; t[2] = s[0] * s[3] / 255; t[3] = s[3];
        }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGDataProviderRef dp = CGDataProviderCreateWithCFData((__bridge CFDataRef)rgba);
    CGImageRef img = CGImageCreate(w, h, 8, 32, w * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast,
                                   dp, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(dp);
    CGColorSpaceRelease(cs);
    if (!img) return nil;
    AoeCursorTemplate *t = [AoeCursorTemplate new];
    BOOL ok = AoeCursorRaster(img, t->px);
    CGImageRelease(img);
    // "mine_gold48x48.cur" -> "mine_gold"
    NSString *n = path.lastPathComponent.stringByDeletingPathExtension;
    t.name = [n stringByReplacingOccurrencesOfString:@"\\d+x\\d+$" withString:@""
                                             options:NSRegularExpressionSearch range:NSMakeRange(0, n.length)];
    return ok ? t : nil;
}

static NSArray<AoeCursorTemplate *> *AoeCursorTemplates(void) {
    static NSArray *loaded;
    if (loaded.count) return loaded;
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
        stringByAppendingPathComponent:@"Feral Interactive/Age Of Empires II/AgeOfEmpires2Data/resources/_common/cursors"];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *f in [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]) {
        if (![f.pathExtension.lowercaseString isEqualToString:@"cur"]) continue;
        AoeCursorTemplate *t = AoeLoadCur([dir stringByAppendingPathComponent:f]);
        if (t) [out addObject:t];
    }
    loaded = out;
    return loaded;
}

// Returns the cursor's file name without size, "blank", or "?" when nothing matches closely.
static NSString *AoeIdentifyCursor(CGImageRef img) {
    uint8_t px[AoeCursorBytes];
    if (!img || !AoeCursorRaster(img, px)) return @"?";
    unsigned alpha = 0;
    for (int i = 3; i < AoeCursorBytes; i += 4) alpha += px[i];
    if (alpha < 64) return @"blank";
    unsigned best = UINT_MAX;
    NSString *name = @"?";
    for (AoeCursorTemplate *t in AoeCursorTemplates()) {
        unsigned diff = 0;
        for (int i = 0; i < AoeCursorBytes; i++) diff += (unsigned)abs((int)px[i] - (int)t->px[i]);
        if (diff < best) { best = diff; name = t.name; }
    }
    return best < 18u * AoeCursorBytes ? name : @"?";
}

static AoeCursorKind AoeKindForCursorName(NSString *name) {
    static NSSet *context, *targeting;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        context = [NSSet setWithArray:@[@"attack", @"board", @"board_siege_tower", @"build", @"chop", @"convert",
            @"fish", @"food", @"garrison", @"gather", @"gather_meat", @"gold", @"heal", @"hunt", @"mine_gold",
            @"mine_stone", @"repair", @"stone", @"wood"]];
        targeting = [NSSet setWithArray:@[@"area_attack", @"attack_move", @"flare", @"follow", @"guard",
            @"patrol", @"unboard", @"unboard_siege_tower"]];
    });
    if ([name isEqualToString:@"blank"]) return AoeCursorBlank;
    if ([context containsObject:name]) return AoeCursorContext;
    if ([targeting containsObject:name]) return AoeCursorTargeting;
    // "flag" (gather point) and "action" stay neutral: a stray tap must not move a rally point.
    return [name isEqualToString:@"?"] ? AoeCursorUnknown : AoeCursorNeutral;
}
