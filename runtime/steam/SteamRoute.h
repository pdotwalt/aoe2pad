#pragma once
#import <UIKit/UIKit.h>
#include "SteamEngineHost.h"

@interface AoeSteamRoute : NSObject
+ (BOOL)hasAccount;
+ (NSString *)accountName;
+ (NSString *)deviceName;
+ (void)forgetAccount;
+ (void)silenceValveCrashReporting;
+ (void)prepareWithClient:(void *)clientHandle;
+ (void)startWithClient:(void *)clientHandle
                   path:(NSString *)clientPath
                 lookUp:(AoeBootstrapLookUpFn)lookUp
                 status:(void (^)(NSString *message))status
             completion:(void (^)(NSString *error))completion;
+ (UIView *)signInViewWithCompletion:(void (^)(void))signedIn;
@end
