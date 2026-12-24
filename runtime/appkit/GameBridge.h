#pragma once
// Wires touch into the game itself: taps, boxes, orders, commands, the camera, the panels and the
// menus reach the game's own functions on the game's own thread, without a mouse event or a
// pointer in between. Works on one build of the executable; on any other it stays off and
// TouchFallback.m imitates a mouse.
#import <Foundation/Foundation.h>
#include "GameBridgeMenus.h"

// Posted on the main thread when something the touch controls show has changed.
extern NSString *const AoeGameStateDidChange;
// Posted on the main thread when a text field of the game gets or loses the focus. The object is nil when
// none has it, otherwise a CGRect (0..1 of the screen) where the field is known, @YES where not. With
// AoeTextFocusWaits the keyboard comes when the field is tapped, without it at once.
extern NSString *const AoeTextFocusDidChange, *const AoeTextFocusWaits;

void AoeInstallGameBridge(void);            // once, before the game starts
BOOL AoeBridgeActive(void);
BOOL AoeBridgeDirect(void);                 // active, and not in the scenario editor
void AoeBridgeSetEnabled(BOOL enabled);     // user option, takes effect at the next start
BOOL AoeBridgeEnabled(void);
AoeGameState AoeBridgeState(void);
BOOL AoeBridgeGroupRow(void);               // the game shows the groups of units in a row for fingers
void AoeBridgeSetTouch(BOOL touch);
void AoeBridgeKeyUsed(void);                // a key of a real keyboard went down
void AoeBridgeCamera(AoeCamInput input);
void AoeBridgeAct(AoeActKind kind, AoeVec at, int count, int modifiers);

// For the simulator test, which brings its own game.
void AoeBridgeAttach(const AoeGame *game);
uint64_t AoeBridgeFrame(void *view);        // the game draws a frame of a match
void AoeBridgeMenuFrame(void *interface, float seconds);    // the game updates its interface
