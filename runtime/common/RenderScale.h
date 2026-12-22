#pragma once
#import <UIKit/UIKit.h>
#include <stdio.h>
#include <stdlib.h>

// Helper: read a numeric key from Documents/aoe2pad-tuning.txt (bypasses iOS cfprefsd cache).
static inline double AoeReadTuningDouble(const char *key, double fallback) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return fallback;
    NSString *path = [docs stringByAppendingPathComponent:@"aoe2pad-tuning.txt"];
    FILE *f = fopen(path.fileSystemRepresentation, "r");
    if (!f) return fallback;
    char line[256];
    size_t klen = strlen(key);
    double out = fallback;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, key, klen) == 0 && line[klen] == '=') {
            out = atof(line + klen + 1);
            break;
        }
    }
    fclose(f);
    return out;
}

// Render scale policy tuned for iPad Pro M4:
// - 8 GB models default to 1.5x (2400x1800 in More Space, 2064x1548 Default):
//   2.25x sharper than 1.0x while keeping comfortable Jetsam headroom on 8 GB.
// - >=12 GB models default to native 2.0x Retina.
// - Configurable anytime via Documents/aoe2pad-tuning.txt or iPad Settings -> AoE2Pad.
static inline CGFloat AoeRenderScale(UIScreen *screen) {
    CGFloat native = (screen && screen.scale > 0) ? screen.scale : UIScreen.mainScreen.scale;
    if (native <= 0) native = 2.0;

    static CGFloat cachedScale = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        double requested = AoeReadTuningDouble("scale", 0.0);
        if (requested <= 0) {
            const char *env = getenv("AOE2PAD_RENDER_SCALE");
            if (env && *env) {
                requested = atof(env);
            } else {
                NSString *pref = [NSUserDefaults.standardUserDefaults stringForKey:@"Aoe2PadRenderScale"];
                if (pref.length && ![pref isEqualToString:@"auto"]) {
                    requested = pref.doubleValue;
                }
            }
        }
        if (requested <= 0) {
            // Auto: 1.5x on 8 GB iPads, full Retina on 16 GB+ iPads.
            uint64_t physGB = NSProcessInfo.processInfo.physicalMemory / (1024ULL * 1024ULL * 1024ULL);
            requested = (physGB >= 12) ? (double)native : 1.5;
        }
        cachedScale = (CGFloat)(requested >= 1.0 && requested <= native ? requested : native);
        fprintf(stderr, "[AoE2Pad] render_scale native=%.2f selected=%.2f phys_mem_gb=%llu\n",
                native, cachedScale,
                (unsigned long long)(NSProcessInfo.processInfo.physicalMemory / (1024ULL * 1024ULL * 1024ULL)));
    });
    return cachedScale > native ? native : cachedScale;
}
