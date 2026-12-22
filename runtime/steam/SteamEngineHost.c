// In-process host for Valve's native arm64 steamclient.dylib.
// Dynamically resolves IClientUserMap vtable slots by inspecting each proxy
// method's arm64 `adrp x4 / add x4, x4, #off` name string — resilient across
// Steam client updates with zero hardcoded vtable indices.
#include "SteamEngineHost.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

typedef int32_t HSteamPipe, HSteamUser;
static void *G_Engine, *G_User;
static HSteamPipe G_Pipe;
static HSteamUser G_GlobalUser;
static struct {
    int logOn, logOff, loggedOn, logonState, connected;
    int steamID, setLoginToken, logOnOffline, subscribed, canOffline;
} G_Slot;
static _Atomic bool G_Started, G_PumpStop, G_PumpStopped, G_ShuttingDown;

static void *VSlot(void *obj, int slot) { return (*(void ***)obj)[slot]; }

static const char *RTTIName(void *obj) {
    void **ti = (void **)(*(void ***)obj)[-1];
    return ti ? (const char *)ti[1] : "";
}

static const char *ProxyMethodName(void *fn) {
    const uint32_t *code = (const uint32_t *)fn;
    uintptr_t page = 0;
    for (int i = 0; i < 256; i++) {
        uint32_t insn = code[i];
        if (insn == 0xd65f03c0) return NULL; // ret
        if ((insn & 0x9f00001f) == 0x90000004) { // adrp x4, #imm
            int64_t imm = (int64_t)((((insn >> 5) & 0x7ffff) << 2) | ((insn >> 29) & 3));
            if (imm & (1 << 20)) imm -= 1 << 21;
            page = ((uintptr_t)&code[i] & ~(uintptr_t)0xfff) + (uintptr_t)(imm << 12);
        } else if ((insn & 0xffc003ff) == 0x91000084 && page) { // add x4, x4, #imm
            return (const char *)(page + ((insn >> 10) & 0xfff));
        }
    }
    return NULL;
}

static int FindMethodSlot(const char *name, void *refAddr) {
    Dl_info base;
    if (!dladdr(refAddr, &base)) return -1;
    for (int slot = 0; slot < 450; slot++) {
        Dl_info info;
        void *fn = VSlot(G_User, slot);
        if (!dladdr(fn, &info) || info.dli_fbase != base.dli_fbase) break;
        const char *found = ProxyMethodName(fn);
        if (found && strcmp(found, name) == 0) return slot;
    }
    return -1;
}

static void *FramePump(void *unused) {
    (void)unused;
    while (!atomic_load(&G_PumpStop)) {
        ((void (*)(void *))VSlot(G_Engine, 19))(G_Engine); // RunFrame
        usleep(10000);
    }
    atomic_store(&G_PumpStopped, true);
    return NULL;
}

extern void AoeBootLog(const char *fmt, ...);

bool AoeSteamEngineStart(void *image, char *errBuf, unsigned long errSize) {
    if (G_User) return true;
    void *(*create)(const char *, int *) = (void *(*)(const char *, int *))dlsym(image, "CreateInterface");
    int status = 0;
    AoeBootLog("engine: CreateInterface");
    G_Engine = create ? create("CLIENTENGINE_INTERFACE_VERSION005", &status) : NULL;
    if (!G_Engine || !strstr(RTTIName(G_Engine), "CSteamClient")) {
        snprintf(errBuf, errSize, "CLIENTENGINE_INTERFACE_VERSION005 unavailable");
        return false;
    }
    AoeBootLog("engine: CreateGlobalUser");
    G_GlobalUser = ((HSteamUser (*)(void *, HSteamPipe *))VSlot(G_Engine, 2))(G_Engine, &G_Pipe);
    if (!G_GlobalUser || !G_Pipe) {
        snprintf(errBuf, errSize, "CreateGlobalUser failed");
        return false;
    }
    AoeBootLog("engine: GetIClientUser pipe=%d user=%d", G_Pipe, G_GlobalUser);
    G_User = ((void *(*)(void *, HSteamUser, HSteamPipe))VSlot(G_Engine, 8))(G_Engine, G_GlobalUser, G_Pipe);
    if (!G_User || strcmp(RTTIName(G_User), "14IClientUserMap") != 0) {
        snprintf(errBuf, errSize, "IClientUserMap mismatch (%s)", G_User ? RTTIName(G_User) : "null");
        return false;
    }
    AoeBootLog("engine: FindMethodSlot");

    struct { const char *name; int *slot; } wanted[] = {
        {"LogOn", &G_Slot.logOn},
        {"LogOff", &G_Slot.logOff},
        {"BLoggedOn", &G_Slot.loggedOn},
        {"GetLogonState", &G_Slot.logonState},
        {"BConnected", &G_Slot.connected},
        {"GetSteamID", &G_Slot.steamID},
        {"SetLoginToken", &G_Slot.setLoginToken},
        {"LogOnOffline", &G_Slot.logOnOffline},
        {"BIsSubscribedApp", &G_Slot.subscribed},
        {"CanLogonOffline", &G_Slot.canOffline},
    };
    for (unsigned i = 0; i < sizeof(wanted) / sizeof(*wanted); i++) {
        *wanted[i].slot = FindMethodSlot(wanted[i].name, (void *)create);
        if (*wanted[i].slot < 0) {
            snprintf(errBuf, errSize, "IClientUser::%s not found", wanted[i].name);
            return false;
        }
    }
    atomic_store(&G_PumpStop, false);
    atomic_store(&G_PumpStopped, false);
    atomic_store(&G_ShuttingDown, false);
    atomic_store(&G_Started, true);
    pthread_t th;
    pthread_create(&th, NULL, FramePump, NULL);
    pthread_detach(th);
    return true;
}

void AoeSteamEngineSetLoginToken(const char *token, const char *account) {
    ((void (*)(void *, const char *, const char *))VSlot(G_User, G_Slot.setLoginToken))(G_User, token, account);
}
int AoeSteamEngineLogOn(uint64_t steamID) {
    return ((int (*)(void *, uint64_t))VSlot(G_User, G_Slot.logOn))(G_User, steamID);
}
int AoeSteamEngineLogOnOffline(void) {
    return ((int (*)(void *, bool))VSlot(G_User, G_Slot.logOnOffline))(G_User, true);
}
void AoeSteamEngineLogOff(void) {
    if (G_User && G_Slot.logOff >= 0) ((void (*)(void *))VSlot(G_User, G_Slot.logOff))(G_User);
}

void AoeSteamEngineShutdown(void) {
    if (!atomic_load(&G_Started) || atomic_exchange(&G_ShuttingDown, true)) return;
    AoeSteamEngineLogOff();
    usleep(50000);
    atomic_store(&G_PumpStop, true);
    for (int i = 0; i < 50 && !atomic_load(&G_PumpStopped); i++) usleep(10000);
}

bool AoeSteamEngineLoggedOn(void) { return G_User && ((bool (*)(void *))VSlot(G_User, G_Slot.loggedOn))(G_User); }
bool AoeSteamEngineConnected(void) { return G_User && ((bool (*)(void *))VSlot(G_User, G_Slot.connected))(G_User); }
int AoeSteamEngineLogonState(void) { return G_User ? ((int (*)(void *))VSlot(G_User, G_Slot.logonState))(G_User) : -1; }
uint64_t AoeSteamEngineSteamID(void) { return G_User ? ((uint64_t (*)(void *))VSlot(G_User, G_Slot.steamID))(G_User) : 0; }
bool AoeSteamEngineOwnsApp(uint32_t appID) { return G_User && ((bool (*)(void *, uint32_t))VSlot(G_User, G_Slot.subscribed))(G_User, appID); }
int AoeSteamEngineCanLogOnOffline(void) { return G_User ? ((int (*)(void *))VSlot(G_User, G_Slot.canOffline))(G_User) : -1; }

kern_return_t AoeSteamEngineRegisterIPC(const char *clientPath, AoeBootstrapLookUpFn lookUp) {
    mach_port_t service = MACH_PORT_NULL;
    kern_return_t kr = lookUp(bootstrap_port, "com.valvesoftware.steam.ipctool", &service);
    if (kr != KERN_SUCCESS) return kr;
    struct {
        mach_msg_header_t header;
        uint32_t operation;
        uint32_t pid;
        char path[512];
    } req;
    memset(&req, 0, sizeof(req));
    req.header.msgh_bits = MACH_MSGH_BITS(MACH_MSG_TYPE_COPY_SEND, 0);
    req.header.msgh_size = sizeof(req);
    req.header.msgh_remote_port = service;
    req.header.msgh_id = 104;
    req.operation = 13;
    req.pid = (uint32_t)getpid();
    strlcpy(req.path, clientPath, sizeof(req.path));
    kr = mach_msg(&req.header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, sizeof(req), 0, MACH_PORT_NULL, 2000, MACH_PORT_NULL);
    mach_port_deallocate(mach_task_self(), service);
    return kr;
}
