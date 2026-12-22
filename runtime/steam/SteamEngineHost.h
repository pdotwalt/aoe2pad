#pragma once
#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>

typedef kern_return_t (*AoeBootstrapLookUpFn)(mach_port_t, const char *, mach_port_t *);

bool AoeSteamEngineStart(void *steamClientHandle, char *errBuf, unsigned long errSize);
void AoeSteamEngineSetLoginToken(const char *token, const char *accountName);
int AoeSteamEngineLogOn(uint64_t steamID);
int AoeSteamEngineLogOnOffline(void);
void AoeSteamEngineLogOff(void);
void AoeSteamEngineShutdown(void);

bool AoeSteamEngineLoggedOn(void);
bool AoeSteamEngineConnected(void);
int AoeSteamEngineLogonState(void);
uint64_t AoeSteamEngineSteamID(void);
bool AoeSteamEngineOwnsApp(uint32_t appID);
int AoeSteamEngineCanLogOnOffline(void);

kern_return_t AoeSteamEngineRegisterIPC(const char *clientPath, AoeBootstrapLookUpFn lookUp);
