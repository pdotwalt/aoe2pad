// NSScreen -> UIScreen/UIWindowScene bridge with ProMotion 120 Hz, external display support, and Retina scale.
#import <UIKit/UIKit.h>
#include "AoeCompat.h"
#include "RenderScale.h"

@interface NSScreen : NSObject
@property(nonatomic, strong) UIScreen *uiScreen;
@property(nonatomic) uint32_t displayIdentifier;
+ (NSArray<NSScreen *> *)screens;
+ (NSScreen *)mainScreen;
@end

static NSMapTable<UIScreen *, NSScreen *> *AoeScreenWrappers;

static NSScreen *AoeWrapScreen(UIScreen *screen) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ AoeScreenWrappers = [NSMapTable strongToStrongObjectsMapTable]; });
    static uint32_t nextID = 1;
    @synchronized(AoeScreenWrappers) {
        NSScreen *wrapper = [AoeScreenWrappers objectForKey:screen];
        if (!wrapper) {
            wrapper = [NSScreen new];
            wrapper.uiScreen = screen;
            wrapper.displayIdentifier = nextID++;
            [AoeScreenWrappers setObject:wrapper forKey:screen];
        }
        return wrapper;
    }
}

id AoeUIKitScreenObject(UIScreen *screen) { return screen ? AoeWrapScreen(screen) : nil; }
uint32_t AoeUIKitDisplayIdentifier(UIScreen *screen) { return screen ? AoeWrapScreen(screen).displayIdentifier : 0; }

static UIWindowScene *AoeActiveWindowScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) return (UIWindowScene *)scene;
        if (scene.activationState == UISceneActivationStateForegroundInactive && !fallback) fallback = (UIWindowScene *)scene;
    }
    return fallback;
}

UIScreen *AoeActiveUIKitScreen(void) {
    UIScreen *screen = AoeActiveWindowScene().screen;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return screen ?: UIScreen.mainScreen;
#pragma clang diagnostic pop
}

CGRect AoeUIKitScreenBounds(UIScreen *screen) {
    UIWindowScene *scene = AoeActiveWindowScene();
    if (scene && scene.screen == screen) {
        CGRect bounds = scene.coordinateSpace.bounds;
        if (bounds.size.width > 0 && bounds.size.height > 0) return bounds;
    }
    return screen.bounds;
}

@implementation NSScreen
+ (NSArray<NSScreen *> *)screens {
    UIScreen *active = AoeActiveUIKitScreen();
    NSMutableArray *result = [NSMutableArray arrayWithObject:AoeWrapScreen(active)];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIScreen *screen in UIScreen.screens) {
        if (screen != active) [result addObject:AoeWrapScreen(screen)];
    }
#pragma clang diagnostic pop
    return result;
}
+ (NSScreen *)mainScreen { return self.screens.firstObject; }
+ (BOOL)screensHaveSeparateSpaces { return NO; }
- (CGRect)frame { return AoeUIKitScreenBounds(self.uiScreen); }
- (CGRect)visibleFrame { return AoeUIKitScreenBounds(self.uiScreen); }
- (CGFloat)backingScaleFactor { return AoeRenderScale(self.uiScreen); }
- (NSInteger)maximumFramesPerSecond { return self.uiScreen.maximumFramesPerSecond ?: 120; }
- (NSTimeInterval)minimumRefreshInterval { return 1.0 / (double)self.maximumFramesPerSecond; }
- (NSTimeInterval)maximumRefreshInterval { return self.minimumRefreshInterval; }
- (NSDictionary *)deviceDescription { return @{@"NSScreenNumber": @(self.displayIdentifier)}; }
- (CGRect)auxiliaryTopLeftArea { return CGRectZero; }
- (CGRect)auxiliaryTopRightArea { return CGRectZero; }

+ (BOOL)resolveClassMethod:(SEL)sel {
    AOE_LOG("UNSUPPORTED_SELECTOR +[NSScreen %s]", sel_getName(sel));
    AoeUnsupported("NSScreen");
}
+ (BOOL)resolveInstanceMethod:(SEL)sel {
    AOE_LOG("UNSUPPORTED_SELECTOR -[NSScreen %s]", sel_getName(sel));
    AoeUnsupported("NSScreen");
}
@end
