// Drives the real touch code in an iPad simulator against a stand-in game. The stand-in keeps the
// few values the bridge reads at the same places as the game, and logs every mouse event it gets.
// Scripted fingers, Pencil and mouse go in; the script checks what comes out. See run.sh.
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include <sys/mman.h>
#include "GameBridge.h"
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

// --- The stand-in game ---

static uint8_t *Base, *Game_, *Player, *View_, *Screen_, *Prefs, *Program, *Settings, *SettingNode, *Areas;
static uint8_t *MUnit, *MVillager, *MHouse, *Knight, *Villager, *House;
static NSMutableArray<NSString *> *Log;
static CGFloat Scale;
static double PxW, PxH;
static UIWindow *Win;
static UIView *Host;
enum { UnitX = 700, UnitY = 420, HouseX = 1000, HouseY = 420 };     // points

static void note(NSString *f, ...) {
    va_list a;
    va_start(a, f);
    [Log addObject:[[NSString alloc] initWithFormat:f arguments:a]];
    va_end(a);
}
static uint8_t *block(size_t n) { return calloc(1, n); }

static uint64_t gUpdate(void *v) { (void)v; return 0; }
static float gActualZoom(void *g) { return AOE_AT(float, g, 0xaa8) * 2; }
static float gOut(int x) { (void)x; return 0.75f; }
static float gIn(int x) { (void)x; return 1.25f; }
static void gSetZoom(void *g, float z, int now, uint64_t us) { (void)now; (void)us; AOE_AT(float, g, 0xaa8) = z; }
static void gSetLoc(void *p, float x, float y, int f) {
    (void)f;
    AOE_AT(float, p, 0x210) = MIN(MAX(x, 0), 119.5f);
    AOE_AT(float, p, 0x214) = MIN(MAX(y, 0), 119.5f);
}
static void gSetMode(void *g, int m, int s) { (void)s; AOE_AT(int32_t, g, 0xa88) = m; note(@"mode %d", m); }
static void gUnselect(void *p, int all) { (void)all; AOE_AT(int32_t, p, 0x474) = 0; AOE_AT(void *, p, 0x290) = NULL; }
static void gPanel(void *v, void *o) { (void)v; (void)o; }
static void gEndDrag(void *v) { AOE_AT(int32_t, v, 0x218) = 0; }

static void *objectAt(double x, double y) {
    x /= Scale; y /= Scale;
    if (hypot(x - UnitX, y - UnitY) < 20) return Knight;
    if (hypot(x - HouseX, y - HouseY) < 30) return House;
    return NULL;
}
static int gPick(void *v, int what, int filter, void *cursor, void *info, void *skip, int a, int b, void *c) {
    (void)v; (void)filter; (void)skip; (void)a; (void)b; (void)c;
    void *o = objectAt(AOE_AT(int32_t, cursor, 0), AOE_AT(int32_t, cursor, 4));
    AOE_AT(void *, info, 0x10) = o;
    return o ? 2 : (what & 1);
}
static void choose(uint8_t *unit) {
    AOE_AT(void *, Player, 0x290) = unit;
    AOE_AT(int32_t, Player, 0x474) = unit ? 1 : 0;
}
static int gLeftUp(void *v, void *e) {
    (void)v;
    int x = AOE_AT(int16_t, e, 8), y = AOE_AT(int16_t, e, 0xa);
    void *o = objectAt(x, y);
    BOOL oneButton = AOE_AT(int32_t, SettingNode, 0x14) == 0;
    int mode = AOE_AT(int32_t, Game_, 0xa88);
    if (mode == 7) { note(@"place"); return 1; }
    if (mode) { note(@"target"); return 1; }
    if (oneButton && AOE_AT(int32_t, Player, 0x474) && !o) { note(@"order"); return 1; }
    choose(o);
    note(o ? @"select" : @"deselect");
    return 1;
}

static void buildGame(void) {
    Base = mmap(NULL, 0x5a00000, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    uint8_t **all[] = { &Game_, &Player, &View_, &Screen_, &Prefs, &Program, &Settings, &SettingNode, &Areas,
                        &MUnit, &MVillager, &MHouse, &Knight, &Villager, &House };
    for (size_t i = 0; i < sizeof(all) / sizeof(*all); i++) *all[i] = block(0x2000);
    AOE_AT(void *, Base, AoeAtBaseGame) = Game_;
    AOE_AT(void *, Base, AoeAtScreen) = Screen_;
    AOE_AT(void *, Base, AoeAtSettings) = Settings;
    AOE_AT(void *, Settings, 0x40) = SettingNode;
    AOE_AT(int32_t, SettingNode, 0x10) = 3;
    AOE_AT(int32_t, SettingNode, 0x14) = 1;
    AOE_AT(void *, Game_, 0x388) = Prefs;
    AOE_AT(uint8_t, Prefs, 0x381) = 1;
    AOE_AT(void *, Game_, 0x500) = Program;
    AOE_AT(int32_t, Program, 8) = 1;
    AOE_AT(float, Game_, 0xaa8) = 1;
    AOE_AT(float, Game_, 0xaac) = 1;
    AOE_AT(float, Game_, 0xab0) = 96;
    AOE_AT(void *, Screen_, 0xa48) = View_;
    AOE_AT(void *, View_, 0x158) = Player;
    AOE_AT(int32_t, View_, 0x198) = (int)PxW;
    AOE_AT(int32_t, View_, 0x19c) = (int)PxH;
    AOE_AT(float, Player, 0x210) = AOE_AT(float, Player, 0x214) = 60;
    // HUD: a bar on top and the panel at the bottom.
    int32_t top[4] = { 0, 0, (int)PxW, (int)(PxH * 0.05) }, low[4] = { 0, (int)(PxH * 0.8), (int)PxW, (int)PxH };
    memcpy(Areas + 0x28, top, 16);
    AOE_AT(void *, Areas, 0) = Areas + 0x100;
    memcpy(Areas + 0x128, low, 16);
    AOE_AT(void *, Screen_, 0xd20) = Areas;
    uint8_t *m[] = { MUnit, MVillager, MHouse }, *o[] = { Knight, Villager, House };
    for (int i = 0; i < 3; i++) {
        AOE_AT(uint8_t, m[i], 8) = i == 2 ? 0x50 : 0x46;
        AOE_AT(uint16_t, m[i], 0x20) = i == 1 ? 4 : 12;
        AOE_AT(int16_t, m[i], 0x4a) = 100;
        AOE_AT(void *, o[i], 0x10) = m[i];
        AOE_AT(void *, o[i], 0x20) = Player;
        AOE_AT(uint8_t, o[i], 0x164) = 2;
        AOE_AT(float, o[i], 0x118) = 100;
    }
    AoeGame g = { Base, gUpdate, gLeftUp, gSetLoc, gSetZoom, gActualZoom, gOut, gIn, gSetMode, gUnselect, gPanel, gPick, gEndDrag };
    AoeBridgeAttach(&g);
}

@interface StandInView : NSView
@end
@implementation StandInView
static int Downs, Ups;
static void mouse(NSString *name, NSEvent *e) {
    CGFloat h = Host.bounds.size.height;
    CGPoint p = CGPointMake(e.locationInWindow.x, h - e.locationInWindow.y);
    note(@"%@ %.0f,%.0f%@%@", name, p.x, p.y, e.clickCount > 1 ? @" x2" : @"", e.modifierFlags ? @" shift" : @"");
}
- (void)mouseDown:(NSEvent *)e { Downs++; mouse(@"down", e); }
- (void)mouseDragged:(NSEvent *)e { mouse(@"drag", e); }
- (void)mouseMoved:(NSEvent *)e { mouse(@"move", e); }
- (void)rightMouseDown:(NSEvent *)e { Downs++; mouse(@"rdown", e); }
- (void)rightMouseDragged:(NSEvent *)e { mouse(@"rdrag", e); }
- (void)rightMouseUp:(NSEvent *)e { Ups++; mouse(@"rup", e); }
- (void)scrollWheel:(NSEvent *)e { note(@"wheel %+.0f", e.deltaY); }
- (void)keyDown:(NSEvent *)e { note(@"key %d", e.keyCode); }
- (void)keyUp:(NSEvent *)e { (void)e; }
- (void)mouseUp:(NSEvent *)e {
    Ups++;
    mouse(@"up", e);
    if (!Base) return;
    CGFloat h = self.deHost.bounds.size.height;
    uint8_t ev[64] = {0};
    AOE_AT(int16_t, ev, 8) = (int16_t)(e.locationInWindow.x * Scale);
    AOE_AT(int16_t, ev, 0xa) = (int16_t)((h - e.locationInWindow.y) * Scale);
    CGFloat y = AOE_AT(int16_t, ev, 0xa);
    if (y >= PxH * 0.05 && y < PxH * 0.8 && !AOE_AT(uint8_t, Screen_, 0xcd4)) AoeBridgeLeftUp(View_, ev);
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

static FakeEvent *Ev;

static void onMain(dispatch_block_t b) { if (NSThread.isMainThread) b(); else dispatch_sync(dispatch_get_main_queue(), b); }
// Waits, and on a slow machine until the game has drawn about as many frames as a fast one would.
static int Frames, InputFrame;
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
static void tap(double x, double y) { FakeTouch *t = finger(x, y); rest(0.05); lift(t); rest(0.12); }

// --- Checking ---

static int Failed, Passed;
static double Began;
static NSMutableString *Report;

static NSString *seen(void) {
    // The game reads its events once per frame: let it get to the last one.
    for (int i = 0; i < 400 && *(volatile int *)&Frames < InputFrame + 2; i++) usleep(5000);
    __block NSString *s;
    onMain(^{ s = [Log componentsJoinedByString:@" | "]; });
    return s;
}
static void fresh(uint8_t *unit, int mode) {
    rest(0.4);
    onMain(^{
        choose(unit);
        AOE_AT(int32_t, Game_, 0xa88) = mode;
        AOE_AT(uint8_t, Screen_, 0xcd4) = 0;
        AOE_AT(float, Player, 0x210) = AOE_AT(float, Player, 0x214) = 60;
        AOE_AT(float, Game_, 0xaa8) = 1;
    });
    rest(0.1);
    onMain(^{ [Log removeAllObjects]; Downs = Ups = 0; });
}
static void check(BOOL ok, NSString *what) {
    ok ? Passed++ : Failed++;
    NSString *line = [NSString stringWithFormat:@"%@ %@%@\n", ok ? @"ok  " : @"FAIL", what, ok ? @"" : [@"\n       got: " stringByAppendingString:seen()]];
    [Report appendString:line];
    printf("%5.1f %s", CACurrentMediaTime() - Began, line.UTF8String);
}
static BOOL has(NSString *s) { return [seen() containsString:s]; }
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

static void shot(NSString *name) {
    rest(0.35);
    onMain(^{
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:Win.bounds];
        NSData *png = [r PNGDataWithActions:^(UIGraphicsImageRendererContext *c) { (void)c; [Win drawViewHierarchyInRect:Win.bounds afterScreenUpdates:YES]; }];
        [png writeToFile:[NSString stringWithFormat:@"%s/%@.png", getenv("HARNESS_OUT") ?: "/tmp", name] atomically:YES];
    });
}
static UIView *keyNamed(NSString *name) {
    __block UIView *found;
    onMain(^{
        NSMutableArray<UIView *> *q = [NSMutableArray arrayWithObject:Win];
        while (q.count) {
            UIView *v = q.lastObject;
            [q removeLastObject];
            if (v.hidden) continue;
            if ([v isKindOfClass:UIButton.class] && [v.accessibilityLabel isEqualToString:name]) found = v;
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

static void script(void) {
    double W = Win.bounds.size.width, H = Win.bounds.size.height;

    // Without the bridge: same gestures through mouse events.
    check(!AoeBridgeActive(), @"unknown executable: the bridge stays off");
    double t0 = CACurrentMediaTime();
    onMain(^{ [NSNotificationCenter.defaultCenter postNotificationName:@"AoeMatchActiveDidChange" object:nil]; });
    [Report appendFormat:@"first build of the rails: %.2f s\n", CACurrentMediaTime() - t0];
    rest(0.2);
    onMain(^{ [Log removeAllObjects]; });
    tap(500, 400);
    check(has(@"down 500,400") && has(@"up 500,400") && !has(@"rdown"), @"fallback: tap clicks");
    FakeTouch *f = finger(500, 400);
    slide(f, 700, 420, 30);
    rest(0.5);
    lift(f);
    rest(0.8);
    check(has(@"rdown") && has(@"rdrag") && has(@"rup"), @"fallback: drag scrolls with the right button");
    balanced(@"fallback drag");
    onMain(^{ [Log removeAllObjects]; });
    f = finger(500, 400);
    slide(f, 700, 400, 6);
    lift(f);
    tap(600, 300);
    rest(0.8);
    check(!has(@"down 600,300"), @"fallback: a touch stops the gliding map and clicks nothing");
    onMain(^{ [Log removeAllObjects]; });
    f = finger(500, 400);
    slide(f, 560, 400, 6);
    rest(0.12);
    lift(f);
    tap(600, 300);
    rest(0.8);
    NSString *all = seen();
    check([all rangeOfString:@"down 600,300"].location > [all rangeOfString:@"rup"].location && has(@"down 600,300"),
          @"fallback: a tap right after a drag waits for the right button");
    balanced(@"fallback drag + tap");

    onMain(^{ buildGame(); });
    rest(0.3);
    shot(@"1-first-match-guide");
    onMain(^{
        for (UIView *v in Win.subviews) if ([NSStringFromClass(v.class) isEqualToString:@"AoeGuideView"]) [v touchesEnded:[NSSet set] withEvent:nil];
    });

    fresh(NULL, 0);
    tap(UnitX, UnitY);
    check(has(@"select"), @"tap on a unit selects it");
    fresh(Knight, 0);
    tap(500, 300);
    check(has(@"order") && !has(@"deselect") && !has(@"rdown"), @"units selected: tap on the ground orders");
    check(AOE_AT(int32_t, SettingNode, 0x14) == 1, @"the player's mouse setting is untouched afterwards");
    fresh(Villager, 0);
    tap(HouseX, HouseY);
    check(has(@"select") && !has(@"order"), @"villagers selected: tap on your own house opens it");
    fresh(House, 0);
    tap(500, 300);
    check(has(@"deselect"), @"building selected: tap on the ground closes it");
    fresh(Knight, 0);
    for (int i = 0; i < 5; i++) { FakeTouch *t = finger(400 + 60 * i, 300 + 20 * i); rest(0.02); lift(t); rest(0.02); }
    rest(0.15);
    onMain(^{ NSUInteger n = 0; for (NSString *s in Log) n += [s isEqualToString:@"order"]; check(n == 5, @"five very quick taps are five orders"); });
    balanced(@"quick taps");
    fresh(NULL, 0);
    tap(UnitX, UnitY);
    tap(UnitX + 6, UnitY + 4);
    check(has(@"down 700,420 x2"), @"double tap is a double click on the same spot");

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
    check(!has(@"down") && !has(@"order") && !has(@"rdown"), @"dragging the map sends no clicks");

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
    check(hypot(a.x - b.x, a.y - b.y) < 1e-3 && !has(@"order"), @"a touch stops the gliding map and orders nothing");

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
    check(!has(@"down") && !has(@"order") && !has(@"wheel") && AOE_AT(int32_t, Player, 0x474) == 1, @"two fingers on the map send no clicks");

    fresh(Knight, 0);
    f = finger(500, 400);
    rest(0.03);
    g = finger(640, 420);
    rest(0.06);
    lift(f);
    rest(0.02);
    lift(g);
    rest(0.15);
    check(AOE_AT(int32_t, Player, 0x474) == 0 && !has(@"down"), @"two-finger tap deselects without a click");

    // Hold
    fresh(Knight, 0);
    f = finger(500, 300);
    rest(0.36);
    lift(f);
    rest(0.1);
    check(has(@"rdown 500,300") && has(@"rup 500,300") && !has(@"| down"), @"hold and lift is a right click");
    fresh(NULL, 0);
    f = finger(500, 300);
    rest(0.36);
    slide(f, 760, 460, 12);
    lift(f);
    rest(0.1);
    check(has(@"down 500,300") && has(@"up 760,460") && !has(@"rdown"), @"hold and drag draws the box from the first point");
    balanced(@"box");

    // Placing
    fresh(Villager, 7);
    f = finger(500, 300);
    rest(0.4);
    slide(f, 620, 380, 10);
    check(!has(@"down") && has(@"move 620,380"), @"placing: the building follows the finger");
    shot(@"5-placing");
    lift(f);
    rest(0.1);
    check(has(@"down 620,380") && has(@"place"), @"placing: lift sets it down");
    balanced(@"placing");
    fresh(Villager, 7);
    f = finger(500, 400);
    g = finger(640, 420);
    slide(f, 560, 440, 8);
    slide(g, 700, 460, 8);
    lift(f);
    lift(g);
    rest(0.15);
    check(!has(@"down") && AOE_AT(int32_t, Game_, 0xa88) == 7, @"placing: two fingers move the map, nothing is placed");
    fresh(Villager, 7);
    pushKey(@"Cancel", 0.05);
    check(has(@"mode 0") && AOE_AT(int32_t, Player, 0x474) == 1, @"placing: Cancel leaves it and keeps the selection");
    fresh(Villager, 0x15);
    f = finger(500, 300);
    slide(f, 700, 340, 10);
    check(has(@"down 500,300"), @"walls: the line starts where the finger landed");
    lift(f);
    rest(0.05);
    check(has(@"up 700,340"), @"walls: and ends where it lifts");
    fresh(Knight, 137);
    f = finger(500, 300);
    slide(f, 600, 300, 8);
    lift(f);
    check(!has(@"down"), @"choosing a target: dragging still moves the map");
    rest(1.8);
    tap(520, 320);
    check(has(@"target"), @"choosing a target: tap confirms");

    // HUD
    double py = H * 0.9;
    fresh(Knight, 0);
    f = finger(200, py);
    rest(0.05);
    check(has(@"move 200") && !has(@"down"), @"HUD: touch highlights first");
    lift(f);
    rest(0.05);
    check(has(@"down 200"), @"HUD: lift clicks");
    fresh(Knight, 0);
    f = finger(200, py);
    rest(0.6);
    lift(f);
    rest(0.1);
    check(!has(@"down"), @"HUD: resting on a button only shows its tooltip");
    fresh(Knight, 0);
    f = finger(200, py);
    slide(f, 200, H * 0.5, 10);
    lift(f);
    rest(0.1);
    check(!has(@"down") && !has(@"order"), @"HUD: sliding off a button cancels");
    fresh(Knight, 0);
    f = finger(W * 0.9, py);
    rest(0.1);
    check(has(@"down"), @"minimap: jumps on touch");
    slide(f, W * 0.93, py + 10, 5);
    lift(f);
    rest(0.1);
    check(has(@"drag"), @"minimap: follows the finger");
    balanced(@"HUD");

    // Menus
    fresh(Knight, 0);
    onMain(^{ AOE_AT(uint8_t, Screen_, 0xcd4) = 1; });
    rest(0.1);
    shot(@"6-menu-no-rails");
    tap(600, 400);
    check(has(@"down 600,400") && !has(@"order"), @"menu: tap clicks");
    onMain(^{ [Log removeAllObjects]; });
    f = finger(600, 400);
    slide(f, 600, 250, 12);
    lift(f);
    rest(0.1);
    check(has(@"wheel -1") && !has(@"down"), @"menu: vertical drag scrolls the list");
    rest(1.5);
    onMain(^{ [Log removeAllObjects]; });
    f = finger(600, 400);
    slide(f, 760, 405, 12);
    lift(f);
    rest(0.1);
    check(has(@"down 600,400") && has(@"up 760,405") && !has(@"wheel"), @"menu: sideways drag moves a slider");
    fresh(Knight, 0);
    f = finger(500, 300);
    slide(f, 560, 300, 6);
    onMain(^{ AOE_AT(uint8_t, Screen_, 0xcd4) = 1; });
    rest(0.1);
    slide(f, 700, 300, 6);
    lift(f);
    rest(0.1);
    check(!has(@"down") && !has(@"order"), @"a dialog opening under the finger ends the gesture");

    // Pencil
    fresh(NULL, 0);
    f = press(500, 300, UITouchTypePencil);
    slide(f, 640, 420, 10);
    g = finger(900, 500);
    slide(f, 720, 460, 5);
    lift(g);
    lift(f);
    rest(0.1);
    check(has(@"down 500,300") && has(@"up 720,460") && !has(@"down 900"), @"Pencil drag draws a box at once, the resting hand is ignored");
    fresh(Knight, 0);
    f = finger(900, 500);
    rest(0.02);
    g = press(500, 300, UITouchTypePencil);
    rest(0.04);
    lift(g);
    lift(f);
    rest(0.1);
    check(has(@"down 500,300") && has(@"order") && !has(@"down 900"), @"Pencil tap orders, also with the hand already down");

    // Mouse
    fresh(Knight, 0);
    onMain(^{ Ev.mask = UIEventButtonMaskPrimary; });
    f = press(500, 300, UITouchTypeIndirectPointer);
    check(has(@"move 500,300 | down 500,300") || (rest(0.02), has(@"move 500,300 | down 500,300")), @"mouse: the button goes down at once");
    slide(f, 520, 310, 4);
    onMain(^{ Ev.mask = 0; });
    lift(f);
    rest(0.05);
    onMain(^{ NSUInteger n = 0; for (NSString *s in Log) n += [s hasPrefix:@"drag"]; check(n == 4, @"mouse: every movement arrives"); });
    check(has(@"up 520,310") && has(@"deselect") && !has(@"order"), @"mouse: a click keeps the mouse rules of the game");
    onMain(^{ [Log removeAllObjects]; Ev.mask = UIEventButtonMaskSecondary; });
    f = press(500, 300, UITouchTypeIndirectPointer);
    onMain(^{ Ev.mask = 0; });
    lift(f);
    rest(0.05);
    check(has(@"rdown 500,300") && has(@"rup 500,300"), @"mouse: right click stays a right click");
    check(keyNamed(@"Idle") == nil, @"mouse: the thumb rails are gone");

    // Interruption
    fresh(NULL, 0);
    f = finger(500, 300);
    rest(0.36);
    slide(f, 600, 400, 6);
    onMain(^{ [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillResignActiveNotification object:UIApplication.sharedApplication]; });
    rest(0.1);
    balanced(@"leaving the app during a box");
    lift(f);
    tap(UnitX, UnitY);
    check(has(@"select"), @"after leaving the app in the middle of a box, touch works on");

    // Rails
    fresh(NULL, 0);
    check(!keyNamed(@"Deselect") && !keyNamed(@"Queue") && keyNamed(@"Idle"), @"nothing selected: no command keys");
    shot(@"2-nothing-selected");
    fresh(Knight, 0);
    check(keyNamed(@"Attack") && keyNamed(@"Patrol") && keyNamed(@"Deselect") && !keyNamed(@"Garrison"), @"army: attack, patrol, stop, queue, deselect");
    shot(@"3-army");
    pushKey(@"Queue", 0.05);
    tap(500, 300);
    check(has(@"down 500,300 shift"), @"Queue stays on for the next taps");
    pushKey(@"Queue", 0.05);
    onMain(^{ [Log removeAllObjects]; });
    pushKey(@"Attack", 0.05);
    check(has(@"key 15"), @"Attack presses the game's own hotkey");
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
    if (Base) AoeBridgeFrame(View_);
}
@end

int AoeGameMatchActive(void) { return 1; }

int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, @"HarnessDelegate"); }
}
