#pragma once
#import <UIKit/UIKit.h>

// See TesterLink.m. Does nothing in builds that name no server.
void AoeTesterLinkStart(void);
void AoeTesterLinkStop(void);
BOOL AoeTesterLinkOpens(NSURL *url);
void AoeTesterLinkCheckLaunch(void);    // for a start with AOE2PAD_TESTERS=1 by developer tools, without a screen recording

// Plays fingers given as paths of [seconds, x, y] in points, then calls `done` on the main thread:
// { "fingers": [{ "pencil": false, "path": [[0, 100, 200], [0.06, 100, 200]] }], "shots": [0.5] }
void AoeTesterPlay(NSDictionary *command, void (^shot)(NSUInteger number, NSTimeInterval at), void (^done)(void));
NSData *AoeTesterPicture(void);         // what the app shows now, as a JPEG
