// NSApplication / NSApplicationMain -> UIApplicationMain lifecycle bridge.
// Handles clean quit teardown, Steam engine shutdown, and Feral SKIPINTRO handoff.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <stdatomic.h>
#include "AoeCompat.h"

extern void AoeInstallTouchPointer(void);
extern void AoeInstallGameBridge(void);
extern void AoeInstallNativeViewCompatibility(void);
extern void AoeUpdateVisibleGameWindows(void);
extern void AoeBeginCleanProcessExit(void) __attribute__((weak_import));
extern void AoeBootLog(const char *fmt, ...);

@class AoeEventQueue;

@interface NSApplication : UIResponder
@property(nonatomic, weak) id delegate;
@property(nonatomic, strong) NSMutableArray *lifecycleObservers;
@property(nonatomic, strong) AoeEventQueue *eventQueue;
@property(nonatomic, strong) id deMainMenu;
@property(nonatomic) NSUInteger dePresentationOptions;
@property(nonatomic) BOOL deTerminating;
+ (instancetype)sharedApplication;
- (BOOL)isActive;
- (BOOL)isHidden;
- (void)stop:(id)sender;
- (void)terminate:(id)sender;
- (void)replyToApplicationShouldTerminate:(BOOL)shouldTerminate;
- (id)dockTile;
@end

NSApplication *NSApp;
static atomic_bool AoeAppLoopRunning;

static IMP AoeFindOptionalMethod(id obj, SEL sel) {
    if (!obj || !sel) return NULL;
    for (Class cls = object_getClass(obj); cls; cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        IMP found = NULL;
        for (unsigned i = 0; i < count; i++) {
            if (sel_isEqual(method_getName(methods[i]), sel)) {
                found = method_getImplementation(methods[i]);
                break;
            }
        }
        free(methods);
        if (found) return found;
    }
    return NULL;
}

@implementation NSApplication
+ (instancetype)sharedApplication {
    if (!NSApp) NSApp = [[self alloc] init];
    return (id)NSApp;
}
- (instancetype)init {
    if ((self = [super init])) {
        NSApp = self;
        self.lifecycleObservers = [NSMutableArray array];
        self.eventQueue = [NSClassFromString(@"AoeEventQueue") new];
        __weak NSApplication *weakSelf = self;
        NSArray *transitions = @[
            @[UIApplicationDidBecomeActiveNotification, @"NSApplicationDidBecomeActiveNotification", @"applicationDidBecomeActive:"],
            @[UIApplicationWillResignActiveNotification, @"NSApplicationWillResignActiveNotification", @"applicationDidResignActive:"],
            @[UIApplicationWillTerminateNotification, @"NSApplicationWillTerminateNotification", @"applicationWillTerminate:"],
        ];
        for (NSArray *t in transitions) {
            id tok = [NSNotificationCenter.defaultCenter addObserverForName:t[0] object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    NSApplication *app = weakSelf;
                    if (!app) return;
                    NSNotification *mapped = [NSNotification notificationWithName:t[1] object:app];
                    [NSNotificationCenter.defaultCenter postNotification:mapped];
                    SEL sel = NSSelectorFromString(t[2]);
                    IMP imp = AoeFindOptionalMethod(app.delegate, sel);
                    if (imp) ((void (*)(id, SEL, id))imp)(app.delegate, sel, mapped);
                }];
            [self.lifecycleObservers addObject:tok];
        }
    }
    return self;
}
- (BOOL)isActive { return UIApplication.sharedApplication.applicationState == UIApplicationStateActive; }
- (BOOL)isHidden { return UIApplication.sharedApplication.applicationState == UIApplicationStateBackground; }
- (BOOL)isRunning { return atomic_load(&AoeAppLoopRunning); }
- (void)stop:(id)sender {
    (void)sender;
    atomic_store(&AoeAppLoopRunning, false);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}
- (void)finishTermination {
    if (self.deTerminating) return;
    self.deTerminating = YES;
    atomic_store(&AoeAppLoopRunning, false);
    NSNotification *note = [NSNotification notificationWithName:@"NSApplicationWillTerminateNotification" object:self];
    [NSNotificationCenter.defaultCenter postNotification:note];
    SEL sel = sel_registerName("applicationWillTerminate:");
    IMP imp = AoeFindOptionalMethod(self.delegate, sel);
    if (imp) ((void (*)(id, SEL, id))imp)(self.delegate, sel, note);
    if (AoeBeginCleanProcessExit) AoeBeginCleanProcessExit();
    fflush(NULL);
    exit(0);
}
- (void)terminate:(id)sender {
    (void)sender;
    AoeBootLog("NSApplication terminate: called");
    SEL sel = sel_registerName("applicationShouldTerminate:");
    IMP imp = AoeFindOptionalMethod(self.delegate, sel);
    NSUInteger reply = 1; // NSTerminateNow
    if (imp) reply = ((NSUInteger (*)(id, SEL, id))imp)(self.delegate, sel, self);
    if (reply == 0 || reply == 2) return;
    [self finishTermination];
}
- (void)replyToApplicationShouldTerminate:(BOOL)shouldTerminate {
    if (shouldTerminate) [self finishTermination];
}
- (void)activateIgnoringOtherApps:(BOOL)ignore { (void)ignore; }
- (id)mainMenu { return self.deMainMenu; }
- (void)setMainMenu:(id)menu { self.deMainMenu = menu; }
- (void)setPresentationOptions:(NSUInteger)options { self.dePresentationOptions = options; }
- (NSUInteger)presentationOptions { return self.dePresentationOptions; }
- (id)nextEventMatchingMask:(NSUInteger)mask untilDate:(NSDate *)date inMode:(NSString *)mode dequeue:(BOOL)dequeue {
    return ((id (*)(id, SEL, NSUInteger, id, id, BOOL))objc_msgSend)(
        self.eventQueue, sel_registerName("next:until:mode:dequeue:"), mask, date, mode, dequeue);
}
- (void)postEvent:(id)event atStart:(BOOL)atStart {
    ((void (*)(id, SEL, id, BOOL))objc_msgSend)(
        self.eventQueue, sel_registerName("post:atStart:"), event, atStart);
}
- (void)sendEvent:(id)event {
    if (!event) return;
    id window = ((id (*)(id, SEL))objc_msgSend)(event, sel_registerName("window"));
    if (window) ((void (*)(id, SEL, id))objc_msgSend)(window, sel_registerName("sendEvent:"), event);
}
- (void)updateWindows {
    [NSNotificationCenter.defaultCenter postNotificationName:@"NSApplicationWillUpdateNotification" object:self];
    AoeUpdateVisibleGameWindows();
    [NSNotificationCenter.defaultCenter postNotificationName:@"NSApplicationDidUpdateNotification" object:self];
}
- (id)dockTile { return nil; }
+ (BOOL)resolveClassMethod:(SEL)sel {
    AOE_LOG("UNSUPPORTED_SELECTOR +[NSApplication %s]", sel_getName(sel));
    AoeUnsupported("NSApplication");
}
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    AOE_LOG("UNSUPPORTED_SELECTOR -[NSApplication %s]", sel_getName(sel));
    AoeUnsupported("NSApplication");
}
@end

// --- NSWorkspace & NSRunningApplication ---

@interface NSWorkspace : NSObject
@property(nonatomic, strong, readonly) NSNotificationCenter *notificationCenter;
+ (instancetype)sharedWorkspace;
@end
@implementation NSWorkspace
+ (instancetype)sharedWorkspace {
    static NSWorkspace *ws;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ws = [self new]; });
    return ws;
}
- (instancetype)init {
    if ((self = [super init])) _notificationCenter = [NSNotificationCenter new];
    return self;
}
@end

@interface NSRunningApplication : NSObject
+ (NSArray *)runningApplicationsWithBundleIdentifier:(NSString *)identifier;
+ (instancetype)currentApplication;
@end
@implementation NSRunningApplication
+ (instancetype)currentApplication {
    static NSRunningApplication *app;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ app = [self new]; });
    return app;
}
+ (NSArray *)runningApplicationsWithBundleIdentifier:(NSString *)identifier {
    if ([identifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]) return @[self.currentApplication];
    return @[];
}
- (pid_t)processIdentifier { return getpid(); }
- (NSString *)bundleIdentifier { return NSBundle.mainBundle.bundleIdentifier; }
- (NSURL *)bundleURL { return NSBundle.mainBundle.bundleURL; }
- (NSURL *)executableURL { return NSBundle.mainBundle.executableURL; }
- (BOOL)isTerminated { return NO; }
- (BOOL)isActive { return UIApplication.sharedApplication.applicationState == UIApplicationStateActive; }
@end

// --- Game Launch Handoff ---

static NSApplication *AoeCreateOriginalApplication(void) {
    NSString *cfgPath = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"AoE2PadConfig.json"];
    NSData *data = [NSData dataWithContentsOfFile:cfgPath];
    NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    NSString *clsName = cfg[@"principal_class"] ?: @"CFeralNSApplication";
    Class principal = NSClassFromString(clsName);
    if (!principal || ![principal isSubclassOfClass:NSApplication.class]) {
        AOE_LOG("Principal class %s missing, falling back to NSApplication", clsName.UTF8String);
        principal = NSApplication.class;
    }
    return [principal sharedApplication];
}

__attribute__((visibility("default")))
void AoeInvokeOriginalLaunchAfterUIKitReady(void) {
    atomic_store(&AoeAppLoopRunning, true);
    AoeInstallNativeViewCompatibility();
    AoeInstallTouchPointer();
    AoeInstallGameBridge();
    NSApplication *app = AoeCreateOriginalApplication();
    app.delegate = app;
    AOE_LOG("Invoking Feral applicationDidFinishLaunching: on %s", class_getName(app.class));
    NSNotification *note = [NSNotification notificationWithName:@"NSApplicationDidFinishLaunchingNotification" object:app];
    ((void (*)(id, SEL, id))objc_msgSend)(app.delegate, sel_registerName("applicationDidFinishLaunching:"), note);
}

int NSApplicationMain(int argc, const char **argv) {
    // Inject SKIPINTRO into argv before Feral/UIKit if not already present (no hardcoded binary offsets!).
    static const char *patchedArgv[64];
    int patchedArgc = 0;
    BOOL hasSkip = NO;
    for (int i = 0; i < argc && patchedArgc < 62; i++) {
        patchedArgv[patchedArgc++] = argv[i];
        if (strcmp(argv[i], "SKIPINTRO") == 0) hasSkip = YES;
    }
    if (!hasSkip && ![NSUserDefaults.standardUserDefaults boolForKey:@"Aoe2PadPlayIntro"]) {
        patchedArgv[patchedArgc++] = "SKIPINTRO";
    }
    patchedArgv[patchedArgc] = NULL;

    NSApplication *app = AoeCreateOriginalApplication();
    app.delegate = app;
    atomic_store(&AoeAppLoopRunning, true);
    int res = UIApplicationMain(patchedArgc, (char **)patchedArgv, nil, @"AoeAppDelegate");
    atomic_store(&AoeAppLoopRunning, false);
    return res;
}
