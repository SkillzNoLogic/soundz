// Soundz Mic: a virtual microphone (AudioServerPlugIn).
//
// Two devices share one clock and one ring buffer:
//   "Soundz Mic"       input only, visible: what Zoom, Discord etc. record from.
//   "Soundz Mic Feed"  output only, hidden: where Soundz plays the changed voice.
// Whatever is written to the feed for sample time T is what the mic returns for sample time T.
#include <CoreAudio/AudioServerPlugIn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>

enum { kMic = 2, kFeed = 3, kMicStream = 4, kFeedStream = 5 };
enum { kRing = 65536, kPeriod = 16384 };
#define kRate 48000.0

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static atomic_uint gRefs = 1;
static UInt32 gRunning[2];                  // clients per device: [mic, feed]
static _Atomic UInt64 gAnchor;
static Float64 gTicksPerFrame;
static float gRing[kRing];
static _Atomic SInt64 gEnd;                 // sample time just past the newest audio written

static AudioServerPlugInDriverInterface gInterface;
static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriver = &gInterfacePtr;

// MARK: COM plumbing

static HRESULT QueryInterface(void *self, REFIID iid, LPVOID *out) {
    CFUUIDRef want = CFUUIDCreateFromUUIDBytes(NULL, iid);
    Boolean ok = CFEqual(want, IUnknownUUID) || CFEqual(want, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(want);
    if (!ok) { *out = NULL; return E_NOINTERFACE; }
    atomic_fetch_add(&gRefs, 1);
    *out = gDriver;
    return S_OK;
}
static ULONG AddRef(void *self) { return atomic_fetch_add(&gRefs, 1) + 1; }
static ULONG Release(void *self) { return atomic_fetch_sub(&gRefs, 1) - 1; }

__attribute__((visibility("default"))) void *SoundzMicFactory(CFAllocatorRef a, CFUUIDRef type) {
    return CFEqual(type, kAudioServerPlugInTypeUUID) ? gDriver : NULL;
}

static OSStatus Initialize(AudioServerPlugInDriverRef d, AudioServerPlugInHostRef host) {
    mach_timebase_info_data_t t;
    mach_timebase_info(&t);
    gTicksPerFrame = 1e9 * t.denom / t.numer / kRate;
    atomic_store(&gAnchor, mach_absolute_time());
    return 0;
}
static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef x, const AudioServerPlugInClientInfo *c, AudioObjectID *o) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID o) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus ClientChange(AudioServerPlugInDriverRef d, AudioObjectID o, const AudioServerPlugInClientInfo *c) { return 0; }
static OSStatus ConfigChange(AudioServerPlugInDriverRef d, AudioObjectID o, UInt64 a, void *i) { return 0; }

// MARK: Properties

static AudioStreamBasicDescription Format(void) {
    return (AudioStreamBasicDescription){ kRate, kAudioFormatLinearPCM,
        kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked, 4, 1, 4, 1, 32, 0 };
}

// Every property in one place. With out == NULL only the size is reported.
// Returns bytes that fit in `room`, as the API allows shortened arrays.
static OSStatus Property(AudioObjectID o, const AudioObjectPropertyAddress *a, UInt32 qSize, const void *q,
                         UInt32 room, UInt32 *size, void *out) {
#define PUT(type, ...) do { type v[] = { __VA_ARGS__ }; UInt32 n = sizeof v; \
        if (out) { if (n > room) { if (sizeof(type) > room) return kAudioHardwareBadPropertySizeError; n = room / sizeof(type) * sizeof(type); } memcpy(out, v, n); } \
        *size = n; return 0; } while (0)
#define NONE do { *size = 0; return 0; } while (0)
#define STR(s) PUT(CFStringRef, out ? CFRetain(CFSTR(s)) : NULL)

    const Boolean isDevice = o == kMic || o == kFeed, isStream = o == kMicStream || o == kFeedStream;
    const Boolean mic = o == kMic || o == kMicStream;
    if (o != kAudioObjectPlugInObject && !isDevice && !isStream) return kAudioHardwareBadObjectError;

    switch (a->mSelector) {
    case kAudioObjectPropertyBaseClass: PUT(AudioClassID, kAudioObjectClassID);
    case kAudioObjectPropertyClass:
        PUT(AudioClassID, isDevice ? kAudioDeviceClassID : isStream ? kAudioStreamClassID : kAudioPlugInClassID);
    case kAudioObjectPropertyOwner:
        PUT(AudioObjectID, isDevice ? kAudioObjectPlugInObject : isStream ? (mic ? kMic : kFeed) : kAudioObjectUnknown);
    case kAudioObjectPropertyManufacturer: if (isStream) break; STR("Soundz");
    }

    if (o == kAudioObjectPlugInObject) switch (a->mSelector) {
    case kAudioObjectPropertyOwnedObjects:
    case kAudioPlugInPropertyDeviceList: PUT(AudioObjectID, kMic, kFeed);
    case kAudioPlugInPropertyBoxList: NONE;
    case kAudioPlugInPropertyTranslateUIDToBox: PUT(AudioObjectID, kAudioObjectUnknown);
    case kAudioPlugInPropertyTranslateUIDToDevice: {
        AudioObjectID found = kAudioObjectUnknown;
        if (out) {
            if (qSize != sizeof(CFStringRef) || !q) return kAudioHardwareBadPropertySizeError;
            CFStringRef uid = *(const CFStringRef *)q;
            if (uid && CFEqual(uid, CFSTR("SoundzMic"))) found = kMic;
            else if (uid && CFEqual(uid, CFSTR("SoundzMicFeed"))) found = kFeed;
        }
        PUT(AudioObjectID, found);
    }
    case kAudioPlugInPropertyResourceBundle: STR("");
    }

    if (isDevice) {
        const Boolean scoped = a->mScope == kAudioObjectPropertyScopeGlobal
            || a->mScope == (mic ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput);
        switch (a->mSelector) {
        case kAudioObjectPropertyName: if (mic) STR("Soundz Mic"); else STR("Soundz Mic Feed");
        case kAudioDevicePropertyDeviceUID: if (mic) STR("SoundzMic"); else STR("SoundzMicFeed");
        case kAudioDevicePropertyModelUID: STR("SoundzMicModel");
        case kAudioDevicePropertyTransportType: PUT(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: PUT(AudioObjectID, o);
        case kAudioDevicePropertyClockDomain: PUT(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: PUT(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunning: {
            pthread_mutex_lock(&gLock);
            UInt32 on = gRunning[!mic] > 0;
            pthread_mutex_unlock(&gLock);
            PUT(UInt32, on);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: PUT(UInt32, mic && scoped);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: PUT(UInt32, 0);
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertySafetyOffset: PUT(UInt32, 0);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams: if (!scoped) NONE; PUT(AudioObjectID, mic ? kMicStream : kFeedStream);
        case kAudioObjectPropertyControlList: NONE;
        case kAudioDevicePropertyNominalSampleRate: PUT(Float64, kRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: PUT(AudioValueRange, { kRate, kRate });
        case kAudioDevicePropertyIsHidden: PUT(UInt32, !mic);
        case kAudioDevicePropertyZeroTimeStampPeriod: PUT(UInt32, kPeriod);
        case kAudioDevicePropertyPreferredChannelsForStereo: PUT(UInt32, 1, 1);
        }
    }

    if (isStream) switch (a->mSelector) {
    case kAudioObjectPropertyOwnedObjects: NONE;
    case kAudioStreamPropertyIsActive: PUT(UInt32, 1);
    case kAudioStreamPropertyDirection: PUT(UInt32, mic);           // 1 = input
    case kAudioStreamPropertyTerminalType: PUT(UInt32, mic ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
    case kAudioStreamPropertyStartingChannel: PUT(UInt32, 1);
    case kAudioStreamPropertyLatency: PUT(UInt32, 0);
    case kAudioStreamPropertyVirtualFormat:
    case kAudioStreamPropertyPhysicalFormat: PUT(AudioStreamBasicDescription, Format());
    case kAudioStreamPropertyAvailableVirtualFormats:
    case kAudioStreamPropertyAvailablePhysicalFormats: PUT(AudioStreamRangedDescription, { Format(), { kRate, kRate } });
    }
    return kAudioHardwareUnknownPropertyError;
}

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a) {
    UInt32 size;
    return Property(o, a, 0, NULL, 0, &size, NULL) == 0;
}
static OSStatus IsSettable(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a, Boolean *out) {
    if (!HasProperty(d, o, p, a)) return kAudioHardwareUnknownPropertyError;
    *out = a->mSelector == kAudioDevicePropertyNominalSampleRate || a->mSelector == kAudioStreamPropertyVirtualFormat
        || a->mSelector == kAudioStreamPropertyPhysicalFormat;
    return 0;
}
static OSStatus GetSize(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 *out) {
    return Property(o, a, qs, q, 0, out, NULL);
}
static OSStatus GetData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 room, UInt32 *size, void *out) {
    return Property(o, a, qs, q, room, size, out);
}
// There is only one format, so "setting" succeeds only for the current value.
static OSStatus SetData(AudioServerPlugInDriverRef d, AudioObjectID o, pid_t p, const AudioObjectPropertyAddress *a, UInt32 qs, const void *q, UInt32 size, const void *in) {
    Boolean can = false;
    OSStatus s = IsSettable(d, o, p, a, &can);
    if (s) return s;
    if (!can) return kAudioHardwareUnsupportedOperationError;
    if (a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (size != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        return *(const Float64 *)in == kRate ? 0 : kAudioHardwareIllegalOperationError;
    }
    if (size != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
    const AudioStreamBasicDescription *f = in, mine = Format();
    return f->mSampleRate == kRate && f->mFormatID == mine.mFormatID && f->mChannelsPerFrame == 1 && f->mBitsPerChannel == 32
        ? 0 : kAudioDeviceUnsupportedFormatError;
}

// MARK: IO

static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    if (o != kMic && o != kFeed) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    if (gRunning[0] + gRunning[1] == 0) {   // nobody is using either device: restart the shared clock
        atomic_store(&gEnd, 0);
        atomic_store(&gAnchor, mach_absolute_time());
    }
    gRunning[o == kFeed]++;
    pthread_mutex_unlock(&gLock);
    return 0;
}
static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client) {
    if (o != kMic && o != kFeed) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&gLock);
    if (gRunning[o == kFeed]) gRunning[o == kFeed]--;
    pthread_mutex_unlock(&gLock);
    return 0;
}
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client, Float64 *sample, UInt64 *host, UInt64 *seed) {
    const UInt64 anchor = atomic_load(&gAnchor);
    const Float64 ticks = gTicksPerFrame * kPeriod;
    const Float64 periods = floor((Float64)(mach_absolute_time() - anchor) / ticks);
    *sample = periods * kPeriod;
    *host = anchor + (UInt64)(periods * ticks);
    *seed = 1;
    return 0;
}
static OSStatus WillDo(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace) {
    *will = (o == kMic && op == kAudioServerPlugInIOOperationReadInput) || (o == kFeed && op == kAudioServerPlugInIOOperationWriteMix);
    *inPlace = true;
    return 0;
}
static OSStatus BeginEnd(AudioServerPlugInDriverRef d, AudioObjectID o, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *c) { return 0; }

static OSStatus DoIO(AudioServerPlugInDriverRef d, AudioObjectID o, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames,
                     const AudioServerPlugInIOCycleInfo *c, void *main, void *secondary) {
    float *buffer = main;
    if (op == kAudioServerPlugInIOOperationWriteMix && o == kFeed) {
        const SInt64 start = (SInt64)c->mOutputTime.mSampleTime;
        SInt64 gap = atomic_load(&gEnd);
        if (gap < start - kRing) gap = start - kRing;
        for (; gap < start; gap++) gRing[gap & (kRing - 1)] = 0;       // never replay old audio after a pause
        for (UInt32 i = 0; i < frames; i++) gRing[(start + i) & (kRing - 1)] = buffer[i];
        atomic_store(&gEnd, start + frames);
    } else if (op == kAudioServerPlugInIOOperationReadInput && o == kMic) {
        const SInt64 start = (SInt64)c->mInputTime.mSampleTime, end = atomic_load(&gEnd);
        for (UInt32 i = 0; i < frames; i++) {
            const SInt64 t = start + i;
            buffer[i] = t >= 0 && t < end && t >= end - kRing ? gRing[t & (kRing - 1)] : 0;
        }
    }
    return 0;
}

static AudioServerPlugInDriverInterface gInterface = {
    NULL, QueryInterface, AddRef, Release, Initialize, CreateDevice, DestroyDevice, ClientChange, ClientChange,
    ConfigChange, ConfigChange, HasProperty, IsSettable, GetSize, GetData, SetData, StartIO, StopIO,
    GetZeroTimeStamp, WillDo, BeginEnd, DoIO, BeginEnd,
};
