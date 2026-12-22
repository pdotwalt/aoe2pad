#pragma once
#import <Foundation/Foundation.h>

extern NSString *const AoeSteamRefreshTokenKey;
extern NSString *const AoeSteamAccountNameKey;
extern NSString *const AoeSteamID64Key;

typedef void (^AoeSteamChallengeHandler)(NSString *challengeURL);

NSDictionary *AoeSteamQRSignIn(NSString *deviceName, NSTimeInterval timeout,
                               AoeSteamChallengeHandler onChallenge, NSString **error);

NSDictionary *AoeSteamPasswordSignIn(NSString *accountName, NSString *password, NSString *deviceName,
                                     NSString *(^askGuardCode)(int codeType),
                                     void (^waitingForMobileApproval)(void), NSString **error);

NSData *AoeSteamQRPNG(NSString *challengeURL, CGFloat pixels);
