// Hardened Steam engine route controller:
// - Silences Valve Breakpad/crashhandler telemetry before loading steamclient.dylib
// - Uses a neutral, user-configurable device name (defaults to "MacBook")
// - Genuine QR/password auth -> Keychain token -> real ownership & multiplayer tickets
// - Automatic Steam Offline Mode fallback when no network is available
#import "SteamRoute.h"
#import "SteamAuth.h"
#import <Security/Security.h>
#import <Network/Network.h>
#include "AoeCompat.h"

extern void AoeBootLog(const char *fmt, ...);

static NSString *const kKeychainService = @"com.aoe2pad.steam";

static dispatch_queue_t AoeEngineQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("com.aoe2pad.steam-engine", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static BOOL AoeHasNetwork(void) {
    __block BOOL ok = YES;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    nw_path_monitor_t mon = nw_path_monitor_create();
    nw_path_monitor_set_queue(mon, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    nw_path_monitor_set_update_handler(mon, ^(nw_path_t path) {
        ok = (nw_path_get_status(path) == nw_path_status_satisfied);
        dispatch_semaphore_signal(sem);
    });
    nw_path_monitor_start(mon);
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC));
    nw_path_monitor_cancel(mon);
    return ok;
}

static void AoeInstallAppManifest(void) {
    NSString *src = [NSBundle.mainBundle pathForResource:@"SteamAppManifest_813780" ofType:@"acf"];
    if (!src) return;
    NSString *lib = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                     stringByAppendingPathComponent:@"Steam/steamapps"];
    [NSFileManager.defaultManager createDirectoryAtPath:[lib stringByAppendingPathComponent:@"common/AoE2DE"]
                            withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dst = [lib stringByAppendingPathComponent:@"appmanifest_813780.acf"];
    NSData *wanted = [NSData dataWithContentsOfFile:src];
    if (wanted && ![[NSData dataWithContentsOfFile:dst] isEqualToData:wanted]) {
        [wanted writeToFile:dst atomically:YES];
    }
}

static NSDictionary *AoeKeychainQuery(NSString *account) {
    return @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: kKeychainService,
        (__bridge id)kSecAttrAccount: account,
    };
}

static void AoeSaveToken(NSString *account, NSString *token) {
    SecItemDelete((__bridge CFDictionaryRef)AoeKeychainQuery(account));
    NSMutableDictionary *item = [AoeKeychainQuery(account) mutableCopy];
    item[(__bridge id)kSecValueData] = [token dataUsingEncoding:NSUTF8StringEncoding];
    item[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    SecItemAdd((__bridge CFDictionaryRef)item, NULL);
}

static NSString *AoeLoadToken(NSString *account) {
    NSMutableDictionary *q = [AoeKeychainQuery(account) mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef data = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &data) != errSecSuccess || !data) return nil;
    return [[NSString alloc] initWithData:(__bridge_transfer NSData *)data encoding:NSUTF8StringEncoding];
}

@implementation AoeSteamRoute

+ (void)silenceValveCrashReporting {
    // Prevent Valve's crashhandler / Breakpad from uploading iPadOS minidumps.
    setenv("STEAM_DISABLE_CRASHHANDLER", "1", 1);
    setenv("BREAKPAD_DISABLE", "1", 1);
    setenv("NO_BREAKPAD", "1", 1);
}

+ (NSString *)deviceName {
    NSString *custom = [NSUserDefaults.standardUserDefaults stringForKey:@"Aoe2PadSteamDeviceName"];
    if (custom.length > 0) return custom;
    return @"MacBook";
}

+ (BOOL)hasAccount {
    return [NSUserDefaults.standardUserDefaults stringForKey:@"Aoe2PadSteamID"].length > 0;
}

+ (NSString *)accountName {
    return [NSUserDefaults.standardUserDefaults stringForKey:@"Aoe2PadSteamAccountName"] ?: @"";
}

+ (void)forgetAccount {
    NSString *sid = [NSUserDefaults.standardUserDefaults stringForKey:@"Aoe2PadSteamID"];
    if (sid.length) SecItemDelete((__bridge CFDictionaryRef)AoeKeychainQuery(sid));
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"Aoe2PadSteamID"];
    [NSUserDefaults.standardUserDefaults setObject:@"Not signed in" forKey:@"Aoe2PadSteamAccountName"];
}

+ (void)saveSignIn:(NSDictionary *)signIn {
    NSString *sid = signIn[AoeSteamID64Key];
    NSString *name = signIn[AoeSteamAccountNameKey] ?: @"";
    AoeSaveToken(sid, signIn[AoeSteamRefreshTokenKey]);
    [NSUserDefaults.standardUserDefaults setObject:sid forKey:@"Aoe2PadSteamID"];
    [NSUserDefaults.standardUserDefaults setObject:name forKey:@"Aoe2PadSteamAccountName"];
}

+ (void)prepareWithClient:(void *)clientHandle {
    [self silenceValveCrashReporting];
    dispatch_async(AoeEngineQueue(), ^{
        AoeInstallAppManifest();
        char err[160] = {0};
        AoeSteamEngineStart(clientHandle, err, sizeof(err));
    });
}

+ (void)startWithClient:(void *)clientHandle path:(NSString *)clientPath lookUp:(AoeBootstrapLookUpFn)lookUp
                 status:(void (^)(NSString *))status completion:(void (^)(NSString *))completion {
    [self silenceValveCrashReporting];
    NSString *sid = [NSUserDefaults.standardUserDefaults stringForKey:@"Aoe2PadSteamID"] ?: @"";
    NSString *name = [self accountName];
    void (^say)(NSString *) = ^(NSString *m) { dispatch_async(dispatch_get_main_queue(), ^{ if (status) status(m); }); };
    void (^done)(NSString *) = ^(NSString *e) { dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(e); }); };

    dispatch_async(AoeEngineQueue(), ^{
        unsetenv("AOE2PAD_RELAY_HOST");
        unsetenv("AOE2PAD_RELAY_PORT");
        unsetenv("AOE2PAD_RELAY_TOKEN");

        char err[160] = {0};
        AoeInstallAppManifest();
        AoeBootLog("steam: calling AoeSteamEngineStart");
        if (!AoeSteamEngineStart(clientHandle, err, sizeof(err))) {
            AoeBootLog("steam: AoeSteamEngineStart failed: %s", err);
            done([NSString stringWithFormat:@"Steam engine failed to start (%s).", err]);
            return;
        }
        BOOL forceOffline = (getenv("AOE2PAD_FORCE_OFFLINE") != NULL);
        NSString *token = forceOffline ? @"offline" : AoeLoadToken(sid);
        AoeBootLog("steam: started ok, sid=%s tokenLen=%lu forceOffline=%d", sid.UTF8String, (unsigned long)token.length, forceOffline);
        if (!token.length) {
            done(@"Saved Steam token missing. Please sign in again.");
            return;
        }
        if (!forceOffline) AoeSteamEngineSetLoginToken(token.UTF8String, name.UTF8String);
        BOOL offline = forceOffline || !AoeHasNetwork();
        AoeBootLog("steam: AoeHasNetwork=%d calling LogOn", !offline);
        say(offline ? @"Offline — starting Steam in offline mode…"
                    : [NSString stringWithFormat:@"Signing in to Steam as %@…", name]);

        AoeSteamEngineLogOn(strtoull(sid.UTF8String, NULL, 10));
        if (offline) { usleep(500000); AoeSteamEngineLogOnOffline(); }

        BOOL (^ready)(void) = ^BOOL {
            return AoeSteamEngineLoggedOn() || (offline && AoeSteamEngineSteamID() != 0 && AoeSteamEngineOwnsApp(813780));
        };
        for (int tick = 0; tick < 2250 && !ready(); tick++) {
            if (tick == 250 || tick == 750 || tick == 1500) {
                AoeBootLog("steam: wait tick=%d connected=%d loggedOn=%d state=%d",
                           tick, AoeSteamEngineConnected(), AoeSteamEngineLoggedOn(), AoeSteamEngineLogonState());
            }
            if (tick == 1500 && !offline && !AoeSteamEngineConnected()) {
                offline = YES;
                AoeSteamEngineLogOnOffline();
                say(@"Could not reach Steam — switching to offline mode…");
            }
            usleep(20000);
        }
        AoeBootLog("steam: loop done ready=%d connected=%d loggedOn=%d",
                   ready(), AoeSteamEngineConnected(), AoeSteamEngineLoggedOn());
        if (!ready()) {
            done(offline ? @"Offline mode requires one prior online sign-in on this iPad."
                         : @"Steam sign-in timed out. Check connection or sign in again.");
            return;
        }
        BOOL owns = NO;
        for (int tick = 0; tick < 1250 && !(owns = AoeSteamEngineOwnsApp(813780)); tick++) {
            if (tick == 50) say(@"Verifying Steam library license…");
            usleep(20000);
        }
        if (!owns) {
            done(@"This Steam account does not report ownership of Age of Empires II: DE (AppID 813780).");
            return;
        }
        kern_return_t kr = AoeSteamEngineRegisterIPC(clientPath.fileSystemRepresentation, lookUp);
        done(kr == KERN_SUCCESS ? nil : @"Failed to register Steam IPC endpoint.");
    });
}

+ (UIView *)signInViewWithCompletion:(void (^)(void))signedIn {
    UIStackView *panel = [UIStackView new];
    panel.axis = UILayoutConstraintAxisVertical;
    panel.spacing = 14;
    panel.alignment = UIStackViewAlignmentLeading;

    UILabel *title = [UILabel new];
    title.text = @"Sign in to Steam";
    title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    title.textColor = UIColor.whiteColor;

    UILabel *hint = [UILabel new];
    hint.numberOfLines = 0;
    hint.text = @"Scan with the Steam mobile app (Steam Guard shield). Your refresh token is stored only in the iPad Keychain.";
    hint.font = [UIFont systemFontOfSize:16];
    hint.textColor = [UIColor colorWithWhite:0.78 alpha:1];

    UIImageView *qr = [UIImageView new];
    qr.backgroundColor = UIColor.whiteColor;
    qr.layer.magnificationFilter = kCAFilterNearest;
    [qr.widthAnchor constraintEqualToConstant:260].active = YES;
    [qr.heightAnchor constraintEqualToConstant:260].active = YES;

    UILabel *state = [UILabel new];
    state.numberOfLines = 0;
    state.text = @"Requesting QR code…";
    state.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    state.textColor = UIColor.whiteColor;

    UIButtonConfiguration *style = UIButtonConfiguration.plainButtonConfiguration;
    style.baseForegroundColor = [UIColor colorWithRed:0.88 green:0.71 blue:0.40 alpha:1];
    style.title = @"Sign in with password instead";
    style.contentInsets = NSDirectionalEdgeInsetsZero;
    UIButton *pwBtn = [UIButton buttonWithConfiguration:style primaryAction:nil];

    for (UIView *v in @[title, hint, qr, state, pwBtn]) [panel addArrangedSubview:v];

    __block BOOL finished = NO;
    void (^complete)(NSDictionary *) = ^(NSDictionary *info) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) return;
            finished = YES;
            [self saveSignIn:info];
            state.text = [NSString stringWithFormat:@"Signed in as %@.", info[AoeSteamAccountNameKey]];
            if (signedIn) signedIn();
        });
    };

    NSString *devName = [self deviceName];
    __weak UIStackView *weakPanel = panel;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (weakPanel && !finished) {
            NSString *err = nil;
            NSDictionary *info = AoeSteamQRSignIn(devName, 240, ^(NSString *challenge) {
                UIImage *img = [UIImage imageWithData:AoeSteamQRPNG(challenge, 520)];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!finished) { qr.image = img; state.text = @"Approve sign-in on your phone…"; }
                });
            }, &err);
            if (info) { complete(info); return; }
            sleep(3);
        }
    });

    __weak UIButton *weakBtn = pwBtn;
    [pwBtn addAction:[UIAction actionWithHandler:^(UIAction *a) {
        (void)a;
        UIViewController *host = weakBtn.window.rootViewController;
        while (host.presentedViewController) host = host.presentedViewController;
        UIAlertController *form = [UIAlertController alertControllerWithTitle:@"Steam Sign-In"
                                                                      message:@"Encrypted directly to Steam; password is never saved."
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [form addTextFieldWithConfigurationHandler:^(UITextField *f) {
            f.placeholder = @"Account name";
            f.autocapitalizationType = UITextAutocapitalizationTypeNone;
            f.autocorrectionType = UITextAutocorrectionTypeNo;
        }];
        [form addTextFieldWithConfigurationHandler:^(UITextField *f) {
            f.placeholder = @"Password";
            f.secureTextEntry = YES;
        }];
        [form addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        __weak UIAlertController *weakForm = form;
        [form addAction:[UIAlertAction actionWithTitle:@"Sign In" style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            (void)act;
            NSString *acc = weakForm.textFields[0].text ?: @"";
            NSString *pw = weakForm.textFields[1].text ?: @"";
            state.text = @"Signing in…";
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSString *err = nil;
                NSDictionary *info = AoeSteamPasswordSignIn(acc, pw, devName, ^NSString *(int codeType) {
                    __block NSString *code = nil;
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        UIAlertController *g = [UIAlertController alertControllerWithTitle:@"Steam Guard"
                            message:(codeType == 2 ? @"Enter email code." : @"Enter Steam Guard authenticator code.")
                            preferredStyle:UIAlertControllerStyleAlert];
                        [g addTextFieldWithConfigurationHandler:^(UITextField *f) {
                            f.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
                        }];
                        __weak UIAlertController *wg = g;
                        [g addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *c) { (void)c; dispatch_semaphore_signal(sem); }]];
                        [g addAction:[UIAlertAction actionWithTitle:@"Continue" style:UIAlertActionStyleDefault handler:^(UIAlertAction *c) { (void)c; code = wg.textFields[0].text; dispatch_semaphore_signal(sem); }]];
                        [host presentViewController:g animated:YES completion:nil];
                    });
                    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                    return code;
                }, ^{
                    dispatch_async(dispatch_get_main_queue(), ^{ state.text = @"Approve sign-in in the Steam app…"; });
                }, &err);
                if (info) { complete(info); return; }
                dispatch_async(dispatch_get_main_queue(), ^{ if (!finished) state.text = err ?: @"Sign-in failed."; });
            });
        }]];
        [host presentViewController:form animated:YES completion:nil];
    }] forControlEvents:UIControlEventPrimaryActionTriggered];

    return panel;
}

@end
