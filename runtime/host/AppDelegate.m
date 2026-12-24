// Clean iPadOS UIApplicationDelegate & RootViewController for AoE2Pad.
// Responsibilities:
//   - Fullscreen ProMotion landscape UIKit host (no status bar, auto-hide home bar,
//     deferred system edge gestures, 3-finger undo HUD disabled)
//   - Links Documents/AgeOfEmpires2Data into Feral's Application Support path
//   - Starts native in-process Steam IPC responder (no Valve ipcserver binary needed!)
//   - Dual-mode Steam setup UI: Standalone In-App Steam OR Stock MacBook Neo Relay
//   - 8 GB M4 memory-pressure & clean-quit hygiene
#import <GameController/GameController.h>
#import <UIKit/UIKit.h>
#import <os/proc.h>
#include <dlfcn.h>
#include <limits.h>
#include <sys/stat.h>
#include <unistd.h>
#include "AoeCompat.h"
#include "RenderScale.h"
#import "SteamRoute.h"
#import "DataDownloader.h"
#import "TesterLink.h"
#include "MenuLayouts.h"

extern void AoeInvokeOriginalLaunchAfterUIKitReady(void);
extern int AoeStartLocalSteamIPC(void) __attribute__((weak_import));
extern void AoeStopLocalSteamIPC(void) __attribute__((weak_import));
extern void AoeBenchStartIfEnabled(void);
extern void AoeBenchMarkSteamReady(void);
extern void AoeBenchMarkGameLaunch(void);

__attribute__((visibility("default")))
void AoeBeginCleanProcessExit(void) {
    AoeSteamEngineShutdown();
    if (AoeStopLocalSteamIPC) AoeStopLocalSteamIPC();
}

// Append timestamped line to /Library/Caches/AoE2PadBench/boot.log (readable over Wi-Fi).
__attribute__((visibility("default")))
void AoeBootLog(const char *fmt, ...) {
    static NSString *logPath;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                         stringByAppendingPathComponent:@"AoE2PadBench"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        logPath = [dir stringByAppendingPathComponent:@"boot.log"];
        [@"" writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    fprintf(stderr, "[AoE2Pad] %s\n", buf);
    FILE *f = fopen(logPath.fileSystemRepresentation, "a");
    if (f) {
        fprintf(f, "[%.2f] %s\n", NSProcessInfo.processInfo.systemUptime, buf);
        fclose(f);
    }
}

static void AoeUncaughtExceptionHandler(NSException *ex) {
    NSString *msg = [NSString stringWithFormat:@"UNCAUGHT_EXCEPTION %@: %@\n%@\n",
                     ex.name, ex.reason, [ex.callStackSymbols componentsJoinedByString:@"\n"]];
    fprintf(stderr, "[AoE2Pad] %s", msg.UTF8String);
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs) {
        [msg writeToFile:[docs stringByAppendingPathComponent:@"aoe2pad-last-error.txt"]
              atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    AoePostDiag(@"/diag", msg, YES);
}

// Helper to replace an integer registry value by exact name using regex (safe against multi-digit values).
static NSString *AoePatchXmlInt(NSString *xml, NSString *name, long value) {
    NSString *pat = [NSString stringWithFormat:@"(<value name=\"%@\" type=\"integer\">)[0-9]+(</value>)",
                     [NSRegularExpression escapedPatternForString:name]];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
    if (!re) return xml;
    NSString *rep = [NSString stringWithFormat:@"$1%ld$2", value];
    return [re stringByReplacingMatchesInString:xml options:0 range:NSMakeRange(0, xml.length) withTemplate:rep];
}

static NSString *AoeUpsertXmlInt(NSString *xml, NSString *parentKey, NSString *name, long value) {
    NSString *pat = [NSString stringWithFormat:@"(<value name=\"%@\" type=\"integer\">)[0-9]+(</value>)",
                     [NSRegularExpression escapedPatternForString:name]];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
    if (re && [re firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)]) {
        NSString *rep = [NSString stringWithFormat:@"$1%ld$2", value];
        return [re stringByReplacingMatchesInString:xml options:0 range:NSMakeRange(0, xml.length) withTemplate:rep];
    }
    NSString *anchorPat = [parentKey isEqualToString:@"Direct3D/Config"]
        ? @"(<key name=\"Direct3D\">\\s*<key name=\"Config\">\\s*)"
        : [NSString stringWithFormat:@"(<key name=\"%@\">\\s*)", [NSRegularExpression escapedPatternForString:parentKey]];
    NSRegularExpression *are = [NSRegularExpression regularExpressionWithPattern:anchorPat options:0 error:nil];
    NSTextCheckingResult *m = are ? [are firstMatchInString:xml options:0 range:NSMakeRange(0, xml.length)] : nil;
    if (!m) return xml;
    NSString *ins = [NSString stringWithFormat:@"<value name=\"%@\" type=\"integer\">%ld</value>\n                        ", name, value];
    return [xml stringByReplacingCharactersInRange:NSMakeRange(NSMaxRange(m.range), 0) withString:ins];
}

static NSDictionary *AoeRemoteTuning;

// Optional remote tuning fetch (<Aoe2PadDiagBaseURL>/tuning.json, 1.5s timeout).
// Runs before AoeRenderScale() so scale/preset/Metal knobs apply cleanly on cold launch without USB/Mac.
static void AoeSyncRemoteTuning(void) {
    NSString *base = AoeDiagBaseURL();
    if (!base.length) return;
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"/tuning.json"]];
    if (!url) return;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 1.5;
    cfg.timeoutIntervalForResource = 2.0;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    [[sess dataTaskWithURL:url completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        NSHTTPURLResponse *hr = [r isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)r : nil;
        if (!e && hr && hr.statusCode == 200 && d.length > 2) respData = d;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));
    [sess finishTasksAndInvalidate];
    if (!respData) return;
    id obj = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return;
    NSDictionary *dict = (NSDictionary *)obj;
    AoeRemoteTuning = dict;

    // Persist scale & max_drawables to Documents/aoe2pad-tuning.txt (read by RenderScale.h & WindowViewHost.m).
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length) {
        NSMutableString *txt = [NSMutableString string];
        if (dict[@"scale"]) [txt appendFormat:@"scale=%@\n", dict[@"scale"]];
        if (dict[@"max_drawables"]) [txt appendFormat:@"max_drawables=%@\n", dict[@"max_drawables"]];
        if (txt.length) {
            [txt writeToFile:[docs stringByAppendingPathComponent:@"aoe2pad-tuning.txt"]
                  atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
    AoeBootLog("remote tuning applied: %s", [[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding].UTF8String);
}

// First-run & per-launch Feral Preferences Data sync:
// - Skips macOS pre-game launcher & crash recovery prompts (CrashCounter=0, GameOptionsDialogShouldShow=0)
// - Syncs ScreenW/ScreenH to exact native 4:3 backing pixels for current RenderScale (zero stretching)
// - Enables SKIPINTRO via MacDoze ExtraCommandLine so launch goes straight into AoE2
static void AoeApplyFeralFirstRunPrefs(UIScreen *screen) {
    NSUserDefaults *defs = NSUserDefaults.standardUserDefaults;
    NSString *support = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                         stringByAppendingPathComponent:@"Feral Interactive/Age Of Empires II"];
    NSString *prefsPath = [support stringByAppendingPathComponent:@"Preferences Data"];
    [NSFileManager.defaultManager createDirectoryAtPath:support withIntermediateDirectories:YES attributes:nil error:nil];

    UIScreen *sc = screen ?: UIScreen.mainScreen;
    CGRect sb = sc.bounds;
    CGFloat ptW = MAX(sb.size.width, sb.size.height);
    CGFloat ptH = MIN(sb.size.width, sb.size.height);
    if (ptW < 640 || ptH < 480) { ptW = 1376; ptH = 1032; }
    CGFloat scale = AoeRenderScale(sc);
    long pixW = lround(ptW * scale);
    long pixH = lround(ptH * scale);
    BOOL skipIntro = ![defs boolForKey:@"Aoe2PadPlayIntro"];

    NSString *xml = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<registry>\n"
        "  <key name=\"HKEY_CURRENT_USER\">\n"
        "    <key name=\"Software\">\n"
        "      <key name=\"Feral Interactive\">\n"
        "        <key name=\"Age Of Empires II\">\n"
        "          <key name=\"Setup\">\n"
        "            <value name=\"GameOptionsDialogShouldShow\" type=\"integer\">0</value>\n"
        "            <value name=\"AllowSendCrashReports\" type=\"integer\">0</value>\n"
        "            <value name=\"AllowSendUsageData\" type=\"integer\">0</value>\n"
        "            <value name=\"GameOptionsDialogShown\" type=\"integer\">1</value>\n"
        "            <value name=\"SpecificationFirstLaunchCheck\" type=\"integer\">1</value>\n"
        "            <value name=\"SoftwareUpdatedAskedUser\" type=\"integer\">1</value>\n"
        "            <value name=\"TotalLaunchCount\" type=\"integer\">1</value>\n"
        "            <value name=\"CrashCounter\" type=\"integer\">0</value>\n"
        "            <key name=\"Apple M4 GPU\">\n"
        "              <value name=\"FullScreen\" type=\"integer\">1</value>\n"
        "              <value name=\"ScreenW\" type=\"integer\">%ld</value>\n"
        "              <value name=\"ScreenH\" type=\"integer\">%ld</value>\n"
        "            </key>\n"
        "            <key name=\"SpecificationAlerts\">\n"
        "              <value name=\"FnMapping\" type=\"integer\">1</value>\n"
        "              <value name=\"MiddleMouseBinding\" type=\"integer\">1</value>\n"
        "              <value name=\"ModWarning_1_2RC9\" type=\"integer\">1</value>\n"
        "            </key>\n"
        "          </key>\n"
        "        </key>\n"
        "      </key>\n"
        "      <key name=\"MacDoze\">\n"
        "        <key name=\"Config\">\n"
        "          <value name=\"ExtraCommandLine\" type=\"string\">%@</value>\n"
        "          <value name=\"ExtraCommandLineEnabled\" type=\"integer\">%d</value>\n"
        "        </key>\n"
        "      </key>\n"
        "      <key name=\"Microsoft\">\n"
        "        <key name=\"Microsoft Games\">\n"
        "          <key name=\"Age of Empires II DE\">\n"
        "            <value name=\"UI Scale\" type=\"integer\">125</value>\n"
        "            <value name=\"Graphics 2x\" type=\"integer\">0</value>\n"
        "            <value name=\"FreshStart\" type=\"integer\">0</value>\n"
        "            <value name=\"LastRunBuildVersion\" type=\"integer\">185872</value>\n"
        "          </key>\n"
        "        </key>\n"
        "      </key>\n"
        "    </key>\n"
        "  </key>\n"
        "</registry>\n", pixW, pixH, skipIntro ? @"SKIPINTRO" : @"", skipIntro ? 1 : 0];
    if (![NSFileManager.defaultManager fileExistsAtPath:prefsPath]) {
        [xml writeToFile:prefsPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    } else {
        // Always reset CrashCounter / launcher dialog and keep ScreenW/ScreenH locked to exact 4:3 backing pixels.
        NSString *cur = [NSString stringWithContentsOfFile:prefsPath encoding:NSUTF8StringEncoding error:nil];
        if (cur.length) {
            NSString *patched = cur;
            patched = AoePatchXmlInt(patched, @"CrashCounter", 0);
            patched = AoePatchXmlInt(patched, @"GameOptionsDialogShouldShow", 0);
            patched = AoePatchXmlInt(patched, @"QuitIntentional", 1);
            patched = AoePatchXmlInt(patched, @"FullScreen", 1);
            patched = AoePatchXmlInt(patched, @"ScreenW", pixW);
            patched = AoePatchXmlInt(patched, @"ScreenH", pixH);
            patched = AoePatchXmlInt(patched, @"MillisecondsInitDelayTimeout", 500);
            patched = AoePatchXmlInt(patched, @"InitialisePlayFabBeforeIntros", 0);
            patched = AoePatchXmlInt(patched, @"SkipSteamInstallChecks", 1);
            if (AoeRemoteTuning) {
                NSDictionary *t = AoeRemoteTuning;
                if (t[@"preset"]) patched = AoeUpsertXmlInt(patched, @"Age of Empires II DE", @"Graphics Preset", [t[@"preset"] longValue]);
                if (t[@"ui_scale"]) patched = AoePatchXmlInt(patched, @"UI Scale", [t[@"ui_scale"] longValue]);
                if (t[@"threaded_encoding"]) patched = AoeUpsertXmlInt(patched, @"Direct3D/Config", @"MetalUseThreadedEncoding", [t[@"threaded_encoding"] longValue]);
                if (t[@"residency_sets"]) patched = AoeUpsertXmlInt(patched, @"Direct3D/Config", @"MetalUseResidencySets", [t[@"residency_sets"] longValue]);
                if (t[@"pass_batching"]) patched = AoeUpsertXmlInt(patched, @"Direct3D/Config", @"MetalUsePassBatching", [t[@"pass_batching"] longValue]);
                if (t[@"placement_heaps"]) patched = AoeUpsertXmlInt(patched, @"Direct3D/Config", @"MetalUsePlacementHeaps", [t[@"placement_heaps"] longValue]);
                if (t[@"uma"]) patched = AoeUpsertXmlInt(patched, @"Direct3D/Config", @"EnableCacheCoherentUMA", [t[@"uma"] longValue]);
                if ([t[@"reset_pc_rating"] boolValue]) patched = AoePatchXmlInt(patched, @"PC Rating", 0);
            }
            if (skipIntro) {
                patched = AoePatchXmlInt(patched, @"ExtraCommandLineEnabled", 1);
                patched = [patched stringByReplacingOccurrencesOfString:@"<value name=\"ExtraCommandLine\" type=\"string\"></value>"
                                                             withString:@"<value name=\"ExtraCommandLine\" type=\"string\">SKIPINTRO</value>"];
            }
            if (![patched isEqualToString:cur]) {
                [patched writeToFile:prefsPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            }
        }
    }
    AOE_LOG("Feral prefs synced: %ldx%ld (%.2fx of %.0fx%.0f pt), skipIntro=%d",
            pixW, pixH, (double)scale, (double)ptW, (double)ptH, skipIntro);
    [defs setBool:YES forKey:@"Aoe2PadFeralPrefsApplied"];
}

// --- Feral Data Folder Symlink & Verification ---

static NSString *AoeLinkFeralDataFolder(NSString *imported) {
    NSString *support = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                         stringByAppendingPathComponent:@"Feral Interactive/Age Of Empires II"];
    NSString *link = [support stringByAppendingPathComponent:@"AgeOfEmpires2Data"];
    NSString *home = NSHomeDirectory();
    if (![imported hasPrefix:[home stringByAppendingString:@"/"]]) return nil;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:support withIntermediateDirectories:YES attributes:nil error:NULL];
    NSString *target = [@"../../../.." stringByAppendingPathComponent:[imported substringFromIndex:home.length + 1]];
    if (![fm destinationOfSymbolicLinkAtPath:link error:NULL] && ![fm fileExistsAtPath:link]) {
        symlink(target.fileSystemRepresentation, link.fileSystemRepresentation);
    }
    char r1[PATH_MAX] = {0}, r2[PATH_MAX] = {0};
    return (realpath(link.fileSystemRepresentation, r1) && realpath(imported.fileSystemRepresentation, r2) &&
            strcmp(r1, r2) == 0) ? link : nil;
}

static BOOL AoeDataFolderReady(NSString *dataPath) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:dataPath isDirectory:&isDir] || !isDir) return NO;
    if ([fm fileExistsAtPath:[dataPath stringByAppendingPathComponent:@".aoe2pad_downloading"]]) return NO;
    // Check core game directories exist.
    return [fm fileExistsAtPath:[dataPath stringByAppendingPathComponent:@"resources"]] &&
           [fm fileExistsAtPath:[dataPath stringByAppendingPathComponent:@"widgetui"]];
}

// --- Root View Controller ---

@interface AoeRootViewController : UIViewController
@property(nonatomic) CGSize lastSize;
@end

@implementation AoeRootViewController
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (UIEditingInteractionConfiguration)editingInteractionConfiguration API_AVAILABLE(ios(13.0)) {
    return UIEditingInteractionConfigurationNone;
}
- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskLandscape;
}
- (BOOL)shouldAutorotate { return YES; }
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize sz = self.view.bounds.size;
    if (!CGSizeEqualToSize(self.lastSize, CGSizeZero) && !CGSizeEqualToSize(self.lastSize, sz) && self.view.window.screen) {
        [NSNotificationCenter.defaultCenter postNotificationName:@"AoeUIKitDisplayGeometryDidChange"
                                                          object:self.view.window.screen];
    }
    self.lastSize = sz;
}
@end

// --- App Delegate ---

@interface AoeAppDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@property(nonatomic, strong) UIWindow *splashWindow;
@property(nonatomic, strong) UILabel *splashStatus;
@property(nonatomic) void *steamClientHandle;
@property(nonatomic) void *ipcShimHandle;
@property(nonatomic) BOOL gameStarted;
@property(nonatomic, strong) AoeDataDownloader *downloader;
- (void)showBootSplashWithStatus:(NSString *)status;
- (void)updateBootSplashStatus:(NSString *)status;
- (void)dismissBootSplash;
- (void)presentSetupScreenInVC:(UIViewController *)vc dataPath:(NSString *)dataPath hasData:(BOOL)hasData
                        lookUp:(AoeBootstrapLookUpFn)lookUp clientPath:(NSString *)clientPath initialError:(NSString *)initialError;
@end

@implementation AoeAppDelegate

- (void)showBootSplashWithStatus:(NSString *)status {
    if (self.splashWindow) {
        [self updateBootSplashStatus:status];
        return;
    }
    UIWindow *w = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.windowLevel = UIWindowLevelAlert - 1;
    w.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:1.0];
    w.userInteractionEnabled = NO;
    AoeRootViewController *svc = [AoeRootViewController new];
    svc.view.backgroundColor = w.backgroundColor;
    w.rootViewController = svc;

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [svc.view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.centerXAnchor constraintEqualToAnchor:svc.view.centerXAnchor],
        [stack.centerYAnchor constraintEqualToAnchor:svc.view.centerYAnchor],
    ]];

    UILabel *title = [UILabel new];
    title.text = @"AGE OF EMPIRES II · DEFINITIVE EDITION";
    title.font = [UIFont fontWithName:@"Georgia-Bold" size:24] ?: [UIFont boldSystemFontOfSize:24];
    title.textColor = [UIColor colorWithRed:0.91 green:0.75 blue:0.42 alpha:1.0];
    [stack addArrangedSubview:title];

    UIActivityIndicatorView *spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    spin.color = title.textColor;
    [spin startAnimating];
    [stack addArrangedSubview:spin];

    UILabel *sub = [UILabel new];
    sub.text = status;
    sub.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    sub.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    [stack addArrangedSubview:sub];

    self.splashStatus = sub;
    self.splashWindow = w;
    w.hidden = NO;

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(dismissBootSplash)
                                               name:@"AoeGameMainMenuReady" object:nil];
    // Safety auto-dismiss in case a non-standard resolution is used.
    __weak AoeAppDelegate *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [ws dismissBootSplash];
    });
}

- (void)updateBootSplashStatus:(NSString *)status {
    if (!self.splashStatus) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        self.splashStatus.text = status;
    });
}

- (void)dismissBootSplash {
    UIWindow *w = self.splashWindow;
    if (!w) return;
    self.splashWindow = nil;
    self.splashStatus = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self name:@"AoeGameMainMenuReady" object:nil];
    [UIView animateWithDuration:0.25 animations:^{ w.alpha = 0.0; } completion:^(BOOL fin) {
        (void)fin;
        w.hidden = YES;
    }];
}

- (UIInterfaceOrientationMask)application:(UIApplication *)app supportedInterfaceOrientationsForWindow:(UIWindow *)window {
    (void)app; (void)window;
    return UIInterfaceOrientationMaskLandscape;
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application {
    (void)application;
    size_t availMB = os_proc_available_memory() / (1024 * 1024);
    AOE_LOG("Memory warning received (headroom=%zu MB)", availMB);
    [NSURLCache.sharedURLCache removeAllCachedResponses];
}

- (void)applicationWillTerminate:(UIApplication *)application {
    (void)application;
    AoeBeginCleanProcessExit();
}

- (void)loadRelayConfigIfPresent {
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                      stringByAppendingPathComponent:@"AoE2PadRelay.env"];
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound) continue;
        NSString *k = [line substringToIndex:eq.location];
        NSString *v = [line substringFromIndex:eq.location + 1];
        if ([k hasPrefix:@"AOE2PAD_"]) setenv(k.UTF8String, v.UTF8String, 1);
    }
}

// The game reads its files from here (DataTreeIndex.h), some of them as copies changed for touch, with
// the menus in the shape of this screen (MenuLayouts.h).
static void AoeUseDataFolder(NSString *root) {
    CGSize s = UIScreen.mainScreen.bounds.size;
    int page = AoeLayoutHeight(s.width, s.height);
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *layouts = [caches stringByAppendingPathComponent:@"MenuLayouts"];
    if ([NSFileManager.defaultManager createDirectoryAtPath:layouts withIntermediateDirectories:YES attributes:nil error:nil]) {
        setenv("AOE2PAD_LAYOUT_DIR", layouts.fileSystemRepresentation, 1);
        if (GCKeyboard.coalescedKeyboard) setenv("AOE2PAD_KEYBOARD", "1", 1);
        if (page) setenv("AOE2PAD_PAGE_HEIGHT", [NSString stringWithFormat:@"%d", page].UTF8String, 1);
    }
    setenv("AOE2PAD_DATA_INDEX_ROOT", root.fileSystemRepresentation, 1);
}

- (BOOL)launchGameWithData:(NSString *)dataPath {
    if (self.gameStarted) return YES;
    self.gameStarted = YES;
    NSString *linked = AoeLinkFeralDataFolder(dataPath);
    char supportReal[PATH_MAX] = {0};
    NSString *indexRoot = dataPath;
    if (linked && realpath(linked.stringByDeletingLastPathComponent.fileSystemRepresentation, supportReal)) {
        indexRoot = [@(supportReal) stringByAppendingPathComponent:@"AgeOfEmpires2Data"];
    }
    AoeUseDataFolder(indexRoot);
    AoeApplyFeralFirstRunPrefs(self.window.screen);
    size_t availMB = os_proc_available_memory() / (1024 * 1024);
    NSString *launchMsg = [NSString stringWithFormat:@"LAUNCH_GAME mem_headroom=%zuMB scale=%.1fx data=%@",
                           availMB, (double)AoeRenderScale(self.window.screen), indexRoot];
    AOE_LOG("%s", launchMsg.UTF8String);
    AoePostDiag(@"/diag", launchMsg, NO);
    AoeBenchMarkGameLaunch();
    dispatch_async(dispatch_get_main_queue(), ^{
        AoeInvokeOriginalLaunchAfterUIKitReady();
    });
    return YES;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    (void)app; (void)options;
    return AoeTesterLinkOpens(url);
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)application; (void)options;
    NSSetUncaughtExceptionHandler(&AoeUncaughtExceptionHandler);
    AoeSyncRemoteTuning();
    AoeBenchStartIfEnabled();
    [AoeSteamRoute silenceValveCrashReporting];
    [self loadRelayConfigIfPresent];

    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    AoeRootViewController *vc = [AoeRootViewController new];
    self.window.rootViewController = vc;
    self.window.backgroundColor = UIColor.blackColor;
    vc.view.backgroundColor = UIColor.blackColor;
    [self.window makeKeyAndVisible];
    AoeTesterLinkCheckLaunch();

    // Settings -> Sign out of Steam
    NSUserDefaults *defs = NSUserDefaults.standardUserDefaults;
    if ([defs boolForKey:@"Aoe2PadSteamSignOut"]) {
        [AoeSteamRoute forgetAccount];
        [defs setBool:NO forKey:@"Aoe2PadSteamSignOut"];
    }

    // Start native in-process Steam IPC Mach responder (replaces Valve's ipcserver).
    NSString *ipcPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SteamIPCShim.dylib"];
    self.ipcShimHandle = dlopen(ipcPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    const char *ipcErr = self.ipcShimHandle ? "ok" : (dlerror() ?: "null");
    int (*startIPC)(void) = self.ipcShimHandle ? dlsym(self.ipcShimHandle, "AoeStartLocalSteamIPC") : NULL;
    AoeBootstrapLookUpFn lookUp = self.ipcShimHandle ? (AoeBootstrapLookUpFn)dlsym(self.ipcShimHandle, "bootstrap_look_up") : NULL;
    if (startIPC) startIPC();

    NSString *clientPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/steamclient.dylib"];
    self.steamClientHandle = dlopen(clientPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    const char *cliErr = self.steamClientHandle ? "ok" : (dlerror() ?: "null");

    NSString *dataPath = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                          stringByAppendingPathComponent:@"AgeOfEmpires2Data"];
    BOOL hasData = AoeDataFolderReady(dataPath);
    BOOL preferMacRelay = [defs boolForKey:@"Aoe2PadUseMacRelay"] && getenv("AOE2PAD_RELAY_HOST") != NULL;
    AoeBootLog("boot: ipc=%s client=%s hasData=%d hasAccount=%d bounds=%.0fx%.0f scale=%.2f",
               ipcErr, cliErr, hasData, [AoeSteamRoute hasAccount],
               (double)self.window.bounds.size.width, (double)self.window.bounds.size.height,
               (double)AoeRenderScale(self.window.screen));

    // Pre-warm DataTreeIndex in background at t=0 so it overlaps with Steam logon.
    if (hasData) {
        NSString *linked = AoeLinkFeralDataFolder(dataPath);
        char supportReal[PATH_MAX] = {0};
        NSString *indexRoot = dataPath;
        if (linked && realpath(linked.stringByDeletingLastPathComponent.fileSystemRepresentation, supportReal)) {
            indexRoot = [@(supportReal) stringByAppendingPathComponent:@"AgeOfEmpires2Data"];
        }
        AoeUseDataFolder(indexRoot);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            struct stat st;
            stat([indexRoot stringByAppendingPathComponent:@"resources"].fileSystemRepresentation, &st);
        });
    }

    // Fast path: Stock MacBook Neo Relay mode enabled & data present.
    if (preferMacRelay && hasData) {
        return [self launchGameWithData:dataPath];
    }

    // Direct instant-launch path: data ready & Steam already signed in -> show sleek
    // native loading splash (auto-fades on first full-res frame), connect Steam, jump into AoE2!
    __weak AoeAppDelegate *weakSelf = self;
    BOOL showLauncher = [defs boolForKey:@"Aoe2PadShowLauncher"];
    if (hasData && [AoeSteamRoute hasAccount] && self.steamClientHandle && lookUp && !showLauncher) {
        AoeBootLog("entering QuickLaunch path");
        [self showBootSplashWithStatus:@"Connecting to Steam…"];
        [AoeSteamRoute startWithClient:self.steamClientHandle path:clientPath lookUp:lookUp
            status:^(NSString *msg) {
                AoeBootLog("QuickLaunch status: %s", msg.UTF8String);
                [weakSelf updateBootSplashStatus:msg];
            }
            completion:^(NSString *err) {
                if (!err) {
                    AoeBootLog("QuickLaunch steam ready -> launchGameWithData");
                    [weakSelf updateBootSplashStatus:@"Loading game engine & assets…"];
                    AoeBenchMarkSteamReady();
                    [weakSelf launchGameWithData:dataPath];
                    return;
                }
                AoeBootLog("QuickLaunch error: %s", err.UTF8String);
                [weakSelf dismissBootSplash];
                AoePostDiag(@"/diag", [NSString stringWithFormat:@"QUICKLAUNCH_ERR %@", err], NO);
                [weakSelf presentSetupScreenInVC:vc dataPath:dataPath hasData:YES lookUp:lookUp clientPath:clientPath initialError:err];
            }];
        return YES;
    }

    [self presentSetupScreenInVC:vc dataPath:dataPath hasData:hasData lookUp:lookUp clientPath:clientPath initialError:nil];
    return YES;
}

- (void)presentSetupScreenInVC:(UIViewController *)vc dataPath:(NSString *)dataPath hasData:(BOOL)hasData
                        lookUp:(AoeBootstrapLookUpFn)lookUp clientPath:(NSString *)clientPath initialError:(NSString *)initialError {
    // Build clean dark-gold Setup / Steam Sign-In screen (only shown for first-time setup or Steam sign-in error).
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:vc.view.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.13 alpha:1.0];
    [vc.view addSubview:scroll];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 16;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintGreaterThanOrEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:44],
        [stack.trailingAnchor constraintLessThanOrEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-44],
        [stack.centerXAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.centerXAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:48],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-48],
        [stack.widthAnchor constraintLessThanOrEqualToConstant:780],
        [scroll.contentLayoutGuide.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    UIColor *gold = [UIColor colorWithRed:0.88 green:0.71 blue:0.40 alpha:1.0];
    UIColor *muted = [UIColor colorWithWhite:0.75 alpha:1.0];

    UILabel *(^addLabel)(NSString *, CGFloat, UIFontWeight, UIColor *) = ^UILabel *(NSString *t, CGFloat sz, UIFontWeight w, UIColor *c) {
        UILabel *l = [UILabel new];
        l.text = t;
        l.font = [UIFont systemFontOfSize:sz weight:w];
        l.textColor = c;
        l.numberOfLines = 0;
        [stack addArrangedSubview:l];
        return l;
    };

    addLabel(@"AOE2PAD · M4 NATIVE", 16, UIFontWeightBold, gold);
    addLabel(@"Age of Empires II: Definitive Edition", 32, UIFontWeightBold, UIColor.whiteColor);
    UILabel *statusLabel = addLabel(initialError ?: @"Initializing…", 20, UIFontWeightSemibold, UIColor.whiteColor);
    UIStackView *actions = [UIStackView new];
    actions.spacing = 12;
    [stack addArrangedSubview:actions];

    size_t memMB = os_proc_available_memory() / (1024 * 1024);
    UILabel *metaLabel = addLabel([NSString stringWithFormat:@"Game data · %@   |   Memory budget · %.1f GB   |   Render scale · %.1fx",
              hasData ? @"Ready" : @"Downloading via fast stream…",
              (double)memMB / 1024.0,
              (double)AoeRenderScale(self.window.screen)],
             15, UIFontWeightMedium, muted);

    UIButton *(^makeButton)(NSString *, void (^)(void)) = ^UIButton *(NSString *title, void (^tap)(void)) {
        UIButtonConfiguration *cfg = UIButtonConfiguration.filledButtonConfiguration;
        cfg.baseBackgroundColor = gold;
        cfg.baseForegroundColor = UIColor.blackColor;
        cfg.title = title;
        return [UIButton buttonWithConfiguration:cfg primaryAction:[UIAction actionWithHandler:^(UIAction *a) { (void)a; tap(); }]];
    };

    __weak AoeAppDelegate *weakSelf = self;
    __block BOOL dataReady = hasData;
    __block BOOL steamReady = NO;
    __block UIView *signInPanel = nil;
    __block void (^showSignIn)(void) = nil;

    void (^maybeLaunchGame)(void) = ^{
        if (dataReady && steamReady && [weakSelf launchGameWithData:dataPath]) {
            [scroll removeFromSuperview];
        }
    };

    // Live Game Data Transfer Progress Card (auto-starts if AgeOfEmpires2Data isn't installed yet).
    if (!hasData) {
        UIView *card = [UIView new];
        card.backgroundColor = [UIColor colorWithRed:0.13 green:0.16 blue:0.21 alpha:1.0];
        card.layer.cornerRadius = 14;
        card.layer.borderWidth = 1;
        card.layer.borderColor = [gold colorWithAlphaComponent:0.35].CGColor;
        [stack addArrangedSubview:card];

        UIStackView *cStack = [UIStackView new];
        cStack.axis = UILayoutConstraintAxisVertical;
        cStack.spacing = 10;
        cStack.translatesAutoresizingMaskIntoConstraints = NO;
        [card addSubview:cStack];
        [NSLayoutConstraint activateConstraints:@[
            [cStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
            [cStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
            [cStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:18],
            [cStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-18],
        ]];

        UILabel *dlTitle = [UILabel new];
        dlTitle.text = @"FAST GAME DATA TRANSFER (4× PARALLEL STREAM)";
        dlTitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        dlTitle.textColor = gold;
        [cStack addArrangedSubview:dlTitle];

        UIProgressView *progBar = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        progBar.progressTintColor = gold;
        progBar.trackTintColor = [UIColor colorWithWhite:1.0 alpha:0.15];
        progBar.progress = 0.0;
        progBar.transform = CGAffineTransformMakeScale(1.0, 2.5);
        [cStack addArrangedSubview:progBar];

        UILabel *dlStats = [UILabel new];
        dlStats.text = @"Connecting to asset mirror…";
        dlStats.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightSemibold];
        dlStats.textColor = UIColor.whiteColor;
        dlStats.numberOfLines = 0;
        [cStack addArrangedSubview:dlStats];

        UILabel *dlDetail = [UILabel new];
        dlDetail.text = @"You can sign in to Steam below while the game files stream & extract automatically.";
        dlDetail.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
        dlDetail.textColor = muted;
        dlDetail.numberOfLines = 0;
        [cStack addArrangedSubview:dlDetail];

        UIStackView *dlActions = [UIStackView new];
        dlActions.spacing = 10;
        [cStack addArrangedSubview:dlActions];

        __block void (^kickDownload)(void) = nil;
        kickDownload = ^{
            for (UIView *v in dlActions.arrangedSubviews) [v removeFromSuperview];
            weakSelf.downloader = [AoeDataDownloader new];
            [weakSelf.downloader startWithManifestURL:[AoeDataDownloader defaultManifestURL]
                                              destDir:dataPath
                progress:^(int64_t doneBytes, int64_t totalBytes, NSInteger doneShards, NSInteger totalShards, double bps, NSString *detail) {
                    float frac = totalBytes > 0 ? (float)((double)doneBytes / (double)totalBytes) : 0.0f;
                    [progBar setProgress:MIN(1.0f, MAX(0.0f, frac)) animated:YES];
                    double doneGB = (double)doneBytes / 1e9;
                    double totalGB = (double)totalBytes / 1e9;
                    double mbps = bps / 1e6;
                    NSString *etaStr = @"--:--";
                    if (bps > 100000.0 && totalBytes > doneBytes) {
                        int remSec = (int)((double)(totalBytes - doneBytes) / bps);
                        etaStr = [NSString stringWithFormat:@"%dm %02ds", remSec / 60, remSec % 60];
                    }
                    dlStats.text = [NSString stringWithFormat:@"%.2f / %.2f GB (%.1f%%) · %.1f MB/s · ETA %@",
                                    doneGB, totalGB, frac * 100.0, mbps, etaStr];
                    dlDetail.text = [NSString stringWithFormat:@"%@  (Shards %ld/%ld · auto-resumes on reconnect)",
                                     detail, (long)doneShards, (long)totalShards];
                }
                completion:^(NSError *err) {
                    if (!err) {
                        dataReady = YES;
                        progBar.progress = 1.0f;
                        dlStats.text = @"Game data ready (100% extracted & verified)";
                        dlDetail.text = steamReady ? @"Launching Age of Empires II: Definitive Edition…" : @"Complete Steam sign-in below to launch.";
                        metaLabel.text = [NSString stringWithFormat:@"Game data · Ready   |   Memory budget · %.1f GB   |   Render scale · %.1fx",
                                          (double)memMB / 1024.0, (double)AoeRenderScale(weakSelf.window.screen)];
                        maybeLaunchGame();
                    } else {
                        dlStats.text = [NSString stringWithFormat:@"Paused: %@", err.localizedDescription];
                        dlDetail.text = @"Already completed shards are saved. Tap Resume to continue.";
                        [dlActions addArrangedSubview:makeButton(@"Resume Download", ^{ kickDownload(); })];
                    }
                }];
        };
        kickDownload();
    }

    void (^startStandalone)(void) = ^{
        if (!weakSelf.steamClientHandle || !lookUp) {
            statusLabel.text = @"Steam client library missing in app bundle.";
            return;
        }
        statusLabel.text = @"Starting Steam…";
        [AoeSteamRoute startWithClient:weakSelf.steamClientHandle path:clientPath lookUp:lookUp
            status:^(NSString *msg) { statusLabel.text = msg; }
            completion:^(NSString *err) {
                if (!err) {
                    steamReady = YES;
                    AoeBenchMarkSteamReady();
                    if (!dataReady) {
                        statusLabel.text = @"Signed in to Steam! Waiting for game data stream above to finish — will auto-launch.";
                        return;
                    }
                    maybeLaunchGame();
                    return;
                }
                statusLabel.text = err ?: @"Could not start game.";
                for (UIView *v in actions.arrangedSubviews) [v removeFromSuperview];
                [actions addArrangedSubview:makeButton(@"Retry", ^{ startStandalone(); })];
                [actions addArrangedSubview:makeButton(@"Sign in again", ^{
                    [AoeSteamRoute forgetAccount];
                    showSignIn();
                })];
            }];
    };

    showSignIn = ^{
        [signInPanel removeFromSuperview];
        signInPanel = [AoeSteamRoute signInViewWithCompletion:^{
            [signInPanel removeFromSuperview];
            startStandalone();
        }];
        [stack insertArrangedSubview:signInPanel atIndex:3];
        statusLabel.text = @"Sign in once to play online & offline natively on your iPad.";
    };

    if (getenv("AOE2PAD_RELAY_HOST") && hasData) {
        [actions addArrangedSubview:makeButton(@"Use Stock MacBook Neo Steam Relay", ^{
            if ([weakSelf launchGameWithData:dataPath]) [scroll removeFromSuperview];
        })];
    }

    if (initialError) {
        [actions addArrangedSubview:makeButton(@"Retry", ^{
            for (UIView *v in actions.arrangedSubviews) [v removeFromSuperview];
            startStandalone();
        })];
        [actions addArrangedSubview:makeButton(@"Sign in again", ^{
            for (UIView *v in actions.arrangedSubviews) [v removeFromSuperview];
            [AoeSteamRoute forgetAccount];
            showSignIn();
        })];
    } else if ([AoeSteamRoute hasAccount]) {
        startStandalone();
    } else if (self.steamClientHandle) {
        [AoeSteamRoute prepareWithClient:self.steamClientHandle];
        showSignIn();
    } else {
        statusLabel.text = @"steamclient.dylib not found. Rebuild with `scripts/aoe2pad.sh build`.";
    }
}
@end
