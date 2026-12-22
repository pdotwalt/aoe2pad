// In-process Steam IPC shim for iPadOS (re-exports libSystem):
// 1. Native Mach responder for `com.valvesoftware.steam.ipctool` (opcodes 13 & 14)
//    -> eliminates retargeting Valve's `ipcserver` binary and hardcoded offsets!
// 2. In-process SysV semaphores (semget/semop/semctl) so libtier0_s works on iPadOS.
// 3. Optional Stock MacBook Neo Relay mode: redirects loopback port 57343 over
//    LAN/Tailscale TCP to 100% unmodified macOS Steam on your MacBook Neo.
// 4. Safe EPERM stubs for posix_spawn/popen so Steam never tries spawning helpers/uploaders.
#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <semaphore.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <syslog.h>
#include <unistd.h>

// --- 1. In-Process SysV Semaphores ---

struct AoeSemBuf { unsigned short sem_num; short sem_op; short sem_flg; };
#define AOE_IPC_CREAT  001000
#define AOE_IPC_EXCL   002000
#define AOE_IPC_NOWAIT 004000
#define AOE_IPC_PRIVATE ((key_t)0)
enum { AOE_IPC_RMID = 0, AOE_IPC_SET = 1, AOE_IPC_STAT = 2,
       AOE_GETNCNT = 3, AOE_GETPID = 4, AOE_GETVAL = 5, AOE_GETALL = 6,
       AOE_GETZCNT = 7, AOE_SETVAL = 8, AOE_SETALL = 9 };
enum { kAoeSemLimit = 256, kAoeSemBase = 0x5000 };

static struct { key_t key; int count, used, removed; int *values; pid_t lastPID; } AoeSemSets[kAoeSemLimit];
static pthread_mutex_t AoeSemLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t AoeSemCond = PTHREAD_COND_INITIALIZER;

static int AoeSemIdx(int id) {
    int i = id - kAoeSemBase;
    return (i >= 0 && i < kAoeSemLimit && AoeSemSets[i].used && !AoeSemSets[i].removed) ? i : -1;
}

int semget(key_t key, int count, int flags) {
    pthread_mutex_lock(&AoeSemLock);
    int found = -1, slot = -1, res = -1;
    for (int i = 0; i < kAoeSemLimit; i++) {
        if (AoeSemSets[i].used && !AoeSemSets[i].removed && key != AOE_IPC_PRIVATE && AoeSemSets[i].key == key) {
            found = i; break;
        }
        if (!AoeSemSets[i].used && slot < 0) slot = i;
    }
    if (found >= 0) {
        if ((flags & AOE_IPC_CREAT) && (flags & AOE_IPC_EXCL)) errno = EEXIST;
        else if (count > AoeSemSets[found].count) errno = EINVAL;
        else res = kAoeSemBase + found;
    } else if (!(flags & AOE_IPC_CREAT) && key != AOE_IPC_PRIVATE) {
        errno = ENOENT;
    } else if (count <= 0 || slot < 0) {
        errno = (count <= 0) ? EINVAL : ENOSPC;
    } else {
        AoeSemSets[slot].values = calloc((size_t)count, sizeof(int));
        if (!AoeSemSets[slot].values) errno = ENOMEM;
        else {
            AoeSemSets[slot].key = key;
            AoeSemSets[slot].count = count;
            AoeSemSets[slot].used = 1;
            AoeSemSets[slot].removed = 0;
            res = kAoeSemBase + slot;
        }
    }
    pthread_mutex_unlock(&AoeSemLock);
    return res;
}

int semop(int id, struct AoeSemBuf *ops, size_t count) {
    pthread_mutex_lock(&AoeSemLock);
    int res = -1;
    for (;;) {
        int i = AoeSemIdx(id);
        if (i < 0) {
            int raw = id - kAoeSemBase;
            errno = (raw >= 0 && raw < kAoeSemLimit && AoeSemSets[raw].removed) ? EIDRM : EINVAL;
            break;
        }
        int ready = 1, nowait = 0;
        for (size_t k = 0; k < count; k++) {
            if (ops[k].sem_num >= AoeSemSets[i].count) { errno = EFBIG; ready = -1; break; }
            int v = AoeSemSets[i].values[ops[k].sem_num];
            if ((ops[k].sem_op < 0 && v < -ops[k].sem_op) || (ops[k].sem_op == 0 && v != 0)) {
                ready = 0;
                nowait |= ops[k].sem_flg & AOE_IPC_NOWAIT;
            }
        }
        if (ready < 0) break;
        if (ready) {
            for (size_t k = 0; k < count; k++) AoeSemSets[i].values[ops[k].sem_num] += ops[k].sem_op;
            AoeSemSets[i].lastPID = getpid();
            pthread_cond_broadcast(&AoeSemCond);
            res = 0;
            break;
        }
        if (nowait) { errno = EAGAIN; break; }
        pthread_cond_wait(&AoeSemCond, &AoeSemLock);
    }
    pthread_mutex_unlock(&AoeSemLock);
    return res;
}

int semctl(int id, int num, int cmd, ...) {
    va_list ap;
    va_start(ap, cmd);
    union { int val; void *buf; unsigned short *arr; } arg = {0};
    if (cmd == AOE_SETVAL) arg.val = va_arg(ap, int);
    else if (cmd == AOE_SETALL || cmd == AOE_GETALL || cmd == AOE_IPC_STAT || cmd == AOE_IPC_SET) arg.buf = va_arg(ap, void *);
    va_end(ap);

    pthread_mutex_lock(&AoeSemLock);
    int i = AoeSemIdx(id), res = -1;
    if (i < 0) errno = EINVAL;
    else if (num < 0 || (num >= AoeSemSets[i].count &&
                         (cmd == AOE_GETVAL || cmd == AOE_SETVAL || cmd == AOE_GETNCNT ||
                          cmd == AOE_GETZCNT || cmd == AOE_GETPID))) {
        errno = EINVAL;
    } else {
        switch (cmd) {
            case AOE_GETVAL: res = AoeSemSets[i].values[num]; break;
            case AOE_SETVAL: AoeSemSets[i].values[num] = arg.val; pthread_cond_broadcast(&AoeSemCond); res = 0; break;
            case AOE_GETALL: for (int k = 0; k < AoeSemSets[i].count; k++) arg.arr[k] = (unsigned short)AoeSemSets[i].values[k]; res = 0; break;
            case AOE_SETALL: for (int k = 0; k < AoeSemSets[i].count; k++) AoeSemSets[i].values[k] = arg.arr[k]; pthread_cond_broadcast(&AoeSemCond); res = 0; break;
            case AOE_GETPID: res = AoeSemSets[i].lastPID; break;
            case AOE_GETNCNT: case AOE_GETZCNT: res = 0; break;
            case AOE_IPC_RMID:
                AoeSemSets[i].removed = 1; free(AoeSemSets[i].values); AoeSemSets[i].values = NULL; AoeSemSets[i].used = 0;
                pthread_cond_broadcast(&AoeSemCond); res = 0; break;
            case AOE_IPC_SET: res = 0; break;
            default: errno = EINVAL; break;
        }
    }
    pthread_mutex_unlock(&AoeSemLock);
    return res;
}

// --- 1b. In-Process POSIX Named Semaphores (prevents XNU kernel semaphore leaks on SIGKILL/crash!) ---

enum { kAoePosixSemLimit = 256 };
struct AoePosixSem {
    int used;
    int unlinked;
    int refs;
    unsigned int value;
    char name[128];
};

static struct AoePosixSem AoePosixSems[kAoePosixSemLimit];
static pthread_mutex_t AoePosixSemLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t AoePosixSemCond = PTHREAD_COND_INITIALIZER;

static struct AoePosixSem *AoePosixSemFromPtr(sem_t *sem) {
    if (!sem || sem == SEM_FAILED) return NULL;
    uintptr_t p = (uintptr_t)sem;
    uintptr_t base = (uintptr_t)&AoePosixSems[0];
    uintptr_t end = (uintptr_t)&AoePosixSems[kAoePosixSemLimit];
    if (p < base || p >= end || ((p - base) % sizeof(struct AoePosixSem)) != 0) return NULL;
    struct AoePosixSem *s = (struct AoePosixSem *)p;
    return s->used ? s : NULL;
}

sem_t *sem_open(const char *name, int oflag, ...) {
    if (!name || !*name) { errno = EINVAL; return SEM_FAILED; }
    unsigned int initVal = 0;
    if (oflag & O_CREAT) {
        va_list ap;
        va_start(ap, oflag);
        (void)va_arg(ap, int); // mode_t promoted to int
        initVal = va_arg(ap, unsigned int);
        va_end(ap);
    }
    pthread_mutex_lock(&AoePosixSemLock);
    struct AoePosixSem *found = NULL, *slot = NULL;
    for (int i = 0; i < kAoePosixSemLimit; i++) {
        if (AoePosixSems[i].used && !AoePosixSems[i].unlinked && strcmp(AoePosixSems[i].name, name) == 0) {
            found = &AoePosixSems[i];
            break;
        }
        if (!AoePosixSems[i].used && !slot) slot = &AoePosixSems[i];
    }
    sem_t *ret = SEM_FAILED;
    if (found) {
        if ((oflag & O_CREAT) && (oflag & O_EXCL)) {
            errno = EEXIST;
        } else {
            found->refs++;
            ret = (sem_t *)found;
        }
    } else if (!(oflag & O_CREAT)) {
        errno = ENOENT;
    } else if (!slot) {
        errno = ENFILE;
    } else {
        memset(slot, 0, sizeof(*slot));
        slot->used = 1;
        slot->refs = 1;
        slot->value = initVal;
        strlcpy(slot->name, name, sizeof(slot->name));
        ret = (sem_t *)slot;
    }
    pthread_mutex_unlock(&AoePosixSemLock);
    return ret;
}

int sem_trywait(sem_t *sem) {
    pthread_mutex_lock(&AoePosixSemLock);
    struct AoePosixSem *s = AoePosixSemFromPtr(sem);
    int rc = -1;
    if (!s) {
        errno = EINVAL;
    } else if (s->value > 0) {
        s->value--;
        rc = 0;
    } else {
        errno = EAGAIN;
    }
    pthread_mutex_unlock(&AoePosixSemLock);
    return rc;
}

int sem_wait(sem_t *sem) {
    pthread_mutex_lock(&AoePosixSemLock);
    struct AoePosixSem *s = AoePosixSemFromPtr(sem);
    if (!s) {
        pthread_mutex_unlock(&AoePosixSemLock);
        errno = EINVAL;
        return -1;
    }
    while (s->used && s->value == 0) {
        pthread_cond_wait(&AoePosixSemCond, &AoePosixSemLock);
    }
    int rc = -1;
    if (s->used && s->value > 0) {
        s->value--;
        rc = 0;
    } else {
        errno = EINVAL;
    }
    pthread_mutex_unlock(&AoePosixSemLock);
    return rc;
}

int sem_post(sem_t *sem) {
    pthread_mutex_lock(&AoePosixSemLock);
    struct AoePosixSem *s = AoePosixSemFromPtr(sem);
    int rc = -1;
    if (!s) {
        errno = EINVAL;
    } else {
        s->value++;
        pthread_cond_broadcast(&AoePosixSemCond);
        rc = 0;
    }
    pthread_mutex_unlock(&AoePosixSemLock);
    return rc;
}

int sem_close(sem_t *sem) {
    pthread_mutex_lock(&AoePosixSemLock);
    struct AoePosixSem *s = AoePosixSemFromPtr(sem);
    int rc = -1;
    if (!s) {
        errno = EINVAL;
    } else {
        if (s->refs > 0) s->refs--;
        if (s->unlinked && s->refs == 0) s->used = 0;
        rc = 0;
    }
    pthread_mutex_unlock(&AoePosixSemLock);
    return rc;
}

int sem_unlink(const char *name) {
    if (!name || !*name) { errno = EINVAL; return -1; }
    pthread_mutex_lock(&AoePosixSemLock);
    int rc = -1;
    for (int i = 0; i < kAoePosixSemLimit; i++) {
        if (AoePosixSems[i].used && !AoePosixSems[i].unlinked && strcmp(AoePosixSems[i].name, name) == 0) {
            AoePosixSems[i].unlinked = 1;
            if (AoePosixSems[i].refs == 0) AoePosixSems[i].used = 0;
            rc = 0;
            break;
        }
    }
    if (rc < 0) errno = ENOENT;
    pthread_mutex_unlock(&AoePosixSemLock);
    return rc;
}

// --- 2. Stock MacBook Neo Relay Client Helpers ---

static int AoeRelayConnect(const char *hosts, int port, char kind) {
    if (!hosts || !*hosts || port <= 0) { errno = EINVAL; return -1; }
    const char *token = getenv("AOE2PAD_RELAY_TOKEN");
    char list[512];
    strlcpy(list, hosts, sizeof(list));
    char portStr[16];
    snprintf(portStr, sizeof(portStr), "%d", port);

    for (char *cur = list, *host; (host = strsep(&cur, ","));) {
        if (!*host) continue;
        struct addrinfo hints = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM}, *res = NULL;
        if (getaddrinfo(host, portStr, &hints, &res) != 0) continue;
        for (struct addrinfo *it = res; it; it = it->ai_next) {
            int fd = socket(it->ai_family, it->ai_socktype, it->ai_protocol);
            if (fd < 0) continue;
            int one = 1;
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            int flags = fcntl(fd, F_GETFL);
            fcntl(fd, F_SETFL, flags | O_NONBLOCK);
            int (*realConnect)(int, const struct sockaddr *, socklen_t) = dlsym(RTLD_NEXT, "connect");
            int ok = realConnect && (realConnect(fd, it->ai_addr, it->ai_addrlen) == 0);
            if (!ok && errno == EINPROGRESS) {
                struct pollfd p = {.fd = fd, .events = POLLOUT};
                int err = 0; socklen_t len = sizeof(err);
                ok = poll(&p, 1, 2000) > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0;
            }
            if (ok) {
                fcntl(fd, F_SETFL, flags);
                if (token && *token) {
                    char hdr[192];
                    int n = snprintf(hdr, sizeof(hdr), "AOE2RELAY1 %c %s\n", kind, token);
                    if (write(fd, hdr, (size_t)n) != n) { close(fd); continue; }
                }
                freeaddrinfo(res);
                return fd;
            }
            close(fd);
        }
        freeaddrinfo(res);
    }
    errno = ECONNREFUSED;
    return -1;
}

static int AoeFetchRelayedPath(uint32_t *outPID, char outPath[512]) {
    const char *hosts = getenv("AOE2PAD_RELAY_HOST");
    const char *portStr = getenv("AOE2PAD_RELAY_PORT");
    if (!hosts || !portStr) return -1;
    int fd = AoeRelayConnect(hosts, atoi(portStr), 'P');
    if (fd < 0) return -1;
    struct timeval tv = {3, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    char buf[600] = {0};
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n <= 4 || strncmp(buf, "OK ", 3) != 0) return -1;
    char *nl = strchr(buf, '\n');
    if (nl) *nl = 0;
    char *sp = strchr(buf + 3, ' ');
    if (!sp) return -1;
    *sp = 0;
    *outPID = (uint32_t)strtoul(buf + 3, NULL, 10);
    strlcpy(outPath, sp + 1, 512);
    return (*outPID > 0 && outPath[0] != 0) ? 0 : -1;
}

// --- 3. Native In-Process Mach Responder for `com.valvesoftware.steam.ipctool` ---

static mach_port_t AoeIPCPort = MACH_PORT_NULL;
static pthread_mutex_t AoeIPCLock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t AoeRegPID;
static char AoeRegPath[512];
static _Atomic uint32_t AoeRelayHostPID;
static _Atomic int AoeIPCServerRunning;

static void AoeSendIPCReply(const mach_msg_header_t *reqHdr, void *repBuf, mach_msg_size_t repSize) {
    if (!MACH_PORT_VALID(reqHdr->msgh_remote_port)) return;
    mach_msg_header_t *hdr = (mach_msg_header_t *)repBuf;
    uint32_t remoteType = MACH_MSGH_BITS_REMOTE(reqHdr->msgh_bits);
    uint32_t replyDisp = (remoteType == MACH_MSG_TYPE_PORT_SEND_ONCE)
                             ? MACH_MSG_TYPE_MOVE_SEND_ONCE
                             : MACH_MSG_TYPE_MOVE_SEND;
    hdr->msgh_bits = MACH_MSGH_BITS(replyDisp, 0);
    hdr->msgh_size = repSize;
    hdr->msgh_remote_port = reqHdr->msgh_remote_port;
    hdr->msgh_local_port = MACH_PORT_NULL;
    hdr->msgh_id = reqHdr->msgh_id ? reqHdr->msgh_id : 104;
    mach_msg(hdr, MACH_SEND_MSG | MACH_SEND_TIMEOUT, repSize, 0, MACH_PORT_NULL, 2000, MACH_PORT_NULL);
}

static void *AoeIPCServerLoop(void *unused) {
    (void)unused;
    struct {
        mach_msg_header_t header;
        uint32_t op;
        uint32_t pid;
        char path[512];
        char pad[128];
    } req;

    while (atomic_load(&AoeIPCServerRunning)) {
        memset(&req, 0, sizeof(req));
        mach_msg_return_t mr = mach_msg(
            &req.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT,
            0, sizeof(req), AoeIPCPort, 500, MACH_PORT_NULL);
        if (mr == MACH_RCV_TIMED_OUT) continue;
        if (mr != MACH_MSG_SUCCESS) break;

        if (req.op == 100001 || req.op == 12) {
            // GetVersion: 32-byte reply with protocol version 104 (0x68) at +0x1c.
            struct {
                mach_msg_header_t header;
                uint32_t op;
                uint32_t version;
            } rep;
            memset(&rep, 0, sizeof(rep));
            rep.op = req.op;
            rep.version = 104;
            AoeSendIPCReply(&req.header, &rep, sizeof(rep));
        } else if (req.op == 100000) {
            // Shutdown request (send-only; never reply or exit our in-process loop).
        } else if (req.op == 7) {
            // Stats query: 36-byte reply with semaphore/shmem counts.
            struct {
                mach_msg_header_t header;
                uint32_t op;
                uint32_t semCount;
                uint32_t shmCount;
            } rep;
            memset(&rep, 0, sizeof(rep));
            rep.op = req.op;
            AoeSendIPCReply(&req.header, &rep, sizeof(rep));
        } else if (req.op == 13 && req.header.msgh_size >= 32) {
            // RegisterSteamPath (standalone in-app engine registers itself).
            pthread_mutex_lock(&AoeIPCLock);
            AoeRegPID = req.pid;
            strlcpy(AoeRegPath, req.path, sizeof(AoeRegPath));
            pthread_mutex_unlock(&AoeIPCLock);
            fprintf(stderr, "[AoE2Pad] IPC registered pid=%u path=%s\n", req.pid, AoeRegPath);
        } else if (req.op == 14 && MACH_PORT_VALID(req.header.msgh_remote_port)) {
            // GetSteamPath (libsteam_api asks where steamclient.dylib lives).
            struct {
                mach_msg_header_t header;
                uint32_t op;
                uint32_t pid;
                char path[512];
            } rep;
            memset(&rep, 0, sizeof(rep));
            rep.op = req.op;
            if (getenv("AOE2PAD_RELAY_HOST")) {
                uint32_t hpid = 0;
                char hpath[512] = {0};
                if (AoeFetchRelayedPath(&hpid, hpath) == 0) {
                    rep.pid = hpid;
                    strlcpy(rep.path, hpath, sizeof(rep.path));
                    atomic_store(&AoeRelayHostPID, hpid);
                    pthread_mutex_lock(&AoeIPCLock);
                    AoeRegPID = hpid;
                    strlcpy(AoeRegPath, hpath, sizeof(AoeRegPath));
                    pthread_mutex_unlock(&AoeIPCLock);
                }
            } else {
                pthread_mutex_lock(&AoeIPCLock);
                if (AoeRegPID > 0 && AoeRegPath[0]) {
                    rep.pid = AoeRegPID;
                    strlcpy(rep.path, AoeRegPath, sizeof(rep.path));
                }
                pthread_mutex_unlock(&AoeIPCLock);
            }
            AoeSendIPCReply(&req.header, &rep, sizeof(rep));
        } else if (req.op >= 1 && req.op <= 11) {
            // Async semaphore/shmem registration, claim, & release notifications (send-only, no reply!).
        }
    }
    return NULL;
}

__attribute__((visibility("default")))
int AoeStartLocalSteamIPC(void) {
    if (MACH_PORT_VALID(AoeIPCPort)) return 0;
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &port);
    if (kr != KERN_SUCCESS) return -1;
    kr = mach_port_insert_right(mach_task_self(), port, port, MACH_MSG_TYPE_MAKE_SEND);
    if (kr != KERN_SUCCESS) { mach_port_destruct(mach_task_self(), port, 0, 0); return -1; }
    AoeIPCPort = port;
    atomic_store(&AoeIPCServerRunning, 1);
    pthread_t th;
    pthread_create(&th, NULL, AoeIPCServerLoop, NULL);
    pthread_detach(th);
    return 0;
}

__attribute__((visibility("default")))
void AoeStopLocalSteamIPC(void) {
    atomic_store(&AoeIPCServerRunning, 0);
}

kern_return_t bootstrap_check_in(mach_port_t bp, const char *name, mach_port_t *service) {
    if (name && strcmp(name, "com.valvesoftware.steam.ipctool") == 0 && service) {
        if (AoeStartLocalSteamIPC() != 0) return KERN_FAILURE;
        *service = AoeIPCPort;
        return KERN_SUCCESS;
    }
    kern_return_t (*real)(mach_port_t, const char *, mach_port_t *) = dlsym(RTLD_NEXT, "bootstrap_check_in");
    return real ? real(bp, name, service) : KERN_NOT_SUPPORTED;
}

kern_return_t bootstrap_look_up(mach_port_t bp, const char *name, mach_port_t *service) {
    if (name && strcmp(name, "com.valvesoftware.steam.ipctool") == 0 && service) {
        if (!MACH_PORT_VALID(AoeIPCPort)) AoeStartLocalSteamIPC();
        if (!MACH_PORT_VALID(AoeIPCPort)) return KERN_FAILURE;
        kern_return_t kr = mach_port_mod_refs(mach_task_self(), AoeIPCPort, MACH_PORT_RIGHT_SEND, 1);
        if (kr != KERN_SUCCESS) return kr;
        *service = AoeIPCPort;
        return KERN_SUCCESS;
    }
    kern_return_t (*real)(mach_port_t, const char *, mach_port_t *) = dlsym(RTLD_NEXT, "bootstrap_look_up");
    return real ? real(bp, name, service) : KERN_NOT_SUPPORTED;
}

// --- 4. Relay Socket & PID Redirection (active ONLY in Stock Mac Relay Mode) ---

static pthread_once_t AoeRelayPIDOnce = PTHREAD_ONCE_INIT;
static pid_t AoeRelaySessionPID;

static void AoeFetchRelaySessionPID(void) {
    const char *hosts = getenv("AOE2PAD_RELAY_HOST");
    const char *portStr = getenv("AOE2PAD_RELAY_PORT");
    if (!hosts || !portStr) return;
    int fd = AoeRelayConnect(hosts, atoi(portStr), 'I');
    if (fd < 0) return;
    char buf[64] = {0};
    ssize_t n = read(fd, buf, sizeof(buf) - 1);
    close(fd);
    if (n > 4 && strncmp(buf, "PID ", 4) == 0) AoeRelaySessionPID = (pid_t)atoi(buf + 4);
}

static pid_t AoeActiveRelayPID(void) {
    if (!getenv("AOE2PAD_RELAY_HOST")) return 0;
    pthread_once(&AoeRelayPIDOnce, AoeFetchRelaySessionPID);
    return AoeRelaySessionPID > 1 ? AoeRelaySessionPID : 0;
}

pid_t getpid(void) {
    static pid_t (*real)(void);
    if (!real) real = (pid_t (*)(void))dlsym(RTLD_NEXT, "getpid");
    pid_t relay = AoeActiveRelayPID();
    return relay ? relay : (real ? real() : -1);
}

int kill(pid_t pid, int sig) {
    pid_t relay = AoeActiveRelayPID();
    int (*realKill)(pid_t, int) = dlsym(RTLD_NEXT, "kill");
    if (relay && pid == relay) {
        pid_t (*realPID)(void) = (pid_t (*)(void))dlsym(RTLD_NEXT, "getpid");
        return (realPID && realKill) ? realKill(realPID(), sig) : (errno = ENOSYS, -1);
    }
    uint32_t steamHost = atomic_load(&AoeRelayHostPID);
    if (sig == 0 && steamHost > 0 && (uint32_t)pid == steamHost && getenv("AOE2PAD_RELAY_HOST")) {
        uint32_t cur = 0; char p[512] = {0};
        if (AoeFetchRelayedPath(&cur, p) == 0 && cur == steamHost) return 0;
        errno = ESRCH;
        return -1;
    }
    return realKill ? realKill(pid, sig) : (errno = ENOSYS, -1);
}

void *dlopen(const char *path, int mode) {
    void *(*real)(const char *, int) = dlsym(RTLD_NEXT, "dlopen");
    if (!real) return NULL;
    if (path && strstr(path, "steamclient.dylib") && getenv("AOE2PAD_RELAY_HOST")) {
        char exe[PATH_MAX] = {0};
        uint32_t sz = sizeof(exe);
        if (_NSGetExecutablePath(exe, &sz) == 0) {
            char *slash = strrchr(exe, '/');
            if (slash && (size_t)(slash - exe) + 32 < sizeof(exe)) {
                strcpy(slash, "/Frameworks/steamclient.dylib");
                void *local = real(exe, mode);
                if (local) return local;
            }
        }
    }
    return real(path, mode);
}

static int AoeIsRelayedFD(int fd) {
    const char *portStr = getenv("AOE2PAD_RELAY_PORT");
    if (!portStr || !getenv("AOE2PAD_RELAY_HOST")) return 0;
    int (*real)(int, struct sockaddr *, socklen_t *) = dlsym(RTLD_NEXT, "getpeername");
    struct sockaddr_storage ss; socklen_t len = sizeof(ss);
    if (!real || real(fd, (struct sockaddr *)&ss, &len) != 0) return 0;
    int port = (ss.ss_family == AF_INET) ? ntohs(((struct sockaddr_in *)&ss)->sin_port) :
               (ss.ss_family == AF_INET6) ? ntohs(((struct sockaddr_in6 *)&ss)->sin6_port) : 0;
    return port && port == atoi(portStr);
}

static int AoeWriteLoopback(struct sockaddr *addr, socklen_t *len, int port) {
    if (!addr || !len) { errno = EFAULT; return -1; }
    struct sockaddr_in lo = {
        .sin_len = sizeof(lo), .sin_family = AF_INET,
        .sin_port = htons((uint16_t)port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    socklen_t cp = *len < sizeof(lo) ? *len : sizeof(lo);
    memcpy(addr, &lo, cp);
    *len = sizeof(lo);
    return 0;
}

int getpeername(int fd, struct sockaddr *addr, socklen_t *len) {
    int (*real)(int, struct sockaddr *, socklen_t *) = dlsym(RTLD_NEXT, "getpeername");
    if (AoeIsRelayedFD(fd)) return AoeWriteLoopback(addr, len, 57343);
    return real ? real(fd, addr, len) : (errno = ENOSYS, -1);
}

int getsockname(int fd, struct sockaddr *addr, socklen_t *len) {
    int (*real)(int, struct sockaddr *, socklen_t *) = dlsym(RTLD_NEXT, "getsockname");
    if (!real) { errno = ENOSYS; return -1; }
    if (!AoeIsRelayedFD(fd)) return real(fd, addr, len);
    struct sockaddr_storage ss; socklen_t sz = sizeof(ss);
    if (real(fd, (struct sockaddr *)&ss, &sz) != 0) return -1;
    int port = (ss.ss_family == AF_INET) ? ntohs(((struct sockaddr_in *)&ss)->sin_port)
                                         : ntohs(((struct sockaddr_in6 *)&ss)->sin6_port);
    return AoeWriteLoopback(addr, len, port);
}

// Fast-fail Valve's plain-HTTP captive-portal probe (steamconnecttest.com -> 92.226.1.x:80)
// without interposing getaddrinfo, so networks that drop port 80 don't stall Steam for 112s.
int connect(int fd, const struct sockaddr *addr, socklen_t len) {
    static int (*real)(int, const struct sockaddr *, socklen_t);
    if (!real) real = dlsym(RTLD_NEXT, "connect");
    if (!real) { errno = ENOSYS; return -1; }
    if (addr && addr->sa_family == AF_INET && len >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
        uint32_t hostIP = ntohl(in->sin_addr.s_addr);
        if (ntohs(in->sin_port) == 80 && (hostIP >> 8) == 0x5CE201) { // 92.226.1.0/24:80
            errno = ECONNREFUSED;
            return -1;
        }
    }
    const char *hosts = getenv("AOE2PAD_RELAY_HOST");
    const char *portStr = getenv("AOE2PAD_RELAY_PORT");
    if (hosts && portStr && addr && addr->sa_family == AF_INET && len >= sizeof(struct sockaddr_in)) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
        if (in->sin_addr.s_addr == htonl(INADDR_LOOPBACK) && ntohs(in->sin_port) == 57343) {
            int flags = fcntl(fd, F_GETFL);
            int tun = AoeRelayConnect(hosts, atoi(portStr), 'S');
            if (tun < 0) return -1;
            if (flags >= 0) fcntl(tun, F_SETFL, flags);
            int ok = dup2(tun, fd);
            int saved = errno;
            close(tun);
            errno = saved;
            return ok < 0 ? -1 : 0;
        }
    }
    return real(fd, addr, len);
}

// --- 5. Crash/Process Hygiene ---

FILE *popen(const char *cmd, const char *type) {
    (void)cmd; (void)type;
    errno = EPERM;
    return NULL;
}

void AoeSyslogExt(int pri, const char *fmt, ...) __asm__("_syslog$DARWIN_EXTSN");
void AoeSyslogExt(int pri, const char *fmt, ...) {
    int saved = errno;
    va_list ap;
    va_start(ap, fmt);
    vsyslog(pri, fmt, ap);
    va_end(ap);
    errno = saved;
}
