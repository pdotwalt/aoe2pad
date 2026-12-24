// Drives the real touch code in an iPad simulator against the stand-in game (StandInGame.h), which
// notes what its functions are told. Mouse events are noted as "mouse ...": touch may not cause any
// once the bridge is on. Scripted fingers, Pencil and mouse go in; the script checks what comes out.
// See run.sh.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <sys/mman.h>
#include "GameBridge.h"
#include "TesterLink.h"
#include "StandInGame.h"
#include "RenderScale.h"

@interface NSEvent : NSObject
@property(nonatomic) NSUInteger type, modifierFlags;
@property(nonatomic) CGPoint locationInWindow;
@property(nonatomic) NSInteger clickCount;
@property(nonatomic) CGFloat deltaY;
@property(nonatomic) unsigned short keyCode;
@end
@interface NSWindow : UIResponder
- (instancetype)initWithContentRect:(CGRect)rect styleMask:(NSUInteger)style backing:(NSUInteger)backing defer:(BOOL)defer;
- (void)setContentView:(id)view;
- (void)makeKeyAndOrderFront:(id)sender;
- (BOOL)makeFirstResponder:(id)view;
@end
@interface NSView : UIResponder
- (instancetype)initWithFrame:(CGRect)frame;
- (UIView *)deHost;
- (NSWindow *)window;
@end
@interface NSApplication : UIResponder
+ (instancetype)sharedApplication;
- (NSEvent *)nextEventMatchingMask:(NSUInteger)mask untilDate:(NSDate *)date inMode:(NSString *)mode dequeue:(BOOL)dequeue;
- (void)sendEvent:(NSEvent *)event;
@end
extern void AoeInstallTouchPointer(void);
void AoeBootLog(const char *fmt, ...) { (void)fmt; }
void AoeBeginCleanProcessExit(void) {}

extern CGPoint AoeUIKitPointerPosition(void);
@interface NSImage : NSObject
- (instancetype)initWithCGImage:(CGImageRef)image size:(CGSize)size;
@end
@interface NSCursor : NSObject
- (instancetype)initWithImage:(NSImage *)image hotSpot:(CGPoint)point;
- (void)set;
@end

static NSMutableArray<NSString *> *Log;
static UIWindow *Win;
static UIView *Host;
static void standInNote(const char *line) { [Log addObject:@(line)]; }

@interface StandInView : NSView
@end
@implementation StandInView
static int Downs, Ups;
static void mouse(NSString *name, NSEvent *e) {
    CGFloat h = Host.bounds.size.height;
    CGPoint p = CGPointMake(e.locationInWindow.x, h - e.locationInWindow.y);
    note("mouse %s %.0f,%.0f%s%s", name.UTF8String, p.x, p.y, e.clickCount > 1 ? " x2" : "", e.modifierFlags ? " shift" : "");
}
- (void)mouseDown:(NSEvent *)e { Downs++; mouse(@"down", e); }
- (void)mouseDragged:(NSEvent *)e { mouse(@"drag", e); }
- (void)mouseMoved:(NSEvent *)e { mouse(@"move", e); }
- (void)rightMouseDown:(NSEvent *)e { Downs++; mouse(@"rdown", e); }
- (void)rightMouseDragged:(NSEvent *)e { mouse(@"rdrag", e); }
- (void)rightMouseUp:(NSEvent *)e { Ups++; mouse(@"rup", e); }
- (void)scrollWheel:(NSEvent *)e { note("mouse wheel %+.0f", e.deltaY); }
- (void)keyDown:(NSEvent *)e { note("key %d", e.keyCode); }
- (void)keyUp:(NSEvent *)e { (void)e; }
- (void)insertText:(id)text replacementRange:(NSRange)range { (void)range; note("text %s", [text UTF8String]); }
- (void)mouseUp:(NSEvent *)e {
    Ups++;
    mouse(@"up", e);
    if (!Base) return;
    CGFloat h = self.deHost.bounds.size.height, y = (h - e.locationInWindow.y) * Scale;
    AoeEvent ev = { .type = AoeLeftButton, .kind = AoeKindUp, .x = (int16_t)(e.locationInWindow.x * Scale), .y = (int16_t)y };
    if (y >= PxH * 0.05 && y < PxH * 0.8 && !AOE_AT(uint8_t, Screen_, 0xcd4)) gLeftUp(View_, &ev);
}
@end

// --- Fake input ---

@interface FakeTouch : UITouch
@property(nonatomic) CGPoint at;
@property(nonatomic) UITouchType kind;
@property(nonatomic) NSUInteger taps;
@end
@implementation FakeTouch
- (CGPoint)locationInView:(UIView *)v { return v && ![v isKindOfClass:UIWindow.class] ? [v convertPoint:self.at fromView:v.window] : self.at; }
- (UITouchType)type { return self.kind; }
- (NSUInteger)tapCount { return self.taps; }
- (NSTimeInterval)timestamp { return CACurrentMediaTime(); }
@end
@interface FakeEvent : UIEvent
@property(nonatomic) UIEventButtonMask mask;
@end
@implementation FakeEvent
- (UIEventButtonMask)buttonMask { return self.mask; }
@end

@interface FakeHover : UIHoverGestureRecognizer
@property(nonatomic) CGPoint at;
@property(nonatomic) UIGestureRecognizerState phase;
@end
@implementation FakeHover
- (CGPoint)locationInView:(UIView *)v { return v && ![v isKindOfClass:UIWindow.class] ? [v convertPoint:self.at fromView:v.window] : self.at; }
- (UIGestureRecognizerState)state { return self.phase; }
- (CGFloat)zOffset { return self.phase == UIGestureRecognizerStateEnded ? 0 : 0.5; }
@end

static FakeEvent *Ev;

static void onMain(dispatch_block_t b) { if (NSThread.isMainThread) b(); else dispatch_sync(dispatch_get_main_queue(), b); }
// Waits, and on a slow machine until the game has drawn about as many frames as a fast one would.
static int Frames, InputFrame;
static BOOL MapCovered;         // the game shows another screen in front of the match
static void rest(double s) {
    int until = Frames + (int)(s * 50);
    usleep((useconds_t)(s * 1e6));
    for (int i = 0; i < 400 && *(volatile int *)&Frames < until; i++) usleep(5000);
}

static FakeTouch *press(double x, double y, UITouchType kind) {
    FakeTouch *t = [FakeTouch new];
    t.at = CGPointMake(x, y);
    t.kind = kind;
    t.taps = 1;
    onMain(^{ [Host touchesBegan:[NSSet setWithObject:t] withEvent:Ev]; InputFrame = Frames; });
    return t;
}
static FakeTouch *finger(double x, double y) { return press(x, y, UITouchTypeDirect); }
static void to(FakeTouch *t, double x, double y) {
    onMain(^{ t.at = CGPointMake(x, y); [Host touchesMoved:[NSSet setWithObject:t] withEvent:Ev]; InputFrame = Frames; });
}
static void slide(FakeTouch *t, double x, double y, int steps) {
    CGPoint a = t.at;
    for (int i = 1; i <= steps; i++) { to(t, a.x + (x - a.x) * i / steps, a.y + (y - a.y) * i / steps); rest(0.008); }
}
static void lift(FakeTouch *t) { onMain(^{ [Host touchesEnded:[NSSet setWithObject:t] withEvent:Ev]; InputFrame = Frames; }); }
static void hover(double x, double y, UIGestureRecognizerState phase) {
    static FakeHover *g;
    onMain(^{
        if (!g) g = [FakeHover new];
        g.at = CGPointMake(x, y);
        g.phase = phase;
        [Host performSelector:@selector(handlePencilHover:) withObject:g];
        InputFrame = Frames;
    });
}
static void tap(double x, double y) { FakeTouch *t = finger(x, y); rest(0.05); lift(t); rest(0.12); }

// --- Checking ---

static int Failed, Passed;
static double Began;
static NSMutableString *Report;

static NSString *seen(void) {
    // The game reads its events once per frame: let it get to the last one.
    for (int i = 0; i < 400 && *(volatile int *)&Frames < InputFrame + 5; i++) usleep(5000);
    __block NSString *s;
    onMain(^{ s = [Log componentsJoinedByString:@" | "]; });
    return s;
}
static BOOL has(NSString *s) { return [seen() containsString:s]; }
static void check(BOOL ok, NSString *what);
static void clear(void) { onMain(^{ [Log removeAllObjects]; Downs = Ups = 0; }); }
static BOOL MouseUsed;
static int Imitated;
static void dialog(BOOL open) {
    onMain(^{ AOE_AT(uint8_t, Screen_, 0xcd4) = open; Ui_.menuTakes = open; Ui_.panelTakes = !open; });
}
static void fresh(uint8_t *unit, int mode) {
    if (!MouseUsed && (has(@"mouse") || has(@"key"))) { Imitated++; check(NO, @"touch caused a mouse or key event"); }
    MouseUsed = NO;
    rest(0.4);
    dialog(NO);
    onMain(^{
        choose(unit);
        AOE_AT(int32_t, Game_, 0xa88) = mode;
        AOE_AT(float, Player, 0x210) = AOE_AT(float, Player, 0x214) = 60;
        AOE_AT(float, Game_, 0xaa8) = 1;
    });
    rest(0.1);
    clear();
}
static void check(BOOL ok, NSString *what) {
    ok ? Passed++ : Failed++;
    NSString *line = [NSString stringWithFormat:@"%@ %@%@\n", ok ? @"ok  " : @"FAIL", what, ok ? @"" : [@"\n       got: " stringByAppendingString:seen()]];
    [Report appendString:line];
    printf("%5.1f %s", CACurrentMediaTime() - Began, line.UTF8String);
}
static void balanced(NSString *what) {
    __block BOOL ok;
    onMain(^{ ok = Downs == Ups; });
    if (!ok) check(NO, [what stringByAppendingString:@": a mouse button stayed down"]);
}
static AoeCamView camera(void) {
    AoeCamView v = { AOE_AT(float, Player, 0x210), AOE_AT(float, Player, 0x214), AOE_AT(float, Game_, 0xaa8) * 192, 0, 0, PxW, PxH };
    return v;
}
static CGPoint onScreen(AoeVec tile) {
    AoeCamView v = camera();
    AoeVec p = AoePixelsFor((AoeVec){ tile.x - v.x, tile.y - v.y }, v.tw);
    return CGPointMake((p.x + PxW / 2) / Scale, (p.y + PxH / 2) / Scale);
}
static AoeVec tileAt(double x, double y) {
    AoeCamView v = camera();
    AoeVec t = AoeTilesFor((AoeVec){ x * Scale - PxW / 2, y * Scale - PxH / 2 }, v.tw);
    return (AoeVec){ v.x + t.x, v.y + t.y };
}
static double off(AoeVec tile, double x, double y) { CGPoint p = onScreen(tile); return hypot(p.x - x, p.y - y); }

static CGPoint pointer(void) { __block CGPoint p; onMain(^{ p = AoeUIKitPointerPosition(); }); return p; }
static BOOL pointerAt(double x, double y) {
    __block CGPoint p;
    onMain(^{ p = [Win convertPoint:AoeUIKitPointerPosition() fromCoordinateSpace:Win.screen.coordinateSpace]; });
    return hypot(p.x - x, p.y - y) < 1.5;
}
static BOOL noPointer(void) { CGPoint p = pointer(); return p.x < -500 && p.y < -500; }
static BOOL cursorShown(void) {
    __block BOOL shown = NO;
    onMain(^{ for (UIView *v in Win.subviews) if ([v isKindOfClass:UIImageView.class] && !v.hidden) shown = YES; });
    return shown;
}

// The box over the game: the only shape on the window that is filled.
static BOOL boxShown(double x, double y, double w, double h) {
    __block BOOL is = NO;
    onMain(^{
        for (CALayer *l in Win.layer.sublayers) {
            if (![l isKindOfClass:CAShapeLayer.class] || !((CAShapeLayer *)l).fillColor) continue;
            CGRect r = CGPathGetBoundingBox(((CAShapeLayer *)l).path);
            is = fabs(r.origin.x - x) + fabs(r.origin.y - y) + fabs(r.size.width - w) + fabs(r.size.height - h) < 1;
        }
    });
    return is;
}

static void shot(NSString *name) {
    rest(0.35);
    onMain(^{
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:Win.bounds];
        NSData *png = [r PNGDataWithActions:^(UIGraphicsImageRendererContext *c) { (void)c; [Win drawViewHierarchyInRect:Win.bounds afterScreenUpdates:YES]; }];
        [png writeToFile:[NSString stringWithFormat:@"%s/%@.png", getenv("HARNESS_OUT") ?: "/tmp", name] atomically:YES];
    });
    rest(0.06);     // the picture holds everything up; go on once the game draws again
}
static UIView *keyNamed(NSString *name) {
    __block UIView *found;
    onMain(^{
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:Win];
        while (q.count) {
            UIView *v = q.lastObject;
            [q removeLastObject];
            if (v.hidden) continue;
            if ([v isKindOfClass:UIControl.class] && [v.accessibilityLabel isEqualToString:name]) found = v;
            [q addObjectsFromArray:v.subviews];
        }
    });
    return found;
}
static void pushKey(NSString *name, double held) {
    UIButton *b = (UIButton *)keyNamed(name);
    onMain(^{ [b sendActionsForControlEvents:UIControlEventTouchDown]; });
    rest(held);
    onMain(^{ [b sendActionsForControlEvents:UIControlEventTouchUpInside]; });
    rest(0.12);
}

// Through UIKit itself, as a finger on the glass: hit test, gestures, buttons.
static void tester(NSArray *fingers) {
    dispatch_semaphore_t over = dispatch_semaphore_create(0);
    onMain(^{ AoeTesterPlay(@{@"fingers": fingers}, nil, ^{ dispatch_semaphore_signal(over); }); InputFrame = Frames; });
    dispatch_semaphore_wait(over, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    rest(0.2);
}
static NSDictionary *fingerPath(NSArray *path) { return @{@"path": path}; }

static NSCursor *Cursor;
static NSUInteger count(NSString *prefix) {
    seen();
    __block NSUInteger n = 0;
    onMain(^{ for (NSString *s in Log) n += [s hasPrefix:prefix]; });
    return n;
}

static void script(void) {
    double W = Win.bounds.size.width, H = Win.bounds.size.height;

    // The game sets its cursor whatever is in use. Only a mouse may bring it on screen.
    onMain(^{
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(32, 32)];
        UIImage *i = [r imageWithActions:^(UIGraphicsImageRendererContext *c) { [UIColor.redColor setFill]; [c fillRect:CGRectMake(0, 0, 32, 32)]; }];
        Cursor = [[NSCursor alloc] initWithImage:[[NSImage alloc] initWithCGImage:i.CGImage size:CGSizeMake(32, 32)] hotSpot:CGPointZero];
        [Cursor set];
    });
    rest(0.1);
    check(!cursorShown() && noPointer(), @"at the start there is no cursor and no pointer");

    // Without the bridge: same gestures through mouse events.
    check(!AoeBridgeActive(), @"unknown executable: the bridge stays off");
    double t0 = CACurrentMediaTime();
    onMain(^{ [NSNotificationCenter.defaultCenter postNotificationName:@"AoeMatchActiveDidChange" object:nil]; });
    [Report appendFormat:@"first build of the rails: %.2f s\n", CACurrentMediaTime() - t0];
    rest(0.2);
    clear();
    tap(500, 400);
    check(has(@"mouse down 500,400") && has(@"mouse up 500,400") && !has(@"mouse rdown"), @"fallback: tap clicks");
    FakeTouch *f = finger(500, 400);
    slide(f, 700, 420, 30);
    rest(0.5);
    lift(f);
    rest(0.8);
    check(has(@"mouse rdown") && has(@"mouse rdrag") && has(@"mouse rup"), @"fallback: drag scrolls with the right button");
    balanced(@"fallback drag");
    clear();
    f = finger(500, 400);
    slide(f, 700, 400, 6);
    lift(f);
    tap(600, 300);
    rest(0.8);
    check(!has(@"mouse down 600,300"), @"fallback: a touch stops the gliding map and clicks nothing");
    clear();
    f = finger(500, 400);
    slide(f, 560, 400, 6);
    rest(0.12);
    lift(f);
    tap(600, 300);
    rest(0.8);
    NSString *all = seen();
    check([all rangeOfString:@"mouse down 600,300"].location > [all rangeOfString:@"mouse rup"].location && has(@"mouse down 600,300"),
          @"fallback: a tap right after a drag waits for the right button");
    balanced(@"fallback drag + tap");

    check(!cursorShown(), @"fallback: no cursor either");
    clear();

    onMain(^{
        buildGame(mmap(NULL, 0x5b00000, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0));
        AoeGame g = standInGame();
        AoeBridgeAttach(&g);
        Ui_.menuTakes = 0;
    });
    rest(0.3);
    shot(@"1-first-match-guide");
    onMain(^{
        for (UIView *v in Win.subviews) if ([NSStringFromClass(v.class) isEqualToString:@"AoeGuideView"]) [v touchesEnded:[NSSet set] withEvent:nil];
    });

    fresh(NULL, 0);
    tap(UnitX, UnitY);
    check([seen() isEqualToString:@"select"], @"tap on a unit selects it");
    fresh(Knight, 0);
    tap(500, 300);
    check([seen() isEqualToString:@"move to 500,300"], @"units selected: tap on the ground orders");
    check(noPointer() && !cursorShown(), @"no pointer and no cursor afterwards");
    check(AOE_AT(int32_t, SettingNode, 0x14) == 1, @"the player's mouse setting is untouched afterwards");
    fresh(Villager, 0);
    tap(HouseX, HouseY);
    check([seen() isEqualToString:@"select"], @"villagers selected: tap on your own house opens it");
    fresh(House, 0);
    tap(500, 300);
    check([seen() isEqualToString:@"deselect"], @"building selected: tap on the ground closes it");
    fresh(Knight, 0);
    for (int i = 0; i < 5; i++) { FakeTouch *t = finger(400 + 60 * i, 300 + 20 * i); rest(0.02); lift(t); rest(0.02); }
    check(count(@"move to") == 5, @"five very quick taps are five orders");
    fresh(NULL, 0);
    tap(UnitX, UnitY);
    tap(UnitX + 6, UnitY + 4);
    check(has(@"select | select all of that kind"), @"double tap selects all of that kind");

    // Map
    fresh(Knight, 0);
    AoeVec tile = tileAt(620, 400);
    f = finger(600, 400);
    slide(f, 620, 400, 3);
    rest(0.05);
    tile = tileAt(620, 400);
    double worst = 0;
    for (int i = 1; i <= 40; i++) { to(f, 620 + i * 6, 400 - i * 3); rest(0.02); worst = MAX(worst, off(tile, 620 + i * 6, 400 - i * 3)); }
    check(worst < 1.5, [NSString stringWithFormat:@"one finger drags the map, always under the finger (off by at most %.2f pt)", worst]);
    rest(0.12);
    lift(f);
    rest(0.1);
    AoeCamView a = camera();
    rest(0.3);
    check(off(tileAt(500, 400), 500, 400) < 0.1 && fabs(camera().x - a.x) < 1e-3, @"resting before the lift: the map stays");
    check(!seen().length, @"dragging the map does nothing else");

    fresh(Knight, 0);
    f = finger(500, 400);
    slide(f, 800, 400, 12);
    lift(f);
    rest(0.05);
    a = camera();
    rest(0.15);
    AoeCamView b = camera();
    check(hypot(a.x - b.x, a.y - b.y) > 0.3, @"a flick lets the map glide on");
    f = finger(500, 300);
    rest(0.05);
    lift(f);
    rest(0.05);
    a = camera();
    rest(0.2);
    b = camera();
    check(hypot(a.x - b.x, a.y - b.y) < 1e-3 && !seen().length, @"a touch stops the gliding map and orders nothing");

    fresh(Knight, 0);
    f = finger(500, 400);
    FakeTouch *g = finger(700, 400);
    rest(0.03);
    for (int i = 1; i <= 30; i++) { to(f, 500 - i * 2, 400 + i); to(g, 700 + i * 4, 400 + i); rest(0.012); }
    rest(0.05);
    double z = camera().tw / 192;
    AoeVec mid = tileAt((f.at.x + g.at.x) / 2, 430);
    check(z > 1.2 && z <= 1.2501, [NSString stringWithFormat:@"pinching out zooms in up to the game's limit (%.3f)", z]);
    for (int i = 1; i <= 30; i++) { to(f, 440 + i * 2, 430); to(g, 820 - i * 4, 430); rest(0.012); }
    rest(0.05);
    check(camera().tw / 192 < z - 0.1 && off(mid, (f.at.x + g.at.x) / 2, 430) < 40, @"pinching back starts at once, around the fingers");
    lift(f);
    a = camera();
    rest(0.05);
    b = camera();
    check(hypot(a.x - b.x, a.y - b.y) < 0.05, @"lifting one of two fingers does not make the map jump");
    lift(g);
    rest(0.2);
    check(!seen().length && AOE_AT(int32_t, Player, 0x474) == 1, @"two fingers on the map do nothing else");

    fresh(Knight, 0);
    f = finger(500, 400);
    rest(0.03);
    g = finger(640, 420);
    rest(0.06);
    lift(f);
    rest(0.02);
    lift(g);
    rest(0.15);
    check(AOE_AT(int32_t, Player, 0x474) == 0 && !seen().length, @"two-finger tap deselects");

    // Hold
    fresh(Knight, 0);
    f = finger(500, 300);
    rest(0.36);
    lift(f);
    check([seen() isEqualToString:@"order to 500,300"], @"hold and lift is always an order");
    fresh(NULL, 0);
    f = finger(500, 300);
    rest(0.36);
    slide(f, 760, 460, 12);
    check(boxShown(500, 300, 260, 160), @"the box is drawn over the game up to the finger");
    shot(@"5-box");
    slide(f, 400, 200, 4);
    check(boxShown(400, 200, 100, 100), @"the box turns over with the finger");
    slide(f, 760, 460, 8);
    lift(f);
    rest(0.25);
    check(!boxShown(500, 300, 260, 160), @"lifted, the box over the game is gone");
    check([seen() isEqualToString:@"box from 500,300 | box 500,300 to 760,460"], @"hold and drag draws the box from the first point");

    // Placing
    fresh(NULL, 0);
    check(noPointer(), @"no pointer before a building is placed");
    fresh(Villager, 7);
    check(pointerAt(W / 2, H * 0.43), @"placing: the building waits in the middle of the map");
    f = finger(500, 300);
    rest(0.4);
    slide(f, 620, 380, 10);
    check(!seen().length && pointerAt(620, 380) && !cursorShown(), @"placing: the building follows the finger");
    check(pointed(), @"placing: the game takes the finger for a pointer inside its window");
    shot(@"5-placing");
    lift(f);
    check([seen() isEqualToString:@"set down 620,380 | built 620,380"], @"placing: lift sets it down");
    onMain(^{ AOE_AT(int32_t, Game_, 0xa88) = 0; });
    rest(0.15);
    check(noPointer() && !pointed(), @"placing: afterwards the pointer is gone again");
    fresh(Villager, 7);
    f = finger(500, 400);
    g = finger(640, 420);
    slide(f, 560, 440, 8);
    slide(g, 700, 460, 8);
    lift(f);
    lift(g);
    check(!seen().length && AOE_AT(int32_t, Game_, 0xa88) == 7, @"placing: two fingers move the map, nothing is placed");
    fresh(Villager, 7);
    pushKey(@"Cancel", 0.05);
    check(has(@"mode 0") && AOE_AT(int32_t, Player, 0x474) == 1, @"placing: Cancel leaves it and keeps the selection");
    fresh(Villager, 0x15);
    f = finger(500, 300);
    slide(f, 700, 340, 10);
    check(has(@"set down 500,300"), @"walls: the line starts where the finger landed");
    lift(f);
    check(has(@"built 700,340"), @"walls: and ends where it lifts");
    fresh(Knight, 137);
    f = finger(500, 300);
    slide(f, 600, 300, 8);
    lift(f);
    check(!seen().length, @"choosing a target: dragging still moves the map");
    rest(1.8);
    tap(520, 320);
    check([seen() isEqualToString:@"set down 520,320 | target 520,320"], @"choosing a target: tap confirms");

    // Panels
    double py = H * 0.9;
    int row = (int)lrint(py);
    fresh(Knight, 0);
    f = finger(200, py);
    rest(0.05);
    check([seen() isEqualToString:[NSString stringWithFormat:@"panel at 200,%d | panel down 200,%d", row, row]], @"panel: a button goes down with the finger");
    lift(f);
    check(count(@"panel down 200") == 1 && count(@"panel up 200") == 1 && [seen() hasSuffix:@"panel left alone"], @"panel: it counts when the finger lifts, and nothing stays lit");
    fresh(Knight, 0);
    f = finger(200, py);
    rest(0.6);
    lift(f);
    check(has(@"panel dropped") && !has(@"panel up"), @"panel: resting on a button only shows its tooltip");
    fresh(Knight, 0);
    f = finger(200, py);
    slide(f, 200, H * 0.5, 10);
    lift(f);
    check(has(@"panel dropped") && !has(@"panel up") && !has(@"move to"), @"panel: sliding off a button cancels");
    fresh(Knight, 0);
    f = finger(W * 0.9, py);
    rest(0.1);
    check(has(@"panel down") && !has(@"panel up"), @"minimap: jumps on touch");
    slide(f, W * 0.93, py + 10, 5);
    rest(0.05);
    check(has(@"panel at") && !has(@"panel up"), @"minimap: follows the finger");
    lift(f);
    check(has(@"panel up"), @"minimap: and lets go");

    // Menus
    fresh(Knight, 0);
    dialog(YES);
    rest(0.1);
    shot(@"6-menu-no-rails");
    tap(900, 700);
    check([seen() isEqualToString:@"menu down 900,700 | menu up 900,700 | menu left alone"], @"menu: tap presses, and nothing stays lit");
    clear();
    f = finger(200, 560);
    slide(f, 200, 300, 26);
    rest(0.15);
    double shift = AOE_AT(float, List_, 0x1e0);
    check(fabs(shift - 250) < 12, [NSString stringWithFormat:@"menu: the list moves with the finger (finger 260 pt, list %.0f)", shift]);
    lift(f);
    rest(0.2);
    check(fabs(AOE_AT(float, List_, 0x1e0) - shift) < 1 && !has(@"menu down"), @"menu: it stays where the finger left it, nothing is pressed");
    f = finger(200, 560);
    slide(f, 200, 300, 10);
    lift(f);
    rest(0.06);
    shift = AOE_AT(float, List_, 0x1e0);
    rest(0.2);
    double glided = AOE_AT(float, List_, 0x1e0) - shift;
    check(glided > 20, [NSString stringWithFormat:@"menu: a flick lets the list glide on (%.0f pt)", glided]);
    f = finger(200, 400);
    rest(0.1);
    shift = AOE_AT(float, List_, 0x1e0);
    rest(0.1);
    lift(f);
    rest(0.2);
    check(AOE_AT(float, List_, 0x1e0) == shift && !has(@"menu down"), @"menu: a touch stops the list and presses nothing");
    clear();
    f = finger(750, 320);
    slide(f, 900, 322, 12);
    lift(f);
    check(has(@"menu down 750,320") && has(@"menu up 900,322"), @"menu: a slider follows the finger from where it landed");
    fresh(Knight, 0);
    f = finger(500, 300);
    slide(f, 560, 300, 6);
    dialog(YES);
    rest(0.1);
    slide(f, 700, 300, 6);
    lift(f);
    check(!seen().length, @"a dialog opening under the finger ends the gesture");
    fresh(NULL, 0);
    f = finger(500, 300);
    rest(0.36);
    slide(f, 600, 400, 6);
    dialog(YES);
    rest(0.1);
    lift(f);
    check(has(@"box dropped") && !has(@"menu"), @"a dialog opening during a box drops the box");

    // The game stands still for a moment, as it does when it saves; the finger lands before the next frame.
    fresh(Knight, 0);
    __block FakeTouch *late;
    onMain(^{ usleep(4000000); late = finger(500, 300); });
    rest(0.05);
    lift(late);
    check([seen() isEqualToString:@"move to 500,300"], @"after a hitch of the game, a tap still goes to the map");
    fresh(Knight, 0);
    onMain(^{ MapCovered = YES; Ui_.menuTakes = 1; Ui_.panelTakes = 0; });
    rest(0.9);
    tap(900, 700);
    check(has(@"menu down 900,700") && !has(@"move to"), @"another screen in front of the match gets the taps");
    onMain(^{ MapCovered = NO; });

    // Pencil
    fresh(NULL, 0);
    f = press(500, 300, UITouchTypePencil);
    slide(f, 640, 420, 10);
    g = finger(900, 500);
    slide(f, 720, 460, 5);
    lift(g);
    lift(f);
    check([seen() isEqualToString:@"box from 500,300 | box 500,300 to 720,460"], @"Pencil drag draws a box at once, the resting hand is ignored");
    fresh(Knight, 0);
    f = finger(900, 500);
    rest(0.02);
    g = press(500, 300, UITouchTypePencil);
    rest(0.04);
    lift(g);
    lift(f);
    check([seen() isEqualToString:@"move to 500,300"], @"Pencil tap orders, also with the hand already down");
    fresh(Knight, 0);
    hover(500, 300, UIGestureRecognizerStateBegan);
    hover(520, 310, UIGestureRecognizerStateChanged);
    check(pointerAt(520, 310) && !cursorShown() && keyNamed(@"Idle"), @"Pencil above the map: the game sees where, no cursor, the rails stay");
    hover(200, py, UIGestureRecognizerStateChanged);
    check(has(@"panel at 200") && noPointer(), @"Pencil above a panel lights up what is there");
    hover(0, 0, UIGestureRecognizerStateEnded);
    check([seen() hasSuffix:@"panel left alone"] && noPointer(), @"Pencil away: nothing stays lit");

    // Mouse
    fresh(Knight, 0);
    MouseUsed = YES;
    onMain(^{ Ev.mask = UIEventButtonMaskPrimary; });
    f = press(500, 300, UITouchTypeIndirectPointer);
    rest(0.02);
    check(has(@"mouse move 500,300 | mouse down 500,300"), @"mouse: the button goes down at once");
    check(cursorShown(), @"mouse: the game's cursor is there");
    slide(f, 520, 310, 4);
    onMain(^{ Ev.mask = 0; });
    lift(f);
    rest(0.05);
    check(count(@"mouse drag") == 4, @"mouse: every movement arrives");
    check(has(@"mouse up 520,310") && has(@"deselect") && !has(@"move to"), @"mouse: a click keeps the mouse rules of the game");
    clear();
    onMain(^{ Ev.mask = UIEventButtonMaskSecondary; });
    f = press(500, 300, UITouchTypeIndirectPointer);
    onMain(^{ Ev.mask = 0; });
    lift(f);
    rest(0.05);
    check(has(@"mouse rdown 500,300") && has(@"mouse rup 500,300"), @"mouse: right click stays a right click");
    check(keyNamed(@"Idle") == nil, @"mouse: the thumb rails are gone");
    fresh(NULL, 0);
    tap(UnitX, UnitY);
    check(has(@"select") && !cursorShown() && noPointer() && keyNamed(@"Idle"), @"the next touch takes the cursor away and brings the rails back");

    // The iPad keyboard: text is text, only Return and Delete are keys.
    clear();
    onMain(^{
        id<UIKeyInput> keyboard = [NSClassFromString(@"AoeSoftKeyboard") new];
        [keyboard insertText:@"Stö 1"];
        [keyboard deleteBackward];
        [keyboard insertText:@"\n"];
    });
    rest(0.2);
    check([seen() isEqualToString:@"text S | text t | text ö | text   | text 1 | key 51 | key 36"], @"typing reaches the game as text, in order");
    clear();

    // Interruption
    fresh(NULL, 0);
    f = finger(500, 300);
    rest(0.36);
    slide(f, 600, 400, 6);
    onMain(^{ [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication]; });
    check(has(@"box dropped"), @"leaving the app during a box drops it");
    lift(f);
    tap(UnitX, UnitY);
    check([seen() hasSuffix:@"select"], @"after leaving the app in the middle of a box, touch works on");

    // Rails
    fresh(NULL, 0);
    check(!keyNamed(@"Deselect") && !keyNamed(@"Queue") && keyNamed(@"Idle"), @"nothing selected: no command keys");
    shot(@"2-nothing-selected");
    fresh(Knight, 0);
    check(keyNamed(@"Attack") && keyNamed(@"Patrol") && keyNamed(@"Deselect") && !keyNamed(@"Garrison"), @"army: attack, patrol, stop, queue, deselect");
    shot(@"3-army");
    pushKey(@"Queue", 0.05);
    tap(500, 300);
    check([seen() isEqualToString:@"move to 500,300 shift"], @"Queue stays on for the next taps");
    pushKey(@"Queue", 0.05);
    clear();
    pushKey(@"Attack", 0.05);
    check([seen() isEqualToString:@"attack move"], @"Attack runs the game's own command");
    shot(@"8-tap-the-target");
    tap(500, 300);
    check(has(@"target 500,300"), @"and the next tap is its target");
    fresh(Knight, 0);
    pushKey(@"Patrol", 0.05);
    pushKey(@"Stop", 0.05);
    pushKey(@"Idle", 0.05);
    pushKey(@"Idle", 0.6);
    pushKey(@"Town", 0.05);
    pushKey(@"Army", 0.05);
    check([seen() isEqualToString:@"patrol | stop | idle 1 | all idle | go to 71 -1 | visible army"], @"every key runs its command once, held keys their second one");
    clear();
    pushKey(@"Group", 0.6);
    pushKey(@"Group", 0.05);
    check(count(@"make group") == 1 && count(@"group") == 1, @"hold a group key to assign, tap it to select");
    setenv("AOE2PAD_PAGE_HEIGHT", "2880", 1);
    fresh(NULL, 0);
    fresh(Knight, 0);       // the rails follow the selection
    check(!keyNamed(@"Group") && keyNamed(@"Army") && keyNamed(@"More"), @"no group keys where the game has its row of groups");
    shot(@"3b-army-group-row");
    unsetenv("AOE2PAD_PAGE_HEIGHT");
    fresh(NULL, 0);
    fresh(Knight, 0);
    pushKey(@"Deselect", 0.05);
    check(AOE_AT(int32_t, Player, 0x474) == 0, @"Deselect deselects");
    fresh(Villager, 0);
    check(keyNamed(@"Garrison") && !keyNamed(@"Attack"), @"villagers: garrison, stop, queue, deselect");
    shot(@"4-villagers");
    onMain(^{
        Class hud = NSClassFromString(@"AoeTouchHUD");
        id shared = [hud performSelector:@selector(shared)];
        NSMethodSignature *sig = [shared methodSignatureForSelector:@selector(togglePaletteAt:inWindow:)];
        NSInvocation *call = [NSInvocation invocationWithMethodSignature:sig];
        CGPoint p = CGPointMake(620, 420);
        UIWindow *w = Win;
        call.selector = @selector(togglePaletteAt:inWindow:);
        [call setArgument:&p atIndex:2];
        [call setArgument:&w atIndex:3];
        [call invokeWithTarget:shared];
    });
    shot(@"7-pencil-palette");
    tap(500, 300);
    __block BOOL gone;
    onMain(^{ gone = [[NSClassFromString(@"AoeTouchHUD") performSelector:@selector(shared)] valueForKeyPath:@"palette.hidden"] != nil &&
                     [[[NSClassFromString(@"AoeTouchHUD") performSelector:@selector(shared)] valueForKeyPath:@"palette.hidden"] boolValue]; });
    check(gone, @"the Pencil palette closes with the next touch");

    // More: opens beside its key, a choice stays open, a tap beside it only closes it.
    __block CGPoint at;
    BOOL (^touchKey)(NSString *) = ^BOOL(NSString *name) {
        UIView *v = keyNamed(name);
        if (!v) return NO;
        onMain(^{ at = [v convertPoint:CGPointMake(CGRectGetMidX(v.bounds), CGRectGetMidY(v.bounds)) toView:nil]; });
        tester(@[fingerPath(@[@[@0, @(at.x), @(at.y)], @[@0.08, @(at.x), @(at.y)]])]);
        rest(0.3);
        return YES;
    };
    BOOL (^drawsBox)(void) = ^BOOL { return [NSUserDefaults.standardUserDefaults boolForKey:@"Aoe2PadDragSelects"]; };
    fresh(Knight, 0);
    check(touchKey(@"More") && keyNamed(@"Game menu") && keyNamed(@"Gestures"), @"More opens");
    shot(@"10-more");
    __block BOOL inside = YES;
    for (NSString *n in @[@"Game menu", @"Gestures", @"Moves the map", @"Draws a selection box", @"Swap left and right"]) {
        UIView *v = keyNamed(n);
        onMain(^{ inside = inside && v && v.bounds.size.height >= 44 && CGRectContainsRect(Win.bounds, [v convertRect:v.bounds toView:nil]); });
    }
    check(inside, @"all of it is on the screen, in rows a finger can hit");
    check(touchKey(@"Draws a selection box") && drawsBox() && keyNamed(@"Game menu"), @"a choice takes effect and stays open");
    check(touchKey(@"Moves the map") && !drawsBox(), @"and can be taken back");
    clear();
    tester(@[fingerPath(@[@[@0, @200, @300], @[@0.08, @200, @300]])]);
    rest(0.3);
    check(!keyNamed(@"Game menu") && !seen().length && keyNamed(@"Attack"), @"a tap beside it closes it and does nothing else");
    touchKey(@"More");
    check(touchKey(@"Game menu") && [seen() isEqualToString:@"game menu"] && !keyNamed(@"Gestures"), @"Game menu opens the game's menu");
    touchKey(@"More");
    touchKey(@"Gestures");
    __block UIView *guide;
    onMain(^{ for (UIView *v in Win.subviews) if ([NSStringFromClass(v.class) isEqualToString:@"AoeGuideView"]) guide = v; });
    check(guide != nil && !keyNamed(@"Game menu"), @"Gestures shows the card again");
    onMain(^{ [guide touchesEnded:[NSSet set] withEvent:nil]; });
    rest(0.3);

    // Eight players: the list of scores reaches up from the minimap.
    __block CGRect more, idle, deselect;
    void (^where)(void) = ^{
        UIView *a = keyNamed(@"More"), *b = keyNamed(@"Idle"), *c = keyNamed(@"Deselect");
        onMain(^{ more = [a convertRect:a.bounds toView:nil]; idle = [b convertRect:b.bounds toView:nil]; deselect = [c convertRect:c.bounds toView:nil]; });
    };
    fresh(Knight, 0);
    where();
    check(fabs(CGRectGetMaxY(more) - CGRectGetMaxY(deselect)) < 1, @"no list of scores: both rails end at the same height");
    onMain(^{ Players = 8; });
    rest(0.6);
    where();
    double list = H - 794 * fmin(W / 3840, H / 2160) * AOE_AT(float, Base, AoeAtPanelScale);
    check(CGRectGetMaxY(more) <= list && CGRectGetMinY(idle) > H * 0.1 && CGRectGetMaxY(deselect) > list,
          [NSString stringWithFormat:@"eight players: the right rail ends above the scores (%.0f, scores from %.0f)", CGRectGetMaxY(more), list]);
    onMain(^{ Players = 0; });
    rest(0.6);

    // Someone at another computer
    fresh(NULL, 0);
    tester(@[fingerPath(@[@[@0, @(UnitX), @(UnitY)], @[@0.06, @(UnitX), @(UnitY)]])]);
    check([seen() isEqualToString:@"select"], @"a tester's tap selects");
    fresh(NULL, 0);
    AoeVec grabbed = tileAt(512, 402);      // the map is held once the finger is clearly sliding
    tester(@[fingerPath(@[@[@0, @500, @400], @[@0.1, @512, @402], @[@0.2, @512, @402], @[@0.6, @700, @440], @[@0.8, @700, @440]])]);
    NSString *drag = [NSString stringWithFormat:@"a tester's drag moves the map with the finger (off by %.1f pt)", off(grabbed, 700, 440)];
    check(off(grabbed, 700, 440) < 6, drag);
    fresh(NULL, 0);
    double was = AOE_AT(float, Game_, 0xaa8);
    tester(@[fingerPath(@[@[@0, @600, @400], @[@0.5, @500, @400], @[@0.6, @500, @400]]), fingerPath(@[@[@0, @760, @400], @[@0.5, @860, @400], @[@0.6, @860, @400]])]);
    check(AOE_AT(float, Game_, 0xaa8) > was + 0.05, @"a tester's two fingers zoom");
    fresh(Knight, 0);
    UIView *key = keyNamed(@"Patrol");
    __block CGPoint k;
    onMain(^{ k = [key convertPoint:CGPointMake(27, 27) toView:nil]; });
    tester(@[fingerPath(@[@[@0, @(k.x), @(k.y)], @[@0.08, @(k.x), @(k.y)]])]);
    check([seen() isEqualToString:@"patrol"], @"a tester's tap presses a key of the rail");
    __block NSData *picture;
    onMain(^{ picture = AoeTesterPicture(); });
    [picture writeToFile:[NSString stringWithFormat:@"%s/9-what-testers-see.png", getenv("HARNESS_OUT") ?: "/tmp"] atomically:YES];
    check(picture.length > 20000, @"a tester gets a picture");
    fresh(NULL, 0);
    check(!Imitated, @"in all of this, touch never caused a mouse or key event");
}

// --- App ---

@interface GridView : UIView     // something map-like behind the rails
@end
@implementation GridView
- (void)drawRect:(CGRect)r {
    [[UIColor colorWithRed:0.33 green:0.42 blue:0.20 alpha:1] setFill];
    UIRectFill(r);
    [[UIColor colorWithWhite:0 alpha:0.12] setStroke];
    UIBezierPath *p = [UIBezierPath bezierPath];
    for (int i = -40; i < 80; i++) {
        [p moveToPoint:CGPointMake(i * 64, 0)]; [p addLineToPoint:CGPointMake(i * 64 + 2 * r.size.height, r.size.height)];
        [p moveToPoint:CGPointMake(i * 64, 0)]; [p addLineToPoint:CGPointMake(i * 64 - 2 * r.size.height, r.size.height)];
    }
    [p stroke];
    [[UIColor colorWithRed:0.24 green:0.17 blue:0.10 alpha:1] setFill];
    UIRectFill(CGRectMake(0, r.size.height * 0.8, r.size.width, r.size.height * 0.2));
    UIRectFill(CGRectMake(0, 0, r.size.width, r.size.height * 0.05));
}
@end

@interface HarnessDelegate : UIResponder <UIApplicationDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
static NSWindow *Mac;
@implementation HarnessDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    (void)app; (void)options;
    self.window = Win = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    Win.rootViewController = [UIViewController new];
    [Win makeKeyAndVisible];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self turnThenStart:10]; });
    return YES;
}
- (void)turnThenStart:(int)tries {
    if (Win.bounds.size.width > Win.bounds.size.height || !tries) { [self start]; return; }
    UIWindowSceneGeometryPreferencesIOS *g = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscapeRight];
    [Win.windowScene requestGeometryUpdateWithPreferences:g errorHandler:^(NSError *e) { printf("rotation: %s\n", e.localizedDescription.UTF8String); }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self turnThenStart:tries - 1]; });
}
- (void)start {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"Aoe2PadGestureGuideSeen"];
    Log = [NSMutableArray array];
    Report = [NSMutableString string];
    Ev = [FakeEvent new];
    [NSApplication sharedApplication];
    AoeInstallTouchPointer();
    AoeInstallGameBridge();
    CGRect b = Win.rootViewController.view.bounds;
    Mac = [[NSWindow alloc] initWithContentRect:b styleMask:1UL << 14 backing:2 defer:NO];
    StandInView *v = [[StandInView alloc] initWithFrame:b];
    [Mac setContentView:v];
    [Mac makeKeyAndOrderFront:nil];
    [Mac makeFirstResponder:v];
    Host = v.deHost;
    GridView *grid = [[GridView alloc] initWithFrame:b];
    grid.userInteractionEnabled = NO;
    [Host insertSubview:grid atIndex:0];
    Scale = AoeRenderScale(Win.screen);
    PxW = b.size.width * Scale;
    PxH = b.size.height * Scale;
    [Report appendFormat:@"%@ %.0fx%.0f pt, render scale %.1f\n", UIDevice.currentDevice.systemVersion, b.size.width, b.size.height, Scale];
    printf("%s", Report.UTF8String);
    CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(frame)];
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    Began = CACurrentMediaTime();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        script();
        [Report appendFormat:@"%.0f frames/s\n", Frames / (CACurrentMediaTime() - Began)];
        [Report appendFormat:@"%d passed, %d failed\n", Passed, Failed];
        [Report writeToFile:[NSString stringWithFormat:@"%s/report.txt", getenv("HARNESS_OUT") ?: "/tmp"] atomically:YES
                   encoding:NSUTF8StringEncoding error:nil];
        fflush(stdout);
        exit(Failed ? 1 : 0);
    });
}
- (void)frame {
    Frames++;
    NSApplication *app = [NSApplication sharedApplication];
    NSEvent *e;
    while ((e = [app nextEventMatchingMask:NSUIntegerMax untilDate:nil inMode:nil dequeue:YES])) [app sendEvent:e];
    if (Base) { AoeBridgeMenuFrame(NULL, 1 / 60.0f); if (!MapCovered) AoeBridgeFrame(View_); }
}
@end

int AoeGameMatchActive(void) { return 1; }

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, @"HarnessDelegate"); }
}
