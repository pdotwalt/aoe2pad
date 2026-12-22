// CoreAudio & AudioUnit shims for iPadOS:
// 1. Maps macOS default output ('def ') -> iOS RemoteIO + AVAudioSession Playback.
// 2. Intercepts macOS AudioObject* HAL queries locally so iPadOS never starts
//    BTAudioHALPlugin (which otherwise leaks ~20,000 Swift strings/sec on iPad!).
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudioTypes.h>
#if __has_include(<CoreAudio/AudioHardwareBase.h>)
#import <CoreAudio/AudioHardwareBase.h>
#else
typedef UInt32 AudioObjectID;
typedef UInt32 AudioObjectPropertySelector;
typedef UInt32 AudioObjectPropertyScope;
typedef UInt32 AudioObjectPropertyElement;
typedef struct AudioObjectPropertyAddress {
    AudioObjectPropertySelector mSelector;
    AudioObjectPropertyScope mScope;
    AudioObjectPropertyElement mElement;
} AudioObjectPropertyAddress;
enum {
    kAudioObjectUnknown = 0,
    kAudioHardwareBadPropertySizeError = 'size',
    kAudioHardwareIllegalOperationError = 'nope',
    kAudioHardwareUnknownPropertyError = 'who?',
    kAudioDevicePropertyDeviceUID = 'uid ',
    kAudioObjectPropertyName = 'lnam',
    kAudioDevicePropertyPreferredChannelsForStereo = 'dch2',
    kAudioDevicePropertyPreferredChannelLayout = 'srnd',
};
#endif
#include <math.h>
#include "AoeCompat.h"

// --- 1. AudioComponentFindNext ('def ' -> RemoteIO) ---

static AudioComponent AoeFindAudioComponent(AudioComponent previous,
                                            const AudioComponentDescription *desc) {
    AudioComponent res = AudioComponentFindNext(previous, desc);
    if (res || previous || !desc ||
        desc->componentType != kAudioUnitType_Output ||
        desc->componentSubType != 0x64656620 || // macOS 'def '
        desc->componentManufacturer != kAudioUnitManufacturer_Apple) {
        return res;
    }
    @autoreleasepool {
        AVAudioSession *session = AVAudioSession.sharedInstance;
        NSError *err = nil;
        if (![session setCategory:AVAudioSessionCategoryPlayback
                      withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&err] ||
            ![session setActive:YES error:&err]) {
            AOE_LOG("AVAudioSession activation failed: %s", err.localizedDescription.UTF8String);
            return NULL;
        }
        AudioComponentDescription mobile = *desc;
        mobile.componentSubType = kAudioUnitSubType_RemoteIO;
        res = AudioComponentFindNext(NULL, &mobile);
        AOE_LOG("Audio output bound to RemoteIO (%.0f Hz)", session.sampleRate);
    }
    return res;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } AoeAudioComponentInterpose[] = {
    {(const void *)AoeFindAudioComponent, (const void *)AudioComponentFindNext},
};

// --- 2. Local CoreAudio HAL Responder (prevents BTAudioHALPlugin leak) ---

typedef OSStatus (*AoeAudioListenerProc)(AudioObjectID, UInt32, const AudioObjectPropertyAddress *, void *);
extern OSStatus AudioObjectGetPropertyData(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *, void *);
extern OSStatus AudioObjectGetPropertyDataSize(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
extern OSStatus AudioObjectSetPropertyData(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
extern Boolean AudioObjectHasProperty(AudioObjectID, const AudioObjectPropertyAddress *);
extern OSStatus AudioObjectAddPropertyListener(AudioObjectID, const AudioObjectPropertyAddress *, AoeAudioListenerProc, void *);
extern OSStatus AudioObjectRemovePropertyListener(AudioObjectID, const AudioObjectPropertyAddress *, AoeAudioListenerProc, void *);

enum {
    kAoeLocalOutputDevice = 2,
    kAoeAudioSystemObject = 1,
    kAoePropDevices = 'dev#',
    kAoePropDefaultInput = 'dIn ',
    kAoePropDefaultOutput = 'dOut',
    kAoePropDefaultSysOutput = 'sOut',
    kAoePropStreamFormat = 'sfmt',
    kAoePropBufferFrameRange = 'fsz#',
    kAoePropStreamConfig = 'slay',
};

static void AoeRouteFormat(double *rate, UInt32 *channels, UInt32 *frames) {
    AVAudioSession *s = AVAudioSession.sharedInstance;
    *rate = s.sampleRate > 0 ? s.sampleRate : 48000.0;
    *channels = s.outputNumberOfChannels > 0 ? (UInt32)s.outputNumberOfChannels : 2;
    if (*channels > 2) *channels = 2;
    double dur = s.IOBufferDuration > 0 ? s.IOBufferDuration : 0.01;
    *frames = (UInt32)lround(dur * (*rate));
}

#define AOE_HAL_ANSWER(type, val) do { \
    if (data) { \
        if (*size < sizeof(type)) return kAudioHardwareBadPropertySizeError; \
        *(type *)data = (val); \
    } \
    *size = sizeof(type); \
    return noErr; \
} while (0)

static OSStatus AoeLocalAudioGet(AudioObjectID obj, const AudioObjectPropertyAddress *addr, UInt32 *size, void *data) {
    if (!addr || !size) return kAudioHardwareIllegalOperationError;
    UInt32 sel = addr->mSelector;
    if (obj == kAoeAudioSystemObject) {
        if (sel == kAoePropDefaultOutput || sel == kAoePropDefaultSysOutput || sel == kAoePropDevices) {
            AOE_HAL_ANSWER(AudioObjectID, kAoeLocalOutputDevice);
        }
        if (sel == kAoePropDefaultInput) {
            AOE_HAL_ANSWER(AudioObjectID, kAudioObjectUnknown);
        }
    }
    if (obj == kAoeLocalOutputDevice) {
        if (sel == kAudioDevicePropertyDeviceUID || sel == kAudioObjectPropertyName) {
            AOE_HAL_ANSWER(CFStringRef, CFSTR("AoE2PadRemoteIO"));
        }
        double rate; UInt32 ch, frames;
        AoeRouteFormat(&rate, &ch, &frames);
        if (sel == kAoePropStreamFormat) {
            AudioStreamBasicDescription f = {0};
            f.mSampleRate = rate;
            f.mFormatID = kAudioFormatLinearPCM;
            f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
            f.mChannelsPerFrame = ch;
            f.mBitsPerChannel = 32;
            f.mFramesPerPacket = 1;
            f.mBytesPerFrame = f.mBytesPerPacket = 4 * ch;
            AOE_HAL_ANSWER(AudioStreamBasicDescription, f);
        }
        if (sel == kAoePropBufferFrameRange) {
            AOE_HAL_ANSWER(AudioValueRange, ((AudioValueRange){frames, frames}));
        }
        if (sel == kAudioDevicePropertyPreferredChannelsForStereo) {
            if (data) {
                if (*size < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                ((UInt32 *)data)[0] = 1;
                ((UInt32 *)data)[1] = ch > 1 ? 2 : 1;
            }
            *size = 2 * sizeof(UInt32);
            return noErr;
        }
        if (sel == kAudioDevicePropertyPreferredChannelLayout) {
            AudioChannelLayout layout = {0};
            layout.mChannelLayoutTag = ch > 1 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_Mono;
            AOE_HAL_ANSWER(AudioChannelLayout, layout);
        }
        if (sel == kAoePropStreamConfig) {
            AudioBufferList list = {0};
            list.mNumberBuffers = 1;
            list.mBuffers[0].mNumberChannels = ch;
            AOE_HAL_ANSWER(AudioBufferList, list);
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus AoeGetData(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 q, const void *qd, UInt32 *sz, void *d) {
    (void)q; (void)qd; return AoeLocalAudioGet(o, a, sz, d);
}
static OSStatus AoeGetSize(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 q, const void *qd, UInt32 *sz) {
    (void)q; (void)qd; return AoeLocalAudioGet(o, a, sz, NULL);
}
static OSStatus AoeSetData(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 q, const void *qd, UInt32 sz, const void *d) {
    (void)o; (void)a; (void)q; (void)qd; (void)sz; (void)d; return kAudioHardwareIllegalOperationError;
}
static Boolean AoeHasProp(AudioObjectID o, const AudioObjectPropertyAddress *a) {
    UInt32 sz = 0; return AoeLocalAudioGet(o, a, &sz, NULL) == noErr;
}
static OSStatus AoeAddListener(AudioObjectID o, const AudioObjectPropertyAddress *a, AoeAudioListenerProc p, void *ctx) {
    (void)o; (void)a; (void)p; (void)ctx; return noErr;
}
static OSStatus AoeRemListener(AudioObjectID o, const AudioObjectPropertyAddress *a, AoeAudioListenerProc p, void *ctx) {
    (void)o; (void)a; (void)p; (void)ctx; return noErr;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } AoeAudioHALInterpose[] = {
    {(const void *)AoeGetData, (const void *)AudioObjectGetPropertyData},
    {(const void *)AoeGetSize, (const void *)AudioObjectGetPropertyDataSize},
    {(const void *)AoeSetData, (const void *)AudioObjectSetPropertyData},
    {(const void *)AoeHasProp, (const void *)AudioObjectHasProperty},
    {(const void *)AoeAddListener, (const void *)AudioObjectAddPropertyListener},
    {(const void *)AoeRemListener, (const void *)AudioObjectRemovePropertyListener},
};
