#pragma once
#import <Foundation/Foundation.h>
#include <execinfo.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

static inline BOOL AoeVerboseLogging(void) {
    static int enabled = -1;
    if (enabled < 0) enabled = getenv("AOE2PAD_VERBOSE") != NULL;
    return enabled != 0;
}

#define AOE_LOG(fmt, ...) do { fprintf(stderr, "[AoE2Pad] " fmt "\n", ##__VA_ARGS__); } while (0)
#define AOE_VLOG(fmt, ...) do { if (AoeVerboseLogging()) fprintf(stderr, "[AoE2Pad] " fmt "\n", ##__VA_ARGS__); } while (0)

static inline NSString *AoeDiagBaseURL(void) {
    static NSString *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *u = [NSBundle.mainBundle.infoDictionary objectForKey:@"Aoe2PadDiagBaseURL"];
        if (![u isKindOfClass:NSString.class] || !u.length) {
            const char *env = getenv("AOE2PAD_DIAG_URL");
            if (env && *env) u = @(env);
        }
        if (u.length) {
            while ([u hasSuffix:@"/"]) u = [u substringToIndex:u.length - 1];
            cached = u;
        }
    });
    return cached;
}

static inline void AoePostDiag(NSString *path, NSString *body, BOOL waitBriefly) {
    NSString *base = AoeDiagBaseURL();
    if (!base.length || !body.length) return;
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:(path ?: @"/diag")]];
    if (!url) return;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 3.0;
    req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_semaphore_t sem = waitBriefly ? dispatch_semaphore_create(0) : nil;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        (void)d; (void)r; (void)e;
        if (sem) dispatch_semaphore_signal(sem);
    }] resume];
    if (sem) dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)));
}

__attribute__((noreturn, unused)) static void AoeUnsupported(const char *name) {
    fprintf(stderr, "[AoE2Pad] UNSUPPORTED_BOUNDARY %s\n", name ? name : "(null)");
    void *frames[32];
    int count = backtrace(frames, 32);
    backtrace_symbols_fd(frames, count, STDERR_FILENO);
    fflush(stderr);
    @autoreleasepool {
        NSString *msg = [NSString stringWithFormat:@"UNSUPPORTED_BOUNDARY %s\n", name ? name : "(null)"];
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docs) {
            [msg writeToFile:[docs stringByAppendingPathComponent:@"aoe2pad-last-error.txt"]
                  atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        AoePostDiag(@"/diag", msg, YES);
    }
    __builtin_trap();
}

#define AOE_DIAGNOSTIC_CLASS(NAME) \
    @interface NAME : NSObject @end \
    @implementation NAME \
    - (instancetype)init { AoeUnsupported("-[" #NAME " init]"); } \
    + (BOOL)resolveClassMethod:(SEL)sel { \
        fprintf(stderr, "[AoE2Pad] UNSUPPORTED_SELECTOR +[%s %s]\n", #NAME, sel_getName(sel)); \
        AoeUnsupported(#NAME); \
    } \
    + (BOOL)resolveInstanceMethod:(SEL)sel { \
        fprintf(stderr, "[AoE2Pad] UNSUPPORTED_SELECTOR -[%s %s]\n", #NAME, sel_getName(sel)); \
        AoeUnsupported(#NAME); \
    } \
    @end
