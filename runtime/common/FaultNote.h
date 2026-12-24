// Writes down where the app first faulted. The game has a crash handler of its own; when that dies
// as well, the system's report shows the handler and lacks the function that failed first.
// Only for a start with `-Aoe2PadFaultNote YES`. The note goes to Caches/AoE2PadBench/fault.txt,
// then the game's handler runs as it would have without this.
#pragma once
#import <Foundation/Foundation.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/ucontext.h>
#include <unistd.h>

static const int AoeFaultSignals[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT, SIGFPE };
static struct sigaction AoeFaultNext[NSIG];
static int AoeFaultFile = -1;
static atomic_flag AoeFaultSeen = ATOMIC_FLAG_INIT;

// Nothing in here may allocate or take a lock.
static void AoeFaultWord(const char *name, uint64_t v) {
    char s[64], *p = s;
    while (*name && p < s + 40) *p++ = *name++;
    *p++ = ' ';
    for (int i = 60; i >= 0; i -= 4) *p++ = "0123456789abcdef"[v >> i & 15];
    *p++ = '\n';
    (void)!write(AoeFaultFile, s, (size_t)(p - s));
}
__attribute__((unused)) static bool AoeFaultRead(uint64_t at, void *to, size_t n) {
    vm_size_t got = 0;
    return at > 4096 && vm_read_overwrite(mach_task_self(), (vm_address_t)at, n, (vm_address_t)to, &got) == KERN_SUCCESS && got == n;
}

static void AoeFaultNoted(int sig, siginfo_t *info, void *context) {
    int before = errno;
    if (!atomic_flag_test_and_set(&AoeFaultSeen)) {
        AoeFaultWord("signal", (uint64_t)sig);
        AoeFaultWord("code", (uint64_t)info->si_code);
        AoeFaultWord("address", (uint64_t)info->si_addr);
#if defined(__arm64__)                      // the simulator's build has a slice for Intel
        const __typeof__(*((ucontext_t *)context)->uc_mcontext) *m = ((ucontext_t *)context)->uc_mcontext;
        AoeFaultWord("esr", m->__es.__esr);
        AoeFaultWord("pc", (uint64_t)arm_thread_state64_get_pc(m->__ss));
        AoeFaultWord("lr", (uint64_t)arm_thread_state64_get_lr(m->__ss));
        uint64_t fp = (uint64_t)arm_thread_state64_get_fp(m->__ss), next[2];
        for (int i = 0; i < 32 && AoeFaultRead(fp, next, sizeof(next)); i++) {
            AoeFaultWord("frame", next[1]);
            if (next[0] <= fp) break;
            fp = next[0];
        }
        for (int i = 0; i < 29; i++) {
            char name[4] = { 'x', (char)('0' + i / 10), (char)('0' + i % 10), 0 };
            uint64_t v = m->__ss.__x[i], at[6];
            AoeFaultWord(name, v);
            if (AoeFaultRead(v, at, sizeof(at))) for (int k = 0; k < 6; k++) AoeFaultWord("    ", at[k]);
        }
#endif
    }
    errno = before;
    const struct sigaction *n = &AoeFaultNext[sig];
    if (n->sa_flags & SA_SIGINFO) { n->sa_sigaction(sig, info, context); return; }
    if (n->sa_handler == SIG_DFL) signal(sig, SIG_DFL);     // the fault repeats and ends the app
    else if (n->sa_handler != SIG_IGN) n->sa_handler(sig);
}

// Later than the game's start, or its handler would replace ours.
static void AoeArmFaultNote(void) {
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"Aoe2PadFaultNote"]) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        NSString *dir = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                         stringByAppendingPathComponent:@"AoE2PadBench"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        AoeFaultFile = open([dir stringByAppendingPathComponent:@"fault.txt"].fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (AoeFaultFile < 0) return;
        for (uint32_t i = 0; i < _dyld_image_count(); i++) {
            const char *path = _dyld_get_image_name(i), *name = path ? strrchr(path, '/') : NULL;
            AoeFaultWord(name ? name + 1 : "?", (uint64_t)_dyld_get_image_header(i));
        }
        for (size_t i = 0; i < sizeof(AoeFaultSignals) / sizeof(*AoeFaultSignals); i++) {
            int sig = AoeFaultSignals[i];
            sigaction(sig, NULL, &AoeFaultNext[sig]);
            struct sigaction ours = AoeFaultNext[sig];
            ours.sa_flags = (ours.sa_flags & SA_ONSTACK) | SA_SIGINFO;
            ours.sa_sigaction = AoeFaultNoted;
            sigaction(sig, &ours, NULL);
        }
        AoeFaultWord("armed", 1);
    });
}
