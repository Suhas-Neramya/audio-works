/*
 * SpatialBridgeDriver.c
 *
 * Spatial Bridge — a Core Audio AudioServerPlugIn (HAL user-space driver) that
 * publishes a single virtual Dolby Atmos 9.1.6 (16-channel) loopback device by
 * default (optionally 2 / 5.1 / 7.1 / 7.1.4 12-channel via SBOutputChannels, or
 * any 1-32 channel layout given as explicit labels via SBChannelLabels).
 *
 * Applications render multichannel PCM into the device's OUTPUT stream. The
 * same audio is made available on the device's INPUT stream so that the
 * Spatial Bridge app can capture it and binauralise it for headphones.
 *
 * Object graph (fixed, never changes at runtime):
 *
 *   kObjectID_PlugIn  (1)  AudioPlugIn
 *   └─ kObjectID_Device (2)  AudioDevice  "Audio Works"
 *      ├─ kObjectID_StreamInput  (3)  input stream, N ch float32 interleaved (default 16)
 *      ├─ kObjectID_StreamOutput (4)  output stream, N ch float32 interleaved (default 16)
 *      ├─ kObjectID_VolumeOutput (5)  output volume control (scalar/dB)
 *      └─ kObjectID_MuteOutput   (6)  output mute control
 *
 * Threading model:
 *   - All mutable configuration state is protected by gState.mutex.
 *   - The IO path (GetZeroTimeStamp / DoIOOperation) takes no locks. It reads
 *     volume/mute through C11 atomics and uses clock parameters that are only
 *     changed while IO is stopped (StartIO or PerformDeviceConfigurationChange).
 *   - Host callbacks (PropertiesChanged, RequestDeviceConfigurationChange,
 *     WriteToStorage) are never invoked while the mutex is held, so a host
 *     that calls back into the driver synchronously cannot deadlock.
 *
 * Original implementation written against Apple's AudioServerPlugIn.h.
 */

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudio/AudioHardware.h>   /* data-source selectors */
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

#pragma mark - Constants

enum {
    kObjectID_PlugIn       = kAudioObjectPlugInObject, /* 1 */
    kObjectID_Device       = 2,
    kObjectID_StreamInput  = 3,
    kObjectID_StreamOutput = 4,
    kObjectID_VolumeOutput = 5,
    kObjectID_MuteOutput   = 6,
};

#define kBundleIdentifier    "dev.spatialbridge.driver"

/* Default identity; each can be overridden by an SB* key in the bundle's Info.plist. */
#define kDefaultDeviceName   "Audio Works"
#define kDefaultManufacturer "Audio Works"
#define kDefaultDeviceUID    "SpatialBridge:Atmos714:0"
#define kDefaultModelUID     "SpatialBridge:Model"
#define kInputStreamName     "Spatial Bridge Loopback"
#define kOutputStreamName    "Spatial Bridge Output"
#define kVolumeControlName   "Volume"
#define kMuteControlName     "Mute"

#define kMaxChannelCount     32u   /* SBChannelLabels limit; sizes the ring and layout buffers */
#define kDefaultChannelCount 16u   /* 9.1.6; used when SBOutputChannels is absent */
#define kBytesPerSample      ((UInt32)sizeof(Float32))

/* ---- Load-time identity (set once in SB_Initialize, read-only afterwards) ----
   Info.plist keys: SBDeviceName, SBManufacturer, SBModelUID, SBDeviceUID,
   SBTransportType (4cc), SBOutputChannels (2/6/8/12/16), SBDataSource (4cc),
   SBDataSourceName, SBTerminalType (4cc), SBIsHidden (bool),
   SBChannelLabels (array of 1-32 AudioChannelLabel integers; overrides SBOutputChannels). */
static CFStringRef gDeviceName     = NULL;
static CFStringRef gManufacturer   = NULL;
static CFStringRef gModelUID       = NULL;
static CFStringRef gDeviceUID      = NULL;
static UInt32      gTransportType  = kAudioDeviceTransportTypeVirtual;
static UInt32      gChannelCount   = kDefaultChannelCount;   /* both streams */
static bool        gHasDataSource  = false;
static UInt32      gDataSourceID   = 0;
static CFStringRef gDataSourceName = NULL;
static UInt32      gOutputTerminalType = kAudioStreamTerminalTypeSpeaker;
static bool        gIsHidden       = false;
static bool        gHasCustomLabels = false;                 /* SBChannelLabels was valid */
/* True for the default identity (no SBOutputChannels, no SBChannelLabels): the device then offers
   both Dolby Atmos 9.1.6 (16 channels) and 7.1.4 (12 channels) stream formats, and gChannelCount
   follows the selected one. It changes only inside a device configuration change (IO stopped). */
static bool        gLayoutSwitchable = false;
static AudioChannelLabel gCustomLabels[kMaxChannelCount];

#define kChannelCount        (gChannelCount)
#define kBytesPerFrame       (kChannelCount * kBytesPerSample)

/* Loopback ring buffer: 65536 frames x up to 32 ch x float32 = 8 MiB, allocated once
   at the maximum channel count (only the first kChannelCount per frame are used). */
#define kRingFrames          65536u
/* Zero-time-stamp period: the length of the device's virtual "hardware" ring.
   Kept at a quarter of the loopback ring (ring is an exact multiple), which is
   ~341 ms at 48 kHz: short enough for fast HAL clock lock, long enough to be
   far larger than any IO buffer. */
#define kZeroTimeStampPeriod 16384u

#define kDefaultSampleRate   48000.0

#define kVolumeMinDB         (-64.0f)
#define kVolumeMaxDB         (0.0f)

static const Float64 kSupportedSampleRates[] = { 44100.0, 48000.0, 88200.0, 96000.0, 176400.0, 192000.0 };
#define kSupportedSampleRateCount ((UInt32)(sizeof(kSupportedSampleRates) / sizeof(kSupportedSampleRates[0])))

/* Physical sample formats (what Audio MIDI Setup lists as bit depth). The virtual format that
   clients and the HAL mixer see is always 32-bit float; the HAL converts to/from the physical
   format, and the loopback ring stays float32 (int16/24 round-trip through it losslessly). */
typedef enum {
    kSampleFormatFloat32 = 0,
    kSampleFormatSInt32  = 1,
    kSampleFormatSInt24  = 2,
    kSampleFormatSInt16  = 3,
    kSampleFormatCount   = 4
} SampleFormat;
static const UInt32 kSampleFormatBits[kSampleFormatCount]  = { 32, 32, 24, 16 };
static const UInt32 kSampleFormatBytes[kSampleFormatCount] = { 4, 4, 3, 2 };
#define kAvailablePhysicalFormatCount (kSupportedSampleRateCount * kSampleFormatCount)
/* Channel counts offered when the layout is switchable (9.1.6 first: the default). */
static const UInt32 kSwitchableChannelCounts[2] = { 16u, 12u };

/* 7.1.4 channel order (explicit descriptions). Smaller channel counts use the
   first N entries: 2 = L R, 6 = 5.1 (L R C LFE Ls Rs), 8 = 7.1 (+ Rls Rrs). */
static const AudioChannelLabel kChannelLabels714[12] = {
    kAudioChannelLabel_Left,
    kAudioChannelLabel_Right,
    kAudioChannelLabel_Center,
    kAudioChannelLabel_LFEScreen,
    kAudioChannelLabel_LeftSurround,
    kAudioChannelLabel_RightSurround,
    kAudioChannelLabel_RearSurroundLeft,
    kAudioChannelLabel_RearSurroundRight,
    kAudioChannelLabel_VerticalHeightLeft,
    kAudioChannelLabel_VerticalHeightRight,
    kAudioChannelLabel_LeftTopRear,
    kAudioChannelLabel_RightTopRear,
};

/* Dolby Atmos 9.1.6 order, as kAudioChannelLayoutTag_Atmos_9_1_6:
   L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr (used for 16 channels). */
static const AudioChannelLabel kChannelLabels916[kMaxChannelCount] = {
    kAudioChannelLabel_Left,
    kAudioChannelLabel_Right,
    kAudioChannelLabel_Center,
    kAudioChannelLabel_LFEScreen,
    kAudioChannelLabel_LeftSurround,
    kAudioChannelLabel_RightSurround,
    kAudioChannelLabel_RearSurroundLeft,
    kAudioChannelLabel_RearSurroundRight,
    kAudioChannelLabel_LeftWide,
    kAudioChannelLabel_RightWide,
    kAudioChannelLabel_VerticalHeightLeft,
    kAudioChannelLabel_VerticalHeightRight,
    kAudioChannelLabel_LeftTopMiddle,
    kAudioChannelLabel_RightTopMiddle,
    kAudioChannelLabel_LeftTopRear,
    kAudioChannelLabel_RightTopRear,
};

/* Label for channel i (0-based) of the current layout. */
static inline AudioChannelLabel ChannelLabelAt(UInt32 i)
{
    if (gHasCustomLabels) return gCustomLabels[i];
    if (kChannelCount == 16u) return kChannelLabels916[i];
    return kChannelLabels714[i];
}

/* Size of an AudioChannelLayout holding N descriptions. */
#define ChannelLayoutSizeFor(n) ((UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + \
                                          (n) * sizeof(AudioChannelDescription)))
#define kMaxChannelLayoutSize ChannelLayoutSizeFor(kMaxChannelCount)
#define kChannelLayoutSize    ChannelLayoutSizeFor(kChannelCount)

/* Storage keys (the host namespaces these per plug-in). */
#define kStorageKeySampleRate CFSTR("SampleRate")
#define kStorageKeyVolume     CFSTR("OutputVolumeScalar")
#define kStorageKeyMute       CFSTR("OutputMute")
#define kStorageKeyFormat     CFSTR("SampleFormat")
#define kStorageKeyChannels   CFSTR("OutputChannels")

#pragma mark - State

typedef struct {
    pthread_mutex_t mutex;

    /* Host */
    AudioServerPlugInHostRef host;

    /* Configuration (mutex) */
    Float64 sampleRate;           /* current nominal sample rate */
    bool    inputStreamActive;
    bool    outputStreamActive;
    UInt32  ioClientCount;        /* number of outstanding StartIO calls */

    /* Clock (written under mutex while IO is stopped; read lock-free on IO thread) */
    Float64 hostTicksPerFrame;
    UInt64  anchorHostTime;

    /* Controls (atomics so the IO thread can read without locking) */
    _Atomic(float) volumeScalar;  /* 0..1 */
    _Atomic(bool)  muted;

    /* Physical sample format (SampleFormat); changed only via a configuration change. */
    _Atomic(UInt32) sampleFormat;

    /* Loopback ring buffer (allocated once at Initialize) */
    Float32* ring;
} DriverState;

static DriverState gState = {
    .mutex              = PTHREAD_MUTEX_INITIALIZER,
    .host               = NULL,
    .sampleRate         = kDefaultSampleRate,
    .inputStreamActive  = true,
    .outputStreamActive = true,
    .ioClientCount      = 0,
    .hostTicksPerFrame  = 0.0,
    .anchorHostTime     = 0,
    .ring               = NULL,
};

static _Atomic(ULONG) gRefCount = 0;

#pragma mark - Forward declarations (interface)

static HRESULT  SB_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    SB_AddRef(void* inDriver);
static ULONG    SB_Release(void* inDriver);
static OSStatus SB_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus SB_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus SB_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus SB_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus SB_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus SB_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus SB_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  SB_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus SB_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus SB_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus SB_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus SB_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus SB_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus SB_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus SB_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus SB_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus SB_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus SB_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus SB_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    SB_QueryInterface,
    SB_AddRef,
    SB_Release,
    SB_Initialize,
    SB_CreateDevice,
    SB_DestroyDevice,
    SB_AddDeviceClient,
    SB_RemoveDeviceClient,
    SB_PerformDeviceConfigurationChange,
    SB_AbortDeviceConfigurationChange,
    SB_HasProperty,
    SB_IsPropertySettable,
    SB_GetPropertyDataSize,
    SB_GetPropertyData,
    SB_SetPropertyData,
    SB_StartIO,
    SB_StopIO,
    SB_GetZeroTimeStamp,
    SB_WillDoIOOperation,
    SB_BeginIOOperation,
    SB_DoIOOperation,
    SB_EndIOOperation,
};
static AudioServerPlugInDriverInterface* gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef        gDriverRef    = &gInterfacePtr;

#pragma mark - Factory

/* Exported; named in Info.plist CFPlugInFactories. */
__attribute__((visibility("default")))
void* SpatialBridge_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

void* SpatialBridge_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)
{
    (void)inAllocator;
    if (inRequestedTypeUUID == NULL) return NULL;
    if (!CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) return NULL;
    atomic_fetch_add(&gRefCount, 1);
    return gDriverRef;
}

#pragma mark - Helpers

static inline bool IsOurDriver(AudioServerPlugInDriverRef inDriver)
{
    return inDriver == gDriverRef;
}

static bool IsSupportedSampleRate(Float64 rate)
{
    for (UInt32 i = 0; i < kSupportedSampleRateCount; i++) {
        if (fabs(kSupportedSampleRates[i] - rate) < 0.5) return true;
    }
    return false;
}

static Float64 CanonicalSampleRate(Float64 rate)
{
    for (UInt32 i = 0; i < kSupportedSampleRateCount; i++) {
        if (fabs(kSupportedSampleRates[i] - rate) < 0.5) return kSupportedSampleRates[i];
    }
    return rate;
}

static Float64 HostTicksPerFrameForRate(Float64 rate)
{
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    /* host ticks per second = 1e9 * denom / numer */
    Float64 ticksPerSecond = 1.0e9 * (Float64)tb.denom / (Float64)tb.numer;
    return ticksPerSecond / rate;
}

static UInt32 CurrentSampleFormat(void)
{
    UInt32 k = atomic_load_explicit(&gState.sampleFormat, memory_order_relaxed);
    return k < kSampleFormatCount ? k : kSampleFormatFloat32;
}

/* True if the device can run with n channels: its current count, or with a switchable layout
   either of 9.1.6 (16) and 7.1.4 (12). */
static bool IsSelectableChannelCount(UInt32 n)
{
    if (n == kChannelCount) return true;
    return gLayoutSwitchable && (n == kSwitchableChannelCounts[0] || n == kSwitchableChannelCounts[1]);
}

static void FillASBDWithChannels(AudioStreamBasicDescription* asbd, Float64 rate, UInt32 fmt, UInt32 channels)
{
    if (fmt >= kSampleFormatCount) fmt = kSampleFormatFloat32;
    UInt32 bytes = kSampleFormatBytes[fmt];
    memset(asbd, 0, sizeof(*asbd));
    asbd->mSampleRate       = rate;
    asbd->mFormatID         = kAudioFormatLinearPCM;
    asbd->mFormatFlags      = (fmt == kSampleFormatFloat32 ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger)
                            | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    asbd->mBytesPerPacket   = channels * bytes;
    asbd->mFramesPerPacket  = 1;
    asbd->mBytesPerFrame    = channels * bytes;
    asbd->mChannelsPerFrame = channels;
    asbd->mBitsPerChannel   = kSampleFormatBits[fmt];
}

static void FillASBDWithFormat(AudioStreamBasicDescription* asbd, Float64 rate, UInt32 fmt)
{
    FillASBDWithChannels(asbd, rate, fmt, kChannelCount);
}

/* Virtual format: always float32. */
static void FillASBD(AudioStreamBasicDescription* asbd, Float64 rate)
{
    FillASBDWithFormat(asbd, rate, kSampleFormatFloat32);
}

/* Returns the SampleFormat an ASBD describes (interleaved, packed, native-endian, a channel
   count we can run with, a supported rate), or -1 if it isn't one we support. */
static int SampleFormatOf(const AudioStreamBasicDescription* f)
{
    if (f->mFormatID != kAudioFormatLinearPCM) return -1;
    if (!(f->mFormatFlags & kAudioFormatFlagIsPacked)) return -1;
    if ((f->mFormatFlags & kAudioFormatFlagIsBigEndian) != (kAudioFormatFlagsNativeEndian & kAudioFormatFlagIsBigEndian)) return -1;
    if (f->mFormatFlags & kAudioFormatFlagIsNonInterleaved) return -1;
    if (!IsSelectableChannelCount(f->mChannelsPerFrame)) return -1;
    if (f->mFramesPerPacket != 1) return -1;
    if (!IsSupportedSampleRate(f->mSampleRate)) return -1;
    bool isFloat = (f->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    bool isSigned = (f->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
    for (UInt32 k = 0; k < kSampleFormatCount; k++) {
        bool wantFloat = (k == kSampleFormatFloat32);
        if (isFloat != wantFloat) continue;
        if (!wantFloat && !isSigned) continue;
        if (f->mBitsPerChannel != kSampleFormatBits[k]) continue;
        UInt32 bpf = f->mChannelsPerFrame * kSampleFormatBytes[k];
        if (f->mBytesPerFrame != bpf || f->mBytesPerPacket != bpf) continue;
        return (int)k;
    }
    return -1;
}

/* Accepts any ASBD that describes the float32 virtual layout at a supported rate. */
static bool IsSupportedFormat(const AudioStreamBasicDescription* f)
{
    return SampleFormatOf(f) == (int)kSampleFormatFloat32;
}

/* Volume taper: amplitude = scalar^2, i.e. dB = 40*log10(scalar), clamped to [-64, 0]. */
static Float32 VolumeScalarToDB(Float32 scalar)
{
    if (!(scalar > 0.0f)) return kVolumeMinDB;  /* also catches NaN */
    if (scalar > 1.0f) scalar = 1.0f;
    Float32 db = 40.0f * log10f(scalar);
    if (db < kVolumeMinDB) db = kVolumeMinDB;
    if (db > kVolumeMaxDB) db = kVolumeMaxDB;
    return db;
}

static Float32 VolumeDBToScalar(Float32 db)
{
    if (isnan(db)) return 0.0f;
    if (db <= kVolumeMinDB) return 0.0f;
    if (db >= kVolumeMaxDB) return 1.0f;
    return powf(10.0f, db / 40.0f);
}

static Float32 ClampScalar(Float32 v)
{
    if (isnan(v) || v < 0.0f) return 0.0f;
    if (v > 1.0f) return 1.0f;
    return v;
}

/* (The volume taper is applied by Audio Works after rendering: amplitude = scalar^2, 0 at -64 dB.) */

/* ---- property output helpers ------------------------------------------------
 * Each helper reports the required size in *outDataSize. When outData is NULL
 * the call is a size query. Fixed-size values require the full size; arrays
 * return as many whole elements as fit (standard HAL semantics).
 */

static OSStatus PutBytes(const void* src, UInt32 size, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    if (outData == NULL) { *outDataSize = size; return kAudioHardwareNoError; }
    if (inDataSize < size) { *outDataSize = 0; return kAudioHardwareBadPropertySizeError; }
    memcpy(outData, src, size);
    *outDataSize = size;
    return kAudioHardwareNoError;
}

static OSStatus PutUInt32(UInt32 v, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    return PutBytes(&v, sizeof(v), inDataSize, outDataSize, outData);
}

static OSStatus PutFloat32(Float32 v, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    return PutBytes(&v, sizeof(v), inDataSize, outDataSize, outData);
}

static OSStatus PutFloat64(Float64 v, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    return PutBytes(&v, sizeof(v), inDataSize, outDataSize, outData);
}

static OSStatus PutClassID(AudioClassID v, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    return PutBytes(&v, sizeof(v), inDataSize, outDataSize, outData);
}

static OSStatus PutObjectID(AudioObjectID v, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    return PutBytes(&v, sizeof(v), inDataSize, outDataSize, outData);
}

/* CFString properties: the caller owns (releases) the returned reference.
   CFSTR() literals are immortal, so handing them out without a retain is fine,
   but we retain anyway to follow the ownership convention strictly. */
static OSStatus PutCFString(CFStringRef s, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    if (outData == NULL) { *outDataSize = sizeof(CFStringRef); return kAudioHardwareNoError; }
    if (inDataSize < sizeof(CFStringRef)) { *outDataSize = 0; return kAudioHardwareBadPropertySizeError; }
    CFStringRef r = (CFStringRef)CFRetain(s != NULL ? s : CFSTR(""));
    memcpy(outData, &r, sizeof(r));
    *outDataSize = sizeof(CFStringRef);
    return kAudioHardwareNoError;
}

static OSStatus PutObjectList(const AudioObjectID* ids, UInt32 count, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    UInt32 full = count * (UInt32)sizeof(AudioObjectID);
    if (outData == NULL) { *outDataSize = full; return kAudioHardwareNoError; }
    UInt32 n = inDataSize / (UInt32)sizeof(AudioObjectID);
    if (n > count) n = count;
    if (n > 0) memcpy(outData, ids, n * sizeof(AudioObjectID));
    *outDataSize = n * (UInt32)sizeof(AudioObjectID);
    return kAudioHardwareNoError;
}

static Float64 GetSampleRate(void)
{
    pthread_mutex_lock(&gState.mutex);
    Float64 r = gState.sampleRate;
    pthread_mutex_unlock(&gState.mutex);
    return r;
}

static void NotifyPropertiesChanged(AudioObjectID objectID, UInt32 count, const AudioObjectPropertyAddress* addrs)
{
    AudioServerPlugInHostRef host = gState.host;
    if (host != NULL && host->PropertiesChanged != NULL) {
        host->PropertiesChanged(host, objectID, count, addrs);
    }
}

static void StoreNumber(CFStringRef key, CFNumberType type, const void* value)
{
    AudioServerPlugInHostRef host = gState.host;
    if (host == NULL || host->WriteToStorage == NULL) return;
    CFNumberRef n = CFNumberCreate(NULL, type, value);
    if (n != NULL) {
        host->WriteToStorage(host, key, n);
        CFRelease(n);
    }
}

static bool LoadNumber(CFStringRef key, CFNumberType type, void* value)
{
    AudioServerPlugInHostRef host = gState.host;
    if (host == NULL || host->CopyFromStorage == NULL) return false;
    CFPropertyListRef data = NULL;
    OSStatus err = host->CopyFromStorage(host, key, &data);
    bool ok = false;
    if (err == kAudioHardwareNoError && data != NULL) {
        if (CFGetTypeID(data) == CFNumberGetTypeID()) {
            ok = CFNumberGetValue((CFNumberRef)data, type, value);
        } else if (CFGetTypeID(data) == CFBooleanGetTypeID() && type == kCFNumberSInt32Type) {
            *(SInt32*)value = CFBooleanGetValue((CFBooleanRef)data) ? 1 : 0;
            ok = true;
        }
    }
    if (data != NULL) CFRelease(data);
    return ok;
}

#pragma mark - IUnknown

static HRESULT SB_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface)
{
    if (outInterface == NULL) return E_POINTER;
    *outInterface = NULL;
    if (!IsOurDriver((AudioServerPlugInDriverRef)inDriver)) return E_NOINTERFACE;

    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) return E_NOINTERFACE;

    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add(&gRefCount, 1);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG SB_AddRef(void* inDriver)
{
    if (!IsOurDriver((AudioServerPlugInDriverRef)inDriver)) return 0;
    return atomic_fetch_add(&gRefCount, 1) + 1;
}

static ULONG SB_Release(void* inDriver)
{
    if (!IsOurDriver((AudioServerPlugInDriverRef)inDriver)) return 0;
    ULONG cur = atomic_load(&gRefCount);
    while (cur > 0) {
        if (atomic_compare_exchange_weak(&gRefCount, &cur, cur - 1)) return cur - 1;
    }
    return 0;
}

#pragma mark - Load-time identity

/* Returns our own bundle (+1 reference) or NULL. Prefers the bundle that
   actually contains this binary (via dladdr), so that two copies with the same
   identifier loaded into one process (e.g. the test harness) each read their
   own Info.plist; falls back to lookup by identifier. */
static CFBundleRef CopyOwnBundle(void)
{
    Dl_info info;
    if (dladdr((const void*)&SpatialBridge_Create, &info) != 0 && info.dli_fname != NULL) {
        CFURLRef exe = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8*)info.dli_fname,
                                                               (CFIndex)strlen(info.dli_fname), false);
        CFURLRef url = exe;
        /* .../X.driver/Contents/MacOS/Binary -> .../X.driver */
        for (int i = 0; i < 3 && url != NULL; i++) {
            CFURLRef up = CFURLCreateCopyDeletingLastPathComponent(NULL, url);
            CFRelease(url);
            url = up;
        }
        if (url != NULL) {
            CFBundleRef b = CFBundleCreate(NULL, url);
            CFRelease(url);
            if (b != NULL) {
                CFStringRef bid = CFBundleGetIdentifier(b);
                if (bid != NULL && CFStringCompare(bid, CFSTR(kBundleIdentifier), 0) == kCFCompareEqualTo) return b;
                CFRelease(b);
            }
        }
    }
    CFBundleRef b = CFBundleGetBundleWithIdentifier(CFSTR(kBundleIdentifier));
    if (b != NULL) CFRetain(b);
    return b;
}

/* Non-empty string value for key, retained (+1), or a retained copy of the default. */
static CFStringRef CopyStringKey(CFBundleRef b, CFStringRef key, CFStringRef def)
{
    CFTypeRef v = b ? CFBundleGetValueForInfoDictionaryKey(b, key) : NULL;
    if (v != NULL && CFGetTypeID(v) == CFStringGetTypeID() && CFStringGetLength((CFStringRef)v) > 0) {
        return CFStringCreateCopy(NULL, (CFStringRef)v);
    }
    return (CFStringRef)CFRetain(def);
}

/* Parses an exactly-4-character string (e.g. "blue", "usb ") into a FourCC. */
static bool GetFourCCKey(CFBundleRef b, CFStringRef key, UInt32* out)
{
    CFTypeRef v = b ? CFBundleGetValueForInfoDictionaryKey(b, key) : NULL;
    if (v == NULL || CFGetTypeID(v) != CFStringGetTypeID()) return false;
    char s[16];
    if (!CFStringGetCString((CFStringRef)v, s, sizeof(s), kCFStringEncodingMacRoman)) return false;
    if (strlen(s) != 4) return false;
    *out = ((UInt32)(UInt8)s[0] << 24) | ((UInt32)(UInt8)s[1] << 16) | ((UInt32)(UInt8)s[2] << 8) | (UInt32)(UInt8)s[3];
    return true;
}

static bool GetIntKey(CFBundleRef b, CFStringRef key, SInt32* out)
{
    CFTypeRef v = b ? CFBundleGetValueForInfoDictionaryKey(b, key) : NULL;
    if (v == NULL) return false;
    if (CFGetTypeID(v) == CFNumberGetTypeID()) return CFNumberGetValue((CFNumberRef)v, kCFNumberSInt32Type, out);
    if (CFGetTypeID(v) == CFStringGetTypeID()) { *out = CFStringGetIntValue((CFStringRef)v); return true; }
    return false;
}

/* SBChannelLabels: an array of 1..kMaxChannelCount integers (AudioChannelLabel values,
   0..0xFFFFFFFF). Returns the count, or 0 if the key is absent or invalid in any way
   (then it is ignored entirely). */
static UInt32 GetChannelLabelsKey(CFBundleRef b, AudioChannelLabel* out)
{
    CFTypeRef v = b ? CFBundleGetValueForInfoDictionaryKey(b, CFSTR("SBChannelLabels")) : NULL;
    if (v == NULL || CFGetTypeID(v) != CFArrayGetTypeID()) return 0;
    CFArrayRef a = (CFArrayRef)v;
    CFIndex n = CFArrayGetCount(a);
    if (n < 1 || n > (CFIndex)kMaxChannelCount) return 0;
    for (CFIndex i = 0; i < n; i++) {
        CFTypeRef e = CFArrayGetValueAtIndex(a, i);
        if (e == NULL || CFGetTypeID(e) != CFNumberGetTypeID() || CFNumberIsFloatType((CFNumberRef)e)) return 0;
        SInt64 x = -1;
        if (!CFNumberGetValue((CFNumberRef)e, kCFNumberSInt64Type, &x)) return 0;
        if (x < 0 || x > (SInt64)0xFFFFFFFFu) return 0;
        out[i] = (AudioChannelLabel)x;
    }
    return (UInt32)n;
}

static bool GetBoolKey(CFBundleRef b, CFStringRef key, bool def)
{
    CFTypeRef v = b ? CFBundleGetValueForInfoDictionaryKey(b, key) : NULL;
    if (v == NULL) return def;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) return CFBooleanGetValue((CFBooleanRef)v);
    if (CFGetTypeID(v) == CFNumberGetTypeID()) { SInt32 i = 0; CFNumberGetValue((CFNumberRef)v, kCFNumberSInt32Type, &i); return i != 0; }
    if (CFGetTypeID(v) == CFStringGetTypeID()) {
        CFStringRef s = (CFStringRef)v;
        return CFStringCompare(s, CFSTR("true"), kCFCompareCaseInsensitive) == kCFCompareEqualTo ||
               CFStringCompare(s, CFSTR("yes"), kCFCompareCaseInsensitive) == kCFCompareEqualTo ||
               CFStringGetIntValue(s) != 0;
    }
    return def;
}

/* Called once from SB_Initialize, before any IO and before the host can query
   properties; the globals are read-only afterwards. CFStrings are retained for
   the plug-in's lifetime. */
static void LoadIdentity(void)
{
    if (gDeviceName != NULL) return; /* already loaded */
    CFBundleRef b = CopyOwnBundle();

    gDeviceName   = CopyStringKey(b, CFSTR("SBDeviceName"),   CFSTR(kDefaultDeviceName));
    gManufacturer = CopyStringKey(b, CFSTR("SBManufacturer"), CFSTR(kDefaultManufacturer));
    gModelUID     = CopyStringKey(b, CFSTR("SBModelUID"),     CFSTR(kDefaultModelUID));
    gDeviceUID    = CopyStringKey(b, CFSTR("SBDeviceUID"),    CFSTR(kDefaultDeviceUID));

    UInt32 fcc;
    gTransportType = GetFourCCKey(b, CFSTR("SBTransportType"), &fcc) ? fcc : kAudioDeviceTransportTypeVirtual;
    gOutputTerminalType = GetFourCCKey(b, CFSTR("SBTerminalType"), &fcc) ? fcc : kAudioStreamTerminalTypeSpeaker;

    SInt32 ch = 0;
    gChannelCount = kDefaultChannelCount;
    bool fixedCount = false;
    if (GetIntKey(b, CFSTR("SBOutputChannels"), &ch) && (ch == 2 || ch == 6 || ch == 8 || ch == 12 || ch == 16)) {
        gChannelCount = (UInt32)ch;
        fixedCount = true;
    }
    UInt32 nLabels = GetChannelLabelsKey(b, gCustomLabels);
    gHasCustomLabels = (nLabels > 0);
    if (gHasCustomLabels) gChannelCount = nLabels;   /* overrides SBOutputChannels */
    gLayoutSwitchable = !fixedCount && !gHasCustomLabels;

    gHasDataSource = GetFourCCKey(b, CFSTR("SBDataSource"), &fcc);
    gDataSourceID = gHasDataSource ? fcc : 0;
    CFStringRef dsDefault = (gDataSourceID == 'hdpn') ? CFSTR("Headphones") : CFSTR("Internal Speakers");
    gDataSourceName = CopyStringKey(b, CFSTR("SBDataSourceName"), dsDefault);

    gIsHidden = GetBoolKey(b, CFSTR("SBIsHidden"), false);

    if (b != NULL) CFRelease(b);
}

#pragma mark - Basic operations

static OSStatus SB_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)
{
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gState.mutex);
    LoadIdentity();
    gState.host = inHost;
    if (gState.ring == NULL) {
        gState.ring = (Float32*)calloc((size_t)kRingFrames * kMaxChannelCount, sizeof(Float32));
    }
    bool ringOK = (gState.ring != NULL);
    pthread_mutex_unlock(&gState.mutex);
    if (!ringOK) return kAudioHardwareUnspecifiedError;

    /* Restore persisted settings (host calls must not happen under our mutex). */
    Float64 rate = kDefaultSampleRate;
    Float32 vol = 1.0f;
    SInt32 mute = 0;
    SInt32 fmt = kSampleFormatFloat32;
    SInt32 channels = 0;
    if (!LoadNumber(kStorageKeyChannels, kCFNumberSInt32Type, &channels)) channels = 0;
    if (!LoadNumber(kStorageKeyFormat, kCFNumberSInt32Type, &fmt) || fmt < 0 || fmt >= (SInt32)kSampleFormatCount) fmt = kSampleFormatFloat32;
    if (!LoadNumber(kStorageKeySampleRate, kCFNumberFloat64Type, &rate) || !IsSupportedSampleRate(rate)) rate = kDefaultSampleRate;
    if (!LoadNumber(kStorageKeyVolume, kCFNumberFloat32Type, &vol)) vol = 1.0f;
    if (!LoadNumber(kStorageKeyMute, kCFNumberSInt32Type, &mute)) mute = 0;

    pthread_mutex_lock(&gState.mutex);
    gState.sampleRate = CanonicalSampleRate(rate);
    gState.hostTicksPerFrame = HostTicksPerFrameForRate(gState.sampleRate);
    atomic_store(&gState.volumeScalar, ClampScalar(vol));
    atomic_store(&gState.muted, mute != 0);
    atomic_store(&gState.sampleFormat, (UInt32)fmt);
    if (channels > 0 && gLayoutSwitchable && IsSelectableChannelCount((UInt32)channels)) gChannelCount = (UInt32)channels;
    pthread_mutex_unlock(&gState.mutex);
    return kAudioHardwareNoError;
}

static OSStatus SB_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID)
{
    (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus SB_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
    (void)inDeviceObjectID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus SB_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inClientInfo;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus SB_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo)
{
    (void)inClientInfo;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

/* Change actions: the requested sample rate in Hz in the low 32 bits, optionally the
   requested physical SampleFormat + 1 in bits 32..39 (0 = keep the current format), and
   optionally the requested channel count in bits 40..47 (0 = keep the current count). */
static OSStatus SB_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inChangeInfo;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    if (inChangeAction >> 48) return kAudioHardwareIllegalOperationError;
    UInt32 fmtCode = (UInt32)((inChangeAction >> 32) & 0xFF);
    if (fmtCode > kSampleFormatCount) return kAudioHardwareIllegalOperationError;
    UInt32 chCode = (UInt32)((inChangeAction >> 40) & 0xFF);
    if (chCode != 0 && !IsSelectableChannelCount(chCode)) return kAudioHardwareIllegalOperationError;
    Float64 newRate = (Float64)(inChangeAction & 0xFFFFFFFFull);
    if (!IsSupportedSampleRate(newRate)) return kAudioHardwareIllegalOperationError;
    newRate = CanonicalSampleRate(newRate);

    pthread_mutex_lock(&gState.mutex);
    bool changed = (gState.sampleRate != newRate);
    bool fmtChanged = false;
    if (fmtCode > 0) {
        UInt32 newFmt = fmtCode - 1;
        fmtChanged = (CurrentSampleFormat() != newFmt);
        atomic_store(&gState.sampleFormat, newFmt);
    }
    bool chChanged = (chCode != 0 && chCode != gChannelCount);
    if (chChanged) gChannelCount = chCode;
    gState.sampleRate = newRate;
    gState.hostTicksPerFrame = HostTicksPerFrameForRate(newRate);
    /* A different channel count re-interprets the whole ring: clear all of it. */
    if (gState.ring != NULL) memset(gState.ring, 0, (size_t)kRingFrames * (chChanged ? kMaxChannelCount * kBytesPerSample : kBytesPerFrame));
    /* If IO is (unexpectedly) running, re-anchor the timeline for the new rate. */
    if (gState.ioClientCount > 0) gState.anchorHostTime = mach_absolute_time();
    pthread_mutex_unlock(&gState.mutex);

    if (changed) StoreNumber(kStorageKeySampleRate, kCFNumberFloat64Type, &newRate);
    if (chChanged) {
        SInt32 c = (SInt32)chCode;
        StoreNumber(kStorageKeyChannels, kCFNumberSInt32Type, &c);
    }
    if (fmtChanged) {
        SInt32 f = (SInt32)(fmtCode - 1);
        StoreNumber(kStorageKeyFormat, kCFNumberSInt32Type, &f);
    }
    return kAudioHardwareNoError;
}

static OSStatus SB_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo)
{
    (void)inChangeAction; (void)inChangeInfo;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError; /* nothing was staged */
}

/* Asks the host to schedule a sample-rate, physical-format and/or channel-count change
   (fmt < 0 = keep the current format, channels 0 = keep the current count). Must be called
   without the mutex held. */
static OSStatus RequestFormatChange(Float64 rate, int fmt, UInt32 channels)
{
    if (!IsSupportedSampleRate(rate)) return kAudioDeviceUnsupportedFormatError;
    if (channels != 0 && !IsSelectableChannelCount(channels)) return kAudioDeviceUnsupportedFormatError;
    rate = CanonicalSampleRate(rate);
    bool fmtChange = (fmt >= 0 && (UInt32)fmt != CurrentSampleFormat());
    bool chChange = (channels != 0 && channels != kChannelCount);
    if (rate == GetSampleRate() && !fmtChange && !chChange) return kAudioHardwareNoError;
    AudioServerPlugInHostRef host = gState.host;
    if (host == NULL || host->RequestDeviceConfigurationChange == NULL) return kAudioHardwareNotRunningError;
    UInt64 action = (UInt64)llround(rate);
    if (fmtChange) action |= ((UInt64)(fmt + 1)) << 32;
    if (chChange) action |= ((UInt64)channels) << 40;
    return host->RequestDeviceConfigurationChange(host, kObjectID_Device, action, NULL);
}

static OSStatus RequestSampleRateChange(Float64 rate)
{
    return RequestFormatChange(rate, -1, 0);
}

#pragma mark - PlugIn object properties

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress* a)
{
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyResourceBundle:
            return true;
    }
    return false;
}

static OSStatus PlugIn_IsSettable(const AudioObjectPropertyAddress* a, Boolean* outSettable)
{
    if (!PlugIn_HasProperty(a)) return kAudioHardwareUnknownPropertyError;
    *outSettable = false;
    return kAudioHardwareNoError;
}

static OSStatus PlugIn_Get(const AudioObjectPropertyAddress* a, UInt32 qualSize, const void* qual,
                           UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    static const AudioObjectID devices[] = { kObjectID_Device };
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return PutClassID(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return PutClassID(kAudioPlugInClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return PutObjectID(kAudioObjectUnknown, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyManufacturer:
            return PutCFString(gManufacturer, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:
            return PutObjectList(devices, 1, inDataSize, outDataSize, outData);
        case kAudioPlugInPropertyBoxList:
            return PutObjectList(NULL, 0, inDataSize, outDataSize, outData);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID result = kAudioObjectUnknown;
            if (outData != NULL) {
                if (qualSize != sizeof(CFStringRef) || qual == NULL) return kAudioHardwareBadPropertySizeError;
                CFStringRef uid = NULL;
                memcpy(&uid, qual, sizeof(uid));
                if (uid != NULL && CFGetTypeID(uid) == CFStringGetTypeID() &&
                    CFStringCompare(uid, gDeviceUID, 0) == kCFCompareEqualTo) {
                    result = kObjectID_Device;
                }
            }
            return PutObjectID(result, inDataSize, outDataSize, outData);
        }
        case kAudioPlugInPropertyResourceBundle:
            return PutCFString(CFSTR(""), inDataSize, outDataSize, outData);
    }
    return kAudioHardwareUnknownPropertyError;
}

#pragma mark - Device object properties

static Boolean Device_HasProperty(const AudioObjectPropertyAddress* a)
{
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyControlList:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
        case kAudioDevicePropertyTransportType:
        case kAudioDevicePropertyRelatedDevices:
        case kAudioDevicePropertyClockDomain:
        case kAudioDevicePropertyDeviceIsAlive:
        case kAudioDevicePropertyDeviceIsRunning:
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
        case kAudioDevicePropertyLatency:
        case kAudioDevicePropertyStreams:
        case kAudioDevicePropertySafetyOffset:
        case kAudioDevicePropertyNominalSampleRate:
        case kAudioDevicePropertyAvailableNominalSampleRates:
        case kAudioDevicePropertyIsHidden:
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
        case kAudioDevicePropertyZeroTimeStampPeriod:
        case kAudioDevicePropertyClockIsStable:
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyConfigurationApplication:
            return true;
        case kAudioDevicePropertyDataSource:
        case kAudioDevicePropertyDataSources:
        case kAudioDevicePropertyDataSourceNameForIDCFString:
            /* Only reported when SBDataSource is configured, and only on the output side. */
            return gHasDataSource && (a->mScope == kAudioObjectPropertyScopeOutput ||
                                      a->mScope == kAudioObjectPropertyScopeGlobal);
    }
    return false;
}

static OSStatus Device_IsSettable(const AudioObjectPropertyAddress* a, Boolean* outSettable)
{
    if (!Device_HasProperty(a)) return kAudioHardwareUnknownPropertyError;
    *outSettable = (a->mSelector == kAudioDevicePropertyNominalSampleRate);
    return kAudioHardwareNoError;
}

/* Objects visible in a given scope. */
static UInt32 Device_StreamsForScope(AudioObjectPropertyScope scope, AudioObjectID* out)
{
    UInt32 n = 0;
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeInput)  out[n++] = kObjectID_StreamInput;
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeOutput) out[n++] = kObjectID_StreamOutput;
    return n;
}

static UInt32 Device_OwnedForScope(AudioObjectPropertyScope scope, AudioObjectID* out)
{
    UInt32 n = 0;
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeInput) {
        out[n++] = kObjectID_StreamInput;
    }
    if (scope == kAudioObjectPropertyScopeGlobal || scope == kAudioObjectPropertyScopeOutput) {
        out[n++] = kObjectID_StreamOutput;
        out[n++] = kObjectID_VolumeOutput;
        out[n++] = kObjectID_MuteOutput;
    }
    return n;
}

static OSStatus Device_Get(const AudioObjectPropertyAddress* a, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    AudioObjectID ids[8];
    UInt32 n;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return PutClassID(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return PutClassID(kAudioDeviceClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return PutObjectID(kObjectID_PlugIn, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyName:
            return PutCFString(gDeviceName, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyManufacturer:
            return PutCFString(gManufacturer, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwnedObjects:
            n = Device_OwnedForScope(a->mScope, ids);
            return PutObjectList(ids, n, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyControlList:
            ids[0] = kObjectID_VolumeOutput;
            ids[1] = kObjectID_MuteOutput;
            return PutObjectList(ids, 2, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceUID:
            return PutCFString(gDeviceUID, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyModelUID:
            return PutCFString(gModelUID, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyTransportType:
            return PutUInt32(gTransportType, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyRelatedDevices:
            ids[0] = kObjectID_Device;
            return PutObjectList(ids, 1, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockDomain:
            return PutUInt32(0, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceIsAlive:
            return PutUInt32(1, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDeviceIsRunning: {
            pthread_mutex_lock(&gState.mutex);
            UInt32 running = gState.ioClientCount > 0 ? 1 : 0;
            pthread_mutex_unlock(&gState.mutex);
            return PutUInt32(running, inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            /* Output side may be the default/system output; the loopback input
               must never hijack the default microphone. */
            return PutUInt32(a->mScope == kAudioObjectPropertyScopeInput ? 0 : 1, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyLatency:
            return PutUInt32(0, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyStreams:
            n = Device_StreamsForScope(a->mScope, ids);
            return PutObjectList(ids, n, inDataSize, outDataSize, outData);
        case kAudioDevicePropertySafetyOffset:
            return PutUInt32(0, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyNominalSampleRate:
            return PutFloat64(GetSampleRate(), inDataSize, outDataSize, outData);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange ranges[kSupportedSampleRateCount];
            for (UInt32 i = 0; i < kSupportedSampleRateCount; i++) {
                ranges[i].mMinimum = kSupportedSampleRates[i];
                ranges[i].mMaximum = kSupportedSampleRates[i];
            }
            UInt32 full = (UInt32)sizeof(ranges);
            if (outData == NULL) { *outDataSize = full; return kAudioHardwareNoError; }
            UInt32 count = inDataSize / (UInt32)sizeof(AudioValueRange);
            if (count > kSupportedSampleRateCount) count = kSupportedSampleRateCount;
            memcpy(outData, ranges, count * sizeof(AudioValueRange));
            *outDataSize = count * (UInt32)sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyIsHidden:
            return PutUInt32(gIsHidden ? 1 : 0, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            UInt32 pair[2] = { 1, 2 };
            return PutBytes(pair, sizeof(pair), inDataSize, outDataSize, outData);
        }
        case kAudioDevicePropertyPreferredChannelLayout: {
            if (outData == NULL) { *outDataSize = kChannelLayoutSize; return kAudioHardwareNoError; }
            if (inDataSize < kChannelLayoutSize) { *outDataSize = 0; return kAudioHardwareBadPropertySizeError; }
            /* Build in place; outData is not guaranteed to be aligned, so use a local copy. */
            union { AudioChannelLayout layout; UInt8 bytes[kMaxChannelLayoutSize]; } buf;
            memset(&buf, 0, sizeof(buf));
            buf.layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            buf.layout.mChannelBitmap = 0;
            buf.layout.mNumberChannelDescriptions = kChannelCount;
            AudioChannelDescription* d = buf.layout.mChannelDescriptions;
            for (UInt32 i = 0; i < kChannelCount; i++) {
                d[i].mChannelLabel = ChannelLabelAt(i);
                d[i].mChannelFlags = 0;
                d[i].mCoordinates[0] = d[i].mCoordinates[1] = d[i].mCoordinates[2] = 0.0f;
            }
            memcpy(outData, buf.bytes, kChannelLayoutSize);
            *outDataSize = kChannelLayoutSize;
            return kAudioHardwareNoError;
        }
        case kAudioDevicePropertyZeroTimeStampPeriod:
            return PutUInt32(kZeroTimeStampPeriod, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockIsStable:
            return PutUInt32(1, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyClockAlgorithm:
            return PutUInt32(kAudioDeviceClockAlgorithmSimpleIIR, inDataSize, outDataSize, outData);
        case kAudioDevicePropertyConfigurationApplication:
            return PutCFString(CFSTR("com.apple.audio.AudioMIDISetup"), inDataSize, outDataSize, outData);
        case kAudioDevicePropertyDataSource:
        case kAudioDevicePropertyDataSources:
        case kAudioDevicePropertyDataSourceNameForIDCFString:
            if (!Device_HasProperty(a)) return kAudioHardwareUnknownPropertyError;
            if (a->mSelector == kAudioDevicePropertyDataSource)
                return PutUInt32(gDataSourceID, inDataSize, outDataSize, outData);
            if (a->mSelector == kAudioDevicePropertyDataSources)
                return PutObjectList(&gDataSourceID, 1, inDataSize, outDataSize, outData);
            {
                /* Translation: AudioValueTranslation{ in: UInt32 source ID, out: CFStringRef }. */
                if (outData == NULL) { *outDataSize = sizeof(AudioValueTranslation); return kAudioHardwareNoError; }
                if (inDataSize < sizeof(AudioValueTranslation)) { *outDataSize = 0; return kAudioHardwareBadPropertySizeError; }
                AudioValueTranslation t;
                memcpy(&t, outData, sizeof(t));
                if (t.mInputData == NULL || t.mInputDataSize != sizeof(UInt32) ||
                    t.mOutputData == NULL || t.mOutputDataSize < sizeof(CFStringRef)) {
                    *outDataSize = 0;
                    return kAudioHardwareBadPropertySizeError;
                }
                UInt32 sourceID;
                memcpy(&sourceID, t.mInputData, sizeof(sourceID));
                if (sourceID != gDataSourceID) { *outDataSize = 0; return kAudioHardwareIllegalOperationError; }
                CFStringRef name = (CFStringRef)CFRetain(gDataSourceName != NULL ? gDataSourceName : CFSTR(""));
                memcpy(t.mOutputData, &name, sizeof(name));
                t.mOutputDataSize = sizeof(CFStringRef);
                memcpy(outData, &t, sizeof(t));
                *outDataSize = sizeof(AudioValueTranslation);
                return kAudioHardwareNoError;
            }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Device_Set(const AudioObjectPropertyAddress* a, UInt32 inDataSize, const void* inData)
{
    switch (a->mSelector) {
        case kAudioDevicePropertyNominalSampleRate: {
            if (inDataSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            Float64 rate;
            memcpy(&rate, inData, sizeof(rate));
            if (!IsSupportedSampleRate(rate)) return kAudioHardwareIllegalOperationError;
            return RequestSampleRateChange(rate);
        }
    }
    if (Device_HasProperty(a)) return kAudioHardwareUnsupportedOperationError;
    return kAudioHardwareUnknownPropertyError;
}

#pragma mark - Stream object properties

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress* a)
{
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyName:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
    }
    return false;
}

static OSStatus Stream_IsSettable(const AudioObjectPropertyAddress* a, Boolean* outSettable)
{
    if (!Stream_HasProperty(a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outSettable = true;
            break;
        default:
            *outSettable = false;
            break;
    }
    return kAudioHardwareNoError;
}

static OSStatus Stream_Get(AudioObjectID streamID, const AudioObjectPropertyAddress* a, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    bool isInput = (streamID == kObjectID_StreamInput);
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return PutClassID(kAudioObjectClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return PutClassID(kAudioStreamClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return PutObjectID(kObjectID_Device, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwnedObjects:
            return PutObjectList(NULL, 0, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyName:
            return PutCFString(isInput ? CFSTR(kInputStreamName) : CFSTR(kOutputStreamName), inDataSize, outDataSize, outData);
        case kAudioStreamPropertyIsActive: {
            pthread_mutex_lock(&gState.mutex);
            UInt32 active = (isInput ? gState.inputStreamActive : gState.outputStreamActive) ? 1 : 0;
            pthread_mutex_unlock(&gState.mutex);
            return PutUInt32(active, inDataSize, outDataSize, outData);
        }
        case kAudioStreamPropertyDirection:
            return PutUInt32(isInput ? 1 : 0, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyTerminalType:
            return PutUInt32(isInput ? kAudioStreamTerminalTypeLine : gOutputTerminalType, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyStartingChannel:
            return PutUInt32(1, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyLatency:
            return PutUInt32(0, inDataSize, outDataSize, outData);
        case kAudioStreamPropertyVirtualFormat: {
            AudioStreamBasicDescription asbd;
            FillASBD(&asbd, GetSampleRate());
            return PutBytes(&asbd, sizeof(asbd), inDataSize, outDataSize, outData);
        }
        case kAudioStreamPropertyPhysicalFormat: {
            AudioStreamBasicDescription asbd;
            FillASBDWithFormat(&asbd, GetSampleRate(), CurrentSampleFormat());
            return PutBytes(&asbd, sizeof(asbd), inDataSize, outDataSize, outData);
        }
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            /* Virtual: float32 at every rate. Physical: every rate x every sample format,
               highest quality first within each rate. A switchable layout lists all of
               that once per channel count (9.1.6, then 7.1.4). */
            bool physical = (a->mSelector == kAudioStreamPropertyAvailablePhysicalFormats);
            UInt32 layouts = gLayoutSwitchable ? 2 : 1;
            UInt32 total = (physical ? kAvailablePhysicalFormatCount : kSupportedSampleRateCount) * layouts;
            AudioStreamRangedDescription list[kAvailablePhysicalFormatCount * 2];
            memset(list, 0, sizeof(list));
            UInt32 n = 0;
            for (UInt32 l = 0; l < layouts; l++) {
                UInt32 channels = gLayoutSwitchable ? kSwitchableChannelCounts[l] : kChannelCount;
                for (UInt32 i = 0; i < kSupportedSampleRateCount; i++) {
                    UInt32 fmts = physical ? kSampleFormatCount : 1;
                    for (UInt32 k = 0; k < fmts; k++, n++) {
                        FillASBDWithChannels(&list[n].mFormat, kSupportedSampleRates[i], k, channels);
                        list[n].mSampleRateRange.mMinimum = kSupportedSampleRates[i];
                        list[n].mSampleRateRange.mMaximum = kSupportedSampleRates[i];
                    }
                }
            }
            UInt32 full = total * (UInt32)sizeof(AudioStreamRangedDescription);
            if (outData == NULL) { *outDataSize = full; return kAudioHardwareNoError; }
            UInt32 count = inDataSize / (UInt32)sizeof(AudioStreamRangedDescription);
            if (count > total) count = total;
            memcpy(outData, list, count * sizeof(AudioStreamRangedDescription));
            *outDataSize = count * (UInt32)sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Stream_Set(AudioObjectID streamID, const AudioObjectPropertyAddress* a, UInt32 inDataSize, const void* inData)
{
    bool isInput = (streamID == kObjectID_StreamInput);
    switch (a->mSelector) {
        case kAudioStreamPropertyIsActive: {
            if (inDataSize != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            UInt32 v;
            memcpy(&v, inData, sizeof(v));
            bool changed;
            pthread_mutex_lock(&gState.mutex);
            bool* field = isInput ? &gState.inputStreamActive : &gState.outputStreamActive;
            changed = (*field != (v != 0));
            *field = (v != 0);
            pthread_mutex_unlock(&gState.mutex);
            if (changed) {
                AudioObjectPropertyAddress addr = { kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
                NotifyPropertiesChanged(streamID, 1, &addr);
            }
            return kAudioHardwareNoError;
        }
        case kAudioStreamPropertyVirtualFormat: {
            if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            AudioStreamBasicDescription f;
            memcpy(&f, inData, sizeof(f));
            if (!IsSupportedFormat(&f)) return kAudioDeviceUnsupportedFormatError;
            return RequestFormatChange(f.mSampleRate, -1, f.mChannelsPerFrame);
        }
        case kAudioStreamPropertyPhysicalFormat: {
            if (inDataSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            AudioStreamBasicDescription f;
            memcpy(&f, inData, sizeof(f));
            int fmt = SampleFormatOf(&f);
            if (fmt < 0) return kAudioDeviceUnsupportedFormatError;
            return RequestFormatChange(f.mSampleRate, fmt, f.mChannelsPerFrame);
        }
    }
    if (Stream_HasProperty(a)) return kAudioHardwareUnsupportedOperationError;
    return kAudioHardwareUnknownPropertyError;
}

#pragma mark - Control object properties

static Boolean Control_HasProperty(AudioObjectID controlID, const AudioObjectPropertyAddress* a)
{
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyName:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
            return true;
    }
    if (controlID == kObjectID_VolumeOutput) {
        switch (a->mSelector) {
            case kAudioLevelControlPropertyScalarValue:
            case kAudioLevelControlPropertyDecibelValue:
            case kAudioLevelControlPropertyDecibelRange:
            case kAudioLevelControlPropertyConvertScalarToDecibels:
            case kAudioLevelControlPropertyConvertDecibelsToScalar:
                return true;
        }
    } else if (controlID == kObjectID_MuteOutput) {
        if (a->mSelector == kAudioBooleanControlPropertyValue) return true;
    }
    return false;
}

static OSStatus Control_IsSettable(AudioObjectID controlID, const AudioObjectPropertyAddress* a, Boolean* outSettable)
{
    if (!Control_HasProperty(controlID, a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioBooleanControlPropertyValue:
            *outSettable = true;
            break;
        default:
            *outSettable = false;
            break;
    }
    return kAudioHardwareNoError;
}

static OSStatus Control_Get(AudioObjectID controlID, const AudioObjectPropertyAddress* a, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    bool isVolume = (controlID == kObjectID_VolumeOutput);
    if (!Control_HasProperty(controlID, a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:
            return PutClassID(isVolume ? kAudioLevelControlClassID : kAudioBooleanControlClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyClass:
            return PutClassID(isVolume ? kAudioVolumeControlClassID : kAudioMuteControlClassID, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwner:
            return PutObjectID(kObjectID_Device, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyOwnedObjects:
            return PutObjectList(NULL, 0, inDataSize, outDataSize, outData);
        case kAudioObjectPropertyName:
            return PutCFString(isVolume ? CFSTR(kVolumeControlName) : CFSTR(kMuteControlName), inDataSize, outDataSize, outData);
        case kAudioControlPropertyScope:
            return PutUInt32(kAudioObjectPropertyScopeOutput, inDataSize, outDataSize, outData);
        case kAudioControlPropertyElement:
            return PutUInt32(kAudioObjectPropertyElementMain, inDataSize, outDataSize, outData);
        case kAudioLevelControlPropertyScalarValue:
            return PutFloat32(atomic_load(&gState.volumeScalar), inDataSize, outDataSize, outData);
        case kAudioLevelControlPropertyDecibelValue:
            return PutFloat32(VolumeScalarToDB(atomic_load(&gState.volumeScalar)), inDataSize, outDataSize, outData);
        case kAudioLevelControlPropertyDecibelRange: {
            AudioValueRange r = { kVolumeMinDB, kVolumeMaxDB };
            return PutBytes(&r, sizeof(r), inDataSize, outDataSize, outData);
        }
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar: {
            /* In/out property: the value to convert arrives in the data buffer. */
            if (outData == NULL) { *outDataSize = sizeof(Float32); return kAudioHardwareNoError; }
            if (inDataSize < sizeof(Float32)) { *outDataSize = 0; return kAudioHardwareBadPropertySizeError; }
            Float32 v;
            memcpy(&v, outData, sizeof(v));
            v = (a->mSelector == kAudioLevelControlPropertyConvertScalarToDecibels)
                    ? VolumeScalarToDB(ClampScalar(v))
                    : VolumeDBToScalar(v);
            return PutFloat32(v, inDataSize, outDataSize, outData);
        }
        case kAudioBooleanControlPropertyValue:
            return PutUInt32(atomic_load(&gState.muted) ? 1 : 0, inDataSize, outDataSize, outData);
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus Control_Set(AudioObjectID controlID, const AudioObjectPropertyAddress* a, UInt32 inDataSize, const void* inData)
{
    if (!Control_HasProperty(controlID, a)) return kAudioHardwareUnknownPropertyError;
    switch (a->mSelector) {
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue: {
            if (inDataSize != sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 v;
            memcpy(&v, inData, sizeof(v));
            Float32 scalar = (a->mSelector == kAudioLevelControlPropertyScalarValue) ? ClampScalar(v) : VolumeDBToScalar(v);
            pthread_mutex_lock(&gState.mutex);
            Float32 old = atomic_load(&gState.volumeScalar);
            atomic_store(&gState.volumeScalar, scalar);
            pthread_mutex_unlock(&gState.mutex);
            if (old != scalar) {
                AudioObjectPropertyAddress addrs[2] = {
                    { kAudioLevelControlPropertyScalarValue,  kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                    { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                };
                NotifyPropertiesChanged(controlID, 2, addrs);
                StoreNumber(kStorageKeyVolume, kCFNumberFloat32Type, &scalar);
            }
            return kAudioHardwareNoError;
        }
        case kAudioBooleanControlPropertyValue: {
            if (inDataSize != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            UInt32 v;
            memcpy(&v, inData, sizeof(v));
            bool m = (v != 0);
            pthread_mutex_lock(&gState.mutex);
            bool old = atomic_load(&gState.muted);
            atomic_store(&gState.muted, m);
            pthread_mutex_unlock(&gState.mutex);
            if (old != m) {
                AudioObjectPropertyAddress addr = { kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
                NotifyPropertiesChanged(controlID, 1, &addr);
                SInt32 mv = m ? 1 : 0;
                StoreNumber(kStorageKeyMute, kCFNumberSInt32Type, &mv);
            }
            return kAudioHardwareNoError;
        }
    }
    return kAudioHardwareUnsupportedOperationError;
}

#pragma mark - Property dispatch

static OSStatus GetPropertyInternal(AudioObjectID objectID, const AudioObjectPropertyAddress* a,
                                    UInt32 qualSize, const void* qual,
                                    UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    switch (objectID) {
        case kObjectID_PlugIn:
            return PlugIn_Get(a, qualSize, qual, inDataSize, outDataSize, outData);
        case kObjectID_Device:
            return Device_Get(a, inDataSize, outDataSize, outData);
        case kObjectID_StreamInput:
        case kObjectID_StreamOutput:
            return Stream_Get(objectID, a, inDataSize, outDataSize, outData);
        case kObjectID_VolumeOutput:
        case kObjectID_MuteOutput:
            return Control_Get(objectID, a, inDataSize, outDataSize, outData);
    }
    return kAudioHardwareBadObjectError;
}

static Boolean SB_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress)
{
    (void)inClientProcessID;
    if (!IsOurDriver(inDriver) || inAddress == NULL) return false;
    switch (inObjectID) {
        case kObjectID_PlugIn:       return PlugIn_HasProperty(inAddress);
        case kObjectID_Device:       return Device_HasProperty(inAddress);
        case kObjectID_StreamInput:
        case kObjectID_StreamOutput: return Stream_HasProperty(inAddress);
        case kObjectID_VolumeOutput:
        case kObjectID_MuteOutput:   return Control_HasProperty(inObjectID, inAddress);
    }
    return false;
}

static OSStatus SB_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable)
{
    (void)inClientProcessID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outIsSettable == NULL) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_PlugIn:       return PlugIn_IsSettable(inAddress, outIsSettable);
        case kObjectID_Device:       return Device_IsSettable(inAddress, outIsSettable);
        case kObjectID_StreamInput:
        case kObjectID_StreamOutput: return Stream_IsSettable(inAddress, outIsSettable);
        case kObjectID_VolumeOutput:
        case kObjectID_MuteOutput:   return Control_IsSettable(inObjectID, inAddress, outIsSettable);
    }
    return kAudioHardwareBadObjectError;
}

static OSStatus SB_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize)
{
    (void)inClientProcessID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus err = GetPropertyInternal(inObjectID, inAddress, inQualifierDataSize, inQualifierData, 0, &size, NULL);
    if (err == kAudioHardwareNoError) *outDataSize = size;
    return err;
}

static OSStatus SB_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData)
{
    (void)inClientProcessID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inAddress == NULL || outDataSize == NULL || outData == NULL) return kAudioHardwareIllegalOperationError;
    UInt32 size = 0;
    OSStatus err = GetPropertyInternal(inObjectID, inAddress, inQualifierDataSize, inQualifierData, inDataSize, &size, outData);
    *outDataSize = (err == kAudioHardwareNoError) ? size : 0;
    return err;
}

static OSStatus SB_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData)
{
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inAddress == NULL) return kAudioHardwareIllegalOperationError;
    if (inData == NULL && inDataSize > 0) return kAudioHardwareIllegalOperationError;
    switch (inObjectID) {
        case kObjectID_PlugIn:
            return PlugIn_HasProperty(inAddress) ? kAudioHardwareUnsupportedOperationError : kAudioHardwareUnknownPropertyError;
        case kObjectID_Device:
            if (inData == NULL) return Device_HasProperty(inAddress) ? kAudioHardwareBadPropertySizeError : kAudioHardwareUnknownPropertyError;
            return Device_Set(inAddress, inDataSize, inData);
        case kObjectID_StreamInput:
        case kObjectID_StreamOutput:
            if (inData == NULL) return Stream_HasProperty(inAddress) ? kAudioHardwareBadPropertySizeError : kAudioHardwareUnknownPropertyError;
            return Stream_Set(inObjectID, inAddress, inDataSize, inData);
        case kObjectID_VolumeOutput:
        case kObjectID_MuteOutput:
            if (inData == NULL) return Control_HasProperty(inObjectID, inAddress) ? kAudioHardwareBadPropertySizeError : kAudioHardwareUnknownPropertyError;
            return Control_Set(inObjectID, inAddress, inDataSize, inData);
    }
    return kAudioHardwareBadObjectError;
}

#pragma mark - IO

static OSStatus SB_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    OSStatus err = kAudioHardwareNoError;
    pthread_mutex_lock(&gState.mutex);
    if (gState.ioClientCount == UINT32_MAX) {
        err = kAudioHardwareIllegalOperationError;
    } else if (gState.ioClientCount++ == 0) {
        /* First client: start a fresh timeline with a silent ring. */
        if (gState.ring != NULL) memset(gState.ring, 0, (size_t)kRingFrames * kBytesPerFrame);
        gState.hostTicksPerFrame = HostTicksPerFrameForRate(gState.sampleRate);
        gState.anchorHostTime = mach_absolute_time();
    }
    pthread_mutex_unlock(&gState.mutex);
    return err;
}

static OSStatus SB_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    OSStatus err = kAudioHardwareNoError;
    pthread_mutex_lock(&gState.mutex);
    if (gState.ioClientCount == 0) err = kAudioHardwareNotRunningError;
    else gState.ioClientCount--;
    pthread_mutex_unlock(&gState.mutex);
    return err;
}

/* The virtual clock advances at exactly the nominal rate relative to the host
   clock. Zero time stamps are emitted once per kZeroTimeStampPeriod frames. */
static OSStatus SB_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed)
{
    (void)inClientID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) return kAudioHardwareIllegalOperationError;

    UInt64  anchor = gState.anchorHostTime;
    Float64 ticksPerPeriod = gState.hostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    UInt64  now = mach_absolute_time();
    UInt64  periods = 0;
    if (ticksPerPeriod > 0.0 && now > anchor) {
        periods = (UInt64)((Float64)(now - anchor) / ticksPerPeriod);
    }
    *outSampleTime = (Float64)periods * (Float64)kZeroTimeStampPeriod;
    *outHostTime   = anchor + (UInt64)((Float64)periods * ticksPerPeriod);
    *outSeed       = 1;
    return kAudioHardwareNoError;
}

static OSStatus SB_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace)
{
    (void)inClientID;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    bool will = (inOperationID == kAudioServerPlugInIOOperationReadInput ||
                 inOperationID == kAudioServerPlugInIOOperationWriteMix);
    if (outWillDo != NULL) *outWillDo = will;
    if (outWillDoInPlace != NULL) *outWillDoInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus SB_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static OSStatus SB_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo)
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    return kAudioHardwareNoError;
}

static inline UInt32 RingIndexForSampleTime(Float64 sampleTime)
{
    SInt64 t = (SInt64)floor(sampleTime);
    SInt64 m = t % (SInt64)kRingFrames;
    if (m < 0) m += kRingFrames;
    return (UInt32)m;
}

/* Sample conversion between the physical format and the float32 ring. Integer samples map
   to [-1, 1) by dividing by 2^(bits-1); float -> integer rounds to nearest and clips. */
static inline Float32 SampleToFloat(const UInt8* p, UInt32 fmt)
{
    switch (fmt) {
        case kSampleFormatSInt32: { SInt32 v; memcpy(&v, p, 4); return (Float32)((Float64)v * (1.0 / 2147483648.0)); }
        case kSampleFormatSInt24: {
            SInt32 v = (SInt32)((UInt32)p[0] | ((UInt32)p[1] << 8) | ((UInt32)p[2] << 16));
            if (v & 0x800000) v -= 0x1000000;
            return (Float32)v * (1.0f / 8388608.0f);
        }
        case kSampleFormatSInt16: { SInt16 v; memcpy(&v, p, 2); return (Float32)v * (1.0f / 32768.0f); }
        default: { Float32 v; memcpy(&v, p, 4); return v; }
    }
}

static inline void FloatToSample(Float32 x, UInt8* p, UInt32 fmt)
{
    switch (fmt) {
        case kSampleFormatSInt32: {
            Float64 v = nearbyint((Float64)x * 2147483648.0);
            if (v > 2147483647.0) v = 2147483647.0;
            if (v < -2147483648.0) v = -2147483648.0;
            SInt32 i = (SInt32)v; memcpy(p, &i, 4); break;
        }
        case kSampleFormatSInt24: {
            Float32 v = nearbyintf(x * 8388608.0f);
            if (v > 8388607.0f) v = 8388607.0f;
            if (v < -8388608.0f) v = -8388608.0f;
            UInt32 u = (UInt32)(SInt32)v;
            p[0] = (UInt8)u; p[1] = (UInt8)(u >> 8); p[2] = (UInt8)(u >> 16); break;
        }
        case kSampleFormatSInt16: {
            Float32 v = nearbyintf(x * 32768.0f);
            if (v > 32767.0f) v = 32767.0f;
            if (v < -32768.0f) v = -32768.0f;
            SInt16 i = (SInt16)v; memcpy(p, &i, 2); break;
        }
        default: memcpy(p, &x, 4); break;
    }
}

/* Copies output-mix frames (in the physical format) into the float ring at their sample time.
   The loopback is bit-transparent: volume and mute are NOT applied here. Audio Works reads the
   volume / mute controls and applies them after rendering, so the renderer always sees the decoder's
   original levels (scaling before the renderer made quiet height / surround channels look inactive
   at low volume, and an Atmos programme was then treated as stereo). */
static void Loopback_Write(Float64 sampleTime, UInt32 frames, const void* srcBytes, UInt32 fmt)
{
    Float32* ring = gState.ring;
    if (ring == NULL || srcBytes == NULL) return;
    const UInt32 sampleBytes = kSampleFormatBytes[fmt];
    const UInt8* src = (const UInt8*)srcBytes;
    if (frames > kRingFrames) {          /* never expected; keep only the newest frames */
        src += (size_t)(frames - kRingFrames) * kChannelCount * sampleBytes;
        sampleTime += (Float64)(frames - kRingFrames);
        frames = kRingFrames;
    }
    UInt32 start = RingIndexForSampleTime(sampleTime);
    UInt32 first = kRingFrames - start;
    if (first > frames) first = frames;
    UInt32 parts[2][2] = { { start, first }, { 0, frames - first } };
    const UInt8* s = src;
    for (int p = 0; p < 2; p++) {
        UInt32 n = parts[p][1];
        if (n == 0) continue;
        Float32* d = ring + (size_t)parts[p][0] * kChannelCount;
        size_t samples = (size_t)n * kChannelCount;
        if (fmt == kSampleFormatFloat32) {
            memcpy(d, s, samples * sizeof(Float32));
        } else {
            for (size_t i = 0; i < samples; i++) d[i] = SampleToFloat(s + i * sampleBytes, fmt);
        }
        s += samples * sampleBytes;
    }
}

/* Copies frames out of the ring (converting to the physical format) and clears what was read,
   so that if nothing writes these slots again the next lap yields silence, not stale audio. */
static void Loopback_Read(Float64 sampleTime, UInt32 frames, void* dstBytes, UInt32 fmt)
{
    Float32* ring = gState.ring;
    if (dstBytes == NULL) return;
    const UInt32 sampleBytes = kSampleFormatBytes[fmt];
    UInt8* dst = (UInt8*)dstBytes;
    if (ring == NULL) { memset(dst, 0, (size_t)frames * kChannelCount * sampleBytes); return; }
    if (frames > kRingFrames) {          /* never expected; pad the excess with silence */
        size_t extra = (size_t)(frames - kRingFrames) * kChannelCount * sampleBytes;
        memset(dst + (size_t)kRingFrames * kChannelCount * sampleBytes, 0, extra);
        frames = kRingFrames;
    }
    UInt32 start = RingIndexForSampleTime(sampleTime);
    UInt32 first = kRingFrames - start;
    if (first > frames) first = frames;
    UInt32 parts[2][2] = { { start, first }, { 0, frames - first } };
    UInt8* d = dst;
    for (int p = 0; p < 2; p++) {
        UInt32 n = parts[p][1];
        if (n == 0) continue;
        Float32* s = ring + (size_t)parts[p][0] * kChannelCount;
        size_t samples = (size_t)n * kChannelCount;
        if (fmt == kSampleFormatFloat32) {
            memcpy(d, s, samples * sizeof(Float32));
        } else {
            for (size_t i = 0; i < samples; i++) FloatToSample(s[i], d + i * sampleBytes, fmt);
        }
        memset(s, 0, samples * sizeof(Float32));
        d += samples * sampleBytes;
    }
}

static OSStatus SB_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer)
{
    (void)inClientID; (void)ioSecondaryBuffer;
    if (!IsOurDriver(inDriver)) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (inIOCycleInfo == NULL) return kAudioHardwareIllegalOperationError;

    switch (inOperationID) {
        case kAudioServerPlugInIOOperationReadInput:
            if (inStreamObjectID != kObjectID_StreamInput) return kAudioHardwareBadObjectError;
            Loopback_Read(inIOCycleInfo->mInputTime.mSampleTime, inIOBufferFrameSize, ioMainBuffer, CurrentSampleFormat());
            break;
        case kAudioServerPlugInIOOperationWriteMix:
            if (inStreamObjectID != kObjectID_StreamOutput) return kAudioHardwareBadObjectError;
            Loopback_Write(inIOCycleInfo->mOutputTime.mSampleTime, inIOBufferFrameSize, ioMainBuffer, CurrentSampleFormat());
            break;
        default:
            break;
    }
    return kAudioHardwareNoError;
}
