#pragma once
// Lets touch talk to the game itself instead of imitating a mouse: the camera follows the
// fingers exactly, and the game decides what a tap means. Works on one build of the executable;
// on any other it stays off and InputGestures.m falls back to mouse events.
#import <Foundation/Foundation.h>
#include "GameBridgeCore.h"

// Posted on the main thread when something the touch controls show has changed.
extern NSString *const AoeGameStateDidChange;
// Posted on the main thread when a text field of the game gets (object @YES) or loses the focus.
extern NSString *const AoeTextFocusDidChange;

void AoeInstallGameBridge(void);            // once, before the game starts
BOOL AoeBridgeActive(void);
void AoeBridgeSetEnabled(BOOL enabled);     // user option, takes effect at the next start
BOOL AoeBridgeEnabled(void);
AoeGameState AoeBridgeState(void);
void AoeBridgeSetTouch(BOOL touch);
void AoeBridgeCamera(AoeCamInput input);
void AoeBridgeTap(AoeVec at);
void AoeBridgeCancel(void);

// For the simulator test, which brings its own game.
void AoeBridgeAttach(const AoeGame *game);
uint64_t AoeBridgeFrame(void *view);
int AoeBridgeLeftUp(void *view, void *event);
