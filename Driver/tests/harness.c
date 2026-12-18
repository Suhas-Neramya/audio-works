/*
 * harness.c — out-of-process test harness for SpatialBridge.driver.
 *
 * Loads the built bundle through CFPlugIn (which also validates the
 * Info.plist factory/type mapping), instantiates the AudioServerPlugIn driver
 * with a fake host, and exercises properties, IO and configuration changes.
 *
 * Usage: harness /path/to/SpatialBridge.driver
 */

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudio/AudioHardware.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define kDevice   2
#define kInStream 3
#define kOutStream 4
#define kVolume   5
#define kMute     6
#define kCh       16   /* default identity: Atmos 9.1.6 */
#define kRingFrames 65536u
#define kPeriod   16384u

static int gPass = 0, gFail = 0;

#define CHECK(cond, ...) do { \
    if (cond) { gPass++; printf("  [PASS] "); } else { gFail++; printf("  [FAIL] "); } \
    printf(__VA_ARGS__); printf("\n"); } while (0)

/* ---------------- fake host ---------------- */

typedef enum { kModeSynchronous, kModeDeferred } PerformMode;

static AudioServerPlugInDriverRef gDriver = NULL;
static PerformMode gPerformMode = kModeDeferred;
static int    gConfigRequests = 0;
static UInt64 gPendingAction = 0;
static bool   gHasPending = false;
static int    gPropChangedCalls = 0;
static AudioObjectID gLastChangedObject = 0;
static int    gStorageWrites = 0;

static OSStatus Host_PropertiesChanged(AudioServerPlugInHostRef h, AudioObjectID obj, UInt32 n, const AudioObjectPropertyAddress* a)
{
    (void)h; (void)n; (void)a;
    gPropChangedCalls++;
    gLastChangedObject = obj;
    return 0;
}

static OSStatus Host_CopyFromStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef* out)
{
    (void)h; (void)key;
    *out = NULL;
    return kAudioHardwareUnknownPropertyError; /* empty storage */
}

static OSStatus Host_WriteToStorage(AudioServerPlugInHostRef h, CFStringRef key, CFPropertyListRef data)
{
    (void)h; (void)key; (void)data;
    gStorageWrites++;
    return 0;
}

static OSStatus Host_DeleteFromStorage(AudioServerPlugInHostRef h, CFStringRef key)
{
    (void)h; (void)key;
    return 0;
}

static OSStatus Host_RequestConfigChange(AudioServerPlugInHostRef h, AudioObjectID dev, UInt64 action, void* info)
{
    (void)h;
    gConfigRequests++;
    if (gPerformMode == kModeSynchronous) {
        /* A host is allowed to perform the change immediately on this thread;
           this verifies the driver does not hold its lock while requesting. */
        return (*gDriver)->PerformDeviceConfigurationChange(gDriver, dev, action, info);
    }
    gPendingAction = action;
    gHasPending = true;
    return 0;
}

static AudioServerPlugInHostInterface gHost = {
    Host_PropertiesChanged,
    Host_CopyFromStorage,
    Host_WriteToStorage,
    Host_DeleteFromStorage,
    Host_RequestConfigChange,
};

/* ---------------- property helpers ---------------- */

static OSStatus GetProp(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope,
                        UInt32 qualSize, const void* qual, UInt32* ioSize, void* data)
{
    AudioObjectPropertyAddress a = { sel, scope, kAudioObjectPropertyElementMain };
    UInt32 inSize = *ioSize;
    return (*gDriver)->GetPropertyData(gDriver, obj, getpid(), &a, qualSize, qual, inSize, ioSize, data);
}

static OSStatus GetSize(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, UInt32* outSize)
{
    AudioObjectPropertyAddress a = { sel, scope, kAudioObjectPropertyElementMain };
    return (*gDriver)->GetPropertyDataSize(gDriver, obj, getpid(), &a, 0, NULL, outSize);
}

static OSStatus SetProp(AudioObjectID obj, AudioObjectPropertySelector sel, UInt32 size, const void* data)
{
    AudioObjectPropertyAddress a = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    return (*gDriver)->SetPropertyData(gDriver, obj, getpid(), &a, 0, NULL, size, data);
}

static UInt32 GetU32(AudioObjectID obj, AudioObjectPropertySelector sel, AudioObjectPropertyScope scope, OSStatus* err)
{
    UInt32 v = 0xDEADBEEF, sz = sizeof(v);
    *err = GetProp(obj, sel, scope, 0, NULL, &sz, &v);
    if (*err == 0 && sz != sizeof(v)) *err = -1;
    return v;
}

static Float64 GetF64(AudioObjectID obj, AudioObjectPropertySelector sel, OSStatus* err)
{
    Float64 v = -1;
    UInt32 sz = sizeof(v);
    *err = GetProp(obj, sel, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &v);
    return v;
}

static Float32 GetF32(AudioObjectID obj, AudioObjectPropertySelector sel, OSStatus* err)
{
    Float32 v = -1;
    UInt32 sz = sizeof(v);
    *err = GetProp(obj, sel, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &v);
    return v;
}

static bool StringPropEquals(AudioObjectID obj, AudioObjectPropertySelector sel, const char* expected, char* got, size_t gotLen)
{
    CFStringRef s = NULL;
    UInt32 sz = sizeof(s);
    got[0] = 0;
    OSStatus err = GetProp(obj, sel, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &s);
    if (err != 0 || s == NULL) { snprintf(got, gotLen, "<err %d>", (int)err); return false; }
    CFStringGetCString(s, got, (CFIndex)gotLen, kCFStringEncodingUTF8);
    CFRelease(s);
    return strcmp(got, expected) == 0;
}

static Float64 ReadNominalRate(void)
{
    OSStatus e;
    return GetF64(kDevice, kAudioDevicePropertyNominalSampleRate, &e);
}

/* ---------------- IO helpers ---------------- */

static AudioServerPlugInIOCycleInfo MakeCycle(UInt64 n, Float64 sampleTime, UInt32 frames)
{
    AudioServerPlugInIOCycleInfo c;
    memset(&c, 0, sizeof(c));
    c.mIOCycleCounter = n;
    c.mNominalIOBufferFrameSize = frames;
    c.mInputTime.mSampleTime = sampleTime;
    c.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    c.mOutputTime.mSampleTime = sampleTime;
    c.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    return c;
}

static OSStatus DoOp(UInt32 op, AudioObjectID stream, Float64 t, UInt32 frames, Float32* buf)
{
    static UInt64 cycle = 1;
    AudioServerPlugInIOCycleInfo c = MakeCycle(cycle++, t, frames);
    OSStatus e = (*gDriver)->BeginIOOperation(gDriver, kDevice, 1, op, frames, &c);
    if (e) return e;
    e = (*gDriver)->DoIOOperation(gDriver, kDevice, stream, 1, op, frames, &c, buf, NULL);
    if (e) return e;
    return (*gDriver)->EndIOOperation(gDriver, kDevice, 1, op, frames, &c);
}

static void FillSignal(Float32* buf, UInt32 frames, Float64 t0)
{
    for (UInt32 f = 0; f < frames; f++)
        for (UInt32 c = 0; c < kCh; c++)
            buf[f * kCh + c] = (Float32)(0.5 * sin(0.01 * (t0 + f) * (c + 1)) + 0.001 * (c + 1));
}

static bool AllZero(const Float32* buf, size_t n)
{
    for (size_t i = 0; i < n; i++) if (buf[i] != 0.0f) return false;
    return true;
}

/* ---------------- identity presets (must match configure-identity.sh) ---------------- */

typedef struct {
    const char* preset;
    const char* name;
    const char* manufacturer;
    const char* modelUID;
    UInt32      transport;
    UInt32      channels;
    UInt32      terminal;
    UInt32      dataSource;      /* 0 = no data-source properties */
    const char* dataSourceName;
    const AudioChannelLabel* labels;   /* explicit SBChannelLabels, or NULL = 7.1.4 / 9.1.6 tables */
} Identity;

/* atmos_max: 9.1.6 + Lc Rc Cs Vhc Ts Tbc (raw label values, see configure-identity.sh) */
static const AudioChannelLabel kAtmosMaxLabels[22] = {
    1, 2, 3, 4, 5, 6, 33, 34, 35, 36, 13, 15, 49, 51, 52, 54,   /* 9.1.6 */
    7, 8, 9, 14, 12, 17                                          /* Lc Rc Cs Vhc Ts Tbc */
};

static const Identity kIdentities[] = {
    { "default",       "Audio Works",            "Audio Works", "SpatialBridge:Model", 'virt', 16, 'spkr', 0,      NULL, NULL },
    { "airpods",       "AirPods Pro",               "Apple Inc.",     "200E 4C",             'blue',  2, 'hdph', 0,      NULL, NULL },
    { "builtin",       "MacBook Pro Speakers",      "Apple Inc.",     "Speaker",             'bltn',  2, 'spkr', 'ispk', "MacBook Pro Speakers", NULL },
    { "headphones714", "Audio Works Headphones", "Audio Works", "SpatialBridge:Model", 'virt', 12, 'hdph', 0,      NULL, NULL },
    { "atmos916",      "Audio Works",            "Audio Works", "SpatialBridge:Model", 'virt', 16, 'spkr', 0,      NULL, NULL },
    { "atmos714",      "Audio Works",            "Audio Works", "SpatialBridge:Model", 'virt', 12, 'spkr', 0,      NULL, NULL },
    { "atmos_max",     "Audio Works",            "Audio Works", "SpatialBridge:Model", 'virt', 22, 'spkr', 0,      NULL, kAtmosMaxLabels },
};

static const char* FourCC(UInt32 v, char* buf)
{
    buf[0] = (char)(v >> 24); buf[1] = (char)(v >> 16); buf[2] = (char)(v >> 8); buf[3] = (char)v; buf[4] = 0;
    return buf;
}

static void RunIdentityChecks(const Identity* id)
{
    printf("\n[Identity: %s]\n", id->preset);
    char s[256], a[8], b[8];
    OSStatus err;
    UInt32 N = id->channels;

    CHECK(StringPropEquals(kDevice, kAudioObjectPropertyName, id->name, s, sizeof(s)), "Name = \"%s\"", s);
    CHECK(StringPropEquals(kDevice, kAudioObjectPropertyManufacturer, id->manufacturer, s, sizeof(s)), "Manufacturer = \"%s\"", s);
    CHECK(StringPropEquals(kAudioObjectPlugInObject, kAudioObjectPropertyManufacturer, id->manufacturer, s, sizeof(s)), "PlugIn Manufacturer = \"%s\"", s);
    CHECK(StringPropEquals(kDevice, kAudioDevicePropertyModelUID, id->modelUID, s, sizeof(s)), "ModelUID = \"%s\"", s);
    CHECK(StringPropEquals(kDevice, kAudioDevicePropertyDeviceUID, "SpatialBridge:Atmos714:0", s, sizeof(s)), "DeviceUID = \"%s\"", s);
    CFStringRef uid = CFSTR("SpatialBridge:Atmos714:0");
    AudioObjectID dev = 0; UInt32 sz = sizeof(dev);
    err = GetProp(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, sizeof(uid), &uid, &sz, &dev);
    CHECK(err == 0 && dev == kDevice, "TranslateUIDToDevice -> %u", dev);
    UInt32 v = GetU32(kDevice, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &err);
    CHECK(err == 0 && v == id->transport, "TransportType = '%s' (expected '%s')", FourCC(v, a), FourCC(id->transport, b));
    v = GetU32(kDevice, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, &err);
    CHECK(err == 0 && v == 0, "IsHidden = 0");

    v = GetU32(kOutStream, kAudioStreamPropertyTerminalType, kAudioObjectPropertyScopeGlobal, &err);
    CHECK(err == 0 && v == id->terminal, "output TerminalType = '%s' (expected '%s')", FourCC(v, a), FourCC(id->terminal, b));
    v = GetU32(kInStream, kAudioStreamPropertyTerminalType, kAudioObjectPropertyScopeGlobal, &err);
    CHECK(err == 0 && v == kAudioStreamTerminalTypeLine, "input TerminalType = 'line'");

    /* channel count on both streams */
    AudioObjectID streams[2] = { kInStream, kOutStream };
    for (int i = 0; i < 2; i++) {
        AudioStreamBasicDescription vf, pf; sz = sizeof(vf);
        GetProp(streams[i], kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &vf);
        sz = sizeof(pf);
        GetProp(streams[i], kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &pf);
        AudioStreamRangedDescription rd[64]; sz = sizeof(rd);
        GetProp(streams[i], kAudioStreamPropertyAvailablePhysicalFormats, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, rd);
        /* Only the default identity offers a second layout (7.1.4 after 9.1.6); presets are fixed. */
        bool switchable = strcmp(id->preset, "default") == 0;
        UInt32 entries = switchable ? 48 : 24;
        bool ok = vf.mChannelsPerFrame == N && pf.mChannelsPerFrame == N && vf.mBytesPerFrame == N * 4 &&
                  vf.mBytesPerPacket == N * 4 && sz == entries * sizeof(AudioStreamRangedDescription);
        for (UInt32 k = 0; ok && k < entries; k++) {
            UInt32 want = k < 24 ? N : 12;
            ok = rd[k].mFormat.mChannelsPerFrame == want && rd[k].mFormat.mBytesPerFrame == want * (rd[k].mFormat.mBitsPerChannel / 8);
        }
        CHECK(ok, "%s stream: %u channels (virtual, physical, available formats: %u entries%s)", i == 0 ? "input" : "output",
              vf.mChannelsPerFrame, (unsigned)(sz / sizeof(AudioStreamRangedDescription)), switchable ? ", second half 12 ch" : ", fixed layout");
    }

    /* layout = first N of the 7.1.4 descriptions, or the 9.1.6 descriptions for 16 channels */
    static const AudioChannelLabel all714[12] = {
        kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
        kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
        kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
        kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight,
        kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear,
    };
    /* Atmos 9.1.6 as raw label values (independent of the SDK enum names):
       L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr */
    static const AudioChannelLabel all916[16] = { 1, 2, 3, 4, 5, 6, 33, 34, 35, 36, 13, 15, 49, 51, 52, 54 };
    const AudioChannelLabel* all = id->labels ? id->labels : (N == 16) ? all916 : all714;
    const char* layoutName = id->labels ? "SBChannelLabels" : (N == 16) ? "9.1.6" : "7.1.4";
    AudioObjectPropertyScope scopes[2] = { kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput };
    for (int si = 0; si < 2; si++) {
        UInt32 need = 0;
        GetSize(kDevice, kAudioDevicePropertyPreferredChannelLayout, scopes[si], &need);
        UInt32 expect = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + N * sizeof(AudioChannelDescription));
        UInt8 buf[1024] = {0};   /* room for 32 descriptions (652 bytes) */
        sz = sizeof(buf);
        err = GetProp(kDevice, kAudioDevicePropertyPreferredChannelLayout, scopes[si], 0, NULL, &sz, buf);
        AudioChannelLayout* L = (AudioChannelLayout*)buf;
        bool ok = err == 0 && need == expect && sz == expect &&
                  L->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions && L->mNumberChannelDescriptions == N;
        for (UInt32 i = 0; ok && i < N; i++) ok = L->mChannelDescriptions[i].mChannelLabel == all[i];
        printf("         labels(%s):", si == 0 ? "out" : "in");
        for (UInt32 i = 0; err == 0 && i < L->mNumberChannelDescriptions && i < 32; i++) printf(" %u", L->mChannelDescriptions[i].mChannelLabel);
        printf("\n");
        CHECK(ok, "PreferredChannelLayout(%s): UseChannelDescriptions with %u descriptions (first %u of %s)",
              si == 0 ? "output" : "input", L->mNumberChannelDescriptions, N, layoutName);
    }

    /* data source */
    AudioObjectPropertySelector dsSel[3] = { kAudioDevicePropertyDataSource, kAudioDevicePropertyDataSources, kAudioDevicePropertyDataSourceNameForIDCFString };
    if (id->dataSource == 0) {
        bool none = true;
        for (int i = 0; i < 3; i++) {
            for (int si = 0; si < 2; si++) {
                AudioObjectPropertyAddress ad = { dsSel[i], scopes[si], kAudioObjectPropertyElementMain };
                if ((*gDriver)->HasProperty(gDriver, kDevice, getpid(), &ad)) none = false;
            }
            UInt32 dummy[8]; sz = sizeof(dummy);
            if (GetProp(kDevice, dsSel[i], kAudioObjectPropertyScopeOutput, 0, NULL, &sz, dummy) != kAudioHardwareUnknownPropertyError) none = false;
        }
        CHECK(none, "no SBDataSource: DataSource/DataSources/DataSourceNameForIDCFString not reported");
    } else {
        AudioObjectPropertyAddress ad = { kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
        bool has = true;
        for (int i = 0; i < 3; i++) { ad.mSelector = dsSel[i]; if (!(*gDriver)->HasProperty(gDriver, kDevice, getpid(), &ad)) has = false; }
        CHECK(has, "HasProperty(output scope) true for DataSource, DataSources, DataSourceNameForIDCFString");
        ad.mSelector = kAudioDevicePropertyDataSource; ad.mScope = kAudioObjectPropertyScopeInput;
        CHECK(!(*gDriver)->HasProperty(gDriver, kDevice, getpid(), &ad), "DataSource not reported on input scope");
        ad.mScope = kAudioObjectPropertyScopeOutput;
        Boolean settable = true;
        err = (*gDriver)->IsPropertySettable(gDriver, kDevice, getpid(), &ad, &settable);
        CHECK(err == 0 && !settable, "DataSource is read-only");

        v = GetU32(kDevice, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput, &err);
        CHECK(err == 0 && v == id->dataSource, "DataSource = '%s'", FourCC(v, a));
        UInt32 list[4] = {0}; sz = sizeof(list);
        err = GetProp(kDevice, kAudioDevicePropertyDataSources, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, list);
        CHECK(err == 0 && sz == sizeof(UInt32) && list[0] == id->dataSource, "DataSources = ['%s'] (count %u)", FourCC(list[0], a), sz / 4);

        UInt32 srcID = id->dataSource;
        CFStringRef name = NULL;
        AudioValueTranslation t = { &srcID, sizeof(srcID), &name, sizeof(name) };
        sz = sizeof(t);
        err = GetProp(kDevice, kAudioDevicePropertyDataSourceNameForIDCFString, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, &t);
        s[0] = 0;
        if (err == 0 && name) { CFStringGetCString(name, s, sizeof(s), kCFStringEncodingUTF8); CFRelease(name); }
        CHECK(err == 0 && strcmp(s, id->dataSourceName) == 0, "DataSourceNameForIDCFString('%s') = \"%s\"", FourCC(srcID, a), s);
        UInt32 badID = 'zzzz'; name = NULL;
        AudioValueTranslation t2 = { &badID, sizeof(badID), &name, sizeof(name) };
        sz = sizeof(t2);
        err = GetProp(kDevice, kAudioDevicePropertyDataSourceNameForIDCFString, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, &t2);
        CHECK(err != 0 && name == NULL, "name translation for unknown ID rejected");
        AudioValueTranslation t3 = { NULL, 0, &name, sizeof(name) };
        sz = sizeof(t3);
        err = GetProp(kDevice, kAudioDevicePropertyDataSourceNameForIDCFString, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, &t3);
        CHECK(err == kAudioHardwareBadPropertySizeError, "malformed translation (NULL input) -> bad size, no crash");
    }

    /* formats: N-channel accepted, other channel counts rejected (the default identity also
       accepts 12 channels: its layout is switchable, covered by the [Layout switch] section) */
    bool layoutSwitchable = strcmp(id->preset, "default") == 0;
    {
        static const UInt32 wrong[] = { 1, 2, 6, 8, 12, 14, 16, 22, 24, 32, 33 };
        AudioStreamBasicDescription f; sz = sizeof(f);
        GetProp(kOutStream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f);
        bool rejected = true;
        char list[96] = "";
        for (size_t k = 0; k < sizeof(wrong) / sizeof(wrong[0]); k++) {
            if (wrong[k] == N) continue;
            if (layoutSwitchable && wrong[k] == 12) continue;
            AudioStreamBasicDescription w = f;
            w.mChannelsPerFrame = wrong[k]; w.mBytesPerFrame = w.mBytesPerPacket = wrong[k] * 4;
            AudioObjectID ss[2] = { kOutStream, kInStream };
            for (int si = 0; si < 2; si++) {
                OSStatus e = SetProp(ss[si], kAudioStreamPropertyVirtualFormat, sizeof(w), &w);
                if (e != kAudioDeviceUnsupportedFormatError) rejected = false;
                e = SetProp(ss[si], kAudioStreamPropertyPhysicalFormat, sizeof(w), &w);
                if (e != kAudioDeviceUnsupportedFormatError) rejected = false;
            }
            char t[8]; snprintf(t, sizeof(t), " %u", wrong[k]); strlcat(list, t, sizeof(list));
        }
        CHECK(rejected, "wrong channel counts rejected (virtual+physical, both streams) on %u-channel device:%s", N, list);
    }
    if (N != 12) {
        AudioStreamBasicDescription f; sz = sizeof(f);
        GetProp(kOutStream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f);
        AudioStreamBasicDescription f12 = f;
        f12.mChannelsPerFrame = 12; f12.mBytesPerFrame = f12.mBytesPerPacket = 48;
        if (!layoutSwitchable) {
            err = SetProp(kOutStream, kAudioStreamPropertyVirtualFormat, sizeof(f12), &f12);
            CHECK(err == kAudioDeviceUnsupportedFormatError, "12-channel format rejected on %u-channel device (fixed layout)", N);
        }
        gPerformMode = kModeSynchronous;
        f.mSampleRate = 96000;
        err = SetProp(kOutStream, kAudioStreamPropertyVirtualFormat, sizeof(f), &f);
        CHECK(err == 0 && ReadNominalRate() == 96000.0, "%u-channel format @96000 accepted -> rate %.0f", N, ReadNominalRate());
        Float64 r = 48000;
        SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
    }

    /* N-channel loopback */
    (*gDriver)->StartIO(gDriver, kDevice, 1);
    const UInt32 frames = 512;
    Float32* out = (Float32*)calloc(frames * N, sizeof(Float32));
    Float32* in  = (Float32*)calloc(frames * N, sizeof(Float32));
    for (UInt32 i = 0; i < frames * N; i++) out[i] = (Float32)sin(0.001 * i) * 0.5f + (Float32)(i % N) * 0.01f;
    Float64 T = 65536.0 - 100;   /* crosses the ring end */
    DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, T, frames, out);
    DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T, frames, in);
    CHECK(memcmp(out, in, frames * N * sizeof(Float32)) == 0, "%u-channel loopback (across ring wrap) bit-identical", N);
    (*gDriver)->StopIO(gDriver, kDevice, 1);
    free(out); free(in);
}

/* ---------------- main ---------------- */

int main(int argc, char** argv)
{
    if (argc < 2) { fprintf(stderr, "usage: %s /path/to/SpatialBridge.driver [default|airpods|builtin|headphones714|atmos916|atmos714|atmos_max]\n", argv[0]); return 2; }
    const char* presetName = argc >= 3 ? argv[2] : "default";
    const Identity* identity = NULL;
    for (size_t i = 0; i < sizeof(kIdentities) / sizeof(kIdentities[0]); i++)
        if (strcmp(kIdentities[i].preset, presetName) == 0) identity = &kIdentities[i];
    if (!identity) { fprintf(stderr, "unknown preset %s\n", presetName); return 2; }
    printf("Audio Works driver harness\nBundle: %s\nExpected identity: %s\n\n", argv[1], presetName);

    /* ---------- 1. Load via CFPlugIn ---------- */
    printf("[Load]\n");
    CFStringRef path = CFStringCreateWithCString(NULL, argv[1], kCFStringEncodingUTF8);
    CFURLRef url = CFURLCreateWithFileSystemPath(NULL, path, kCFURLPOSIXPathStyle, true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    CHECK(plugin != NULL, "CFPlugInCreate on bundle");
    if (!plugin) goto done;

    CFBundleRef bundle = CFPlugInGetBundle(plugin);
    CFStringRef bid = bundle ? CFBundleGetIdentifier(bundle) : NULL;
    CHECK(bid && CFStringCompare(bid, CFSTR("dev.spatialbridge.driver"), 0) == kCFCompareEqualTo, "bundle identifier is dev.spatialbridge.driver");

    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    CFIndex nf = factories ? CFArrayGetCount(factories) : 0;
    CHECK(nf == 1, "Info.plist maps kAudioServerPlugInTypeUUID to exactly one factory (%ld)", (long)nf);
    if (nf < 1) goto done;
    CFUUIDRef factory = (CFUUIDRef)CFArrayGetValueAtIndex(factories, 0);

    IUnknownVTbl** iunknown = (IUnknownVTbl**)CFPlugInInstanceCreate(NULL, factory, kAudioServerPlugInTypeUUID);
    CHECK(iunknown != NULL, "factory function instantiated the driver");
    if (!iunknown) goto done;

    HRESULT hr = (*iunknown)->QueryInterface(iunknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID), (LPVOID*)&gDriver);
    CHECK(hr == S_OK && gDriver != NULL, "QueryInterface(kAudioServerPlugInDriverInterfaceUUID)");
    (*iunknown)->Release(iunknown);
    if (!gDriver) goto done;

    void* bogus = NULL;
    hr = (*gDriver)->QueryInterface(gDriver, CFUUIDGetUUIDBytes(kAudioServerPlugInTypeUUID), &bogus);
    CHECK(hr == E_NOINTERFACE && bogus == NULL, "QueryInterface rejects unknown interface");

    OSStatus err = (*gDriver)->Initialize(gDriver, &gHost);
    CHECK(err == 0, "Initialize with fake host (err=%d)", (int)err);

    RunIdentityChecks(identity);
    if (strcmp(presetName, "default") != 0) goto done;   /* full suite below assumes the default identity */

    /* ---------- 2. PlugIn ---------- */
    printf("\n[PlugIn]\n");
    {
        AudioObjectID list[4] = {0};
        UInt32 sz = sizeof(list);
        err = GetProp(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, list);
        CHECK(err == 0 && sz == sizeof(AudioObjectID) && list[0] == kDevice, "DeviceList = [%u] (count %u)", list[0], sz / 4);

        AudioClassID cls = 0; sz = sizeof(cls);
        GetProp(kAudioObjectPlugInObject, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &cls);
        CHECK(cls == kAudioPlugInClassID, "PlugIn class is kAudioPlugInClassID");

        CFStringRef uid = CFSTR("SpatialBridge:Atmos714:0");
        AudioObjectID dev = 0; sz = sizeof(dev);
        err = GetProp(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, sizeof(uid), &uid, &sz, &dev);
        CHECK(err == 0 && dev == kDevice, "TranslateUIDToDevice(valid UID) -> %u", dev);
        CFStringRef bad = CFSTR("nope");
        dev = 99; sz = sizeof(dev);
        err = GetProp(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, sizeof(bad), &bad, &sz, &dev);
        CHECK(err == 0 && dev == kAudioObjectUnknown, "TranslateUIDToDevice(unknown UID) -> kAudioObjectUnknown");

        char s[256];
        bool ok = StringPropEquals(kAudioObjectPlugInObject, kAudioPlugInPropertyResourceBundle, "", s, sizeof(s));
        CHECK(ok, "ResourceBundle is empty string");
    }

    /* ---------- 3. Device ---------- */
    printf("\n[Device]\n");
    {
        char s[256];
        CHECK(StringPropEquals(kDevice, kAudioObjectPropertyName, "Audio Works", s, sizeof(s)), "Name = \"%s\"", s);
        CHECK(StringPropEquals(kDevice, kAudioObjectPropertyManufacturer, "Audio Works", s, sizeof(s)), "Manufacturer = \"%s\"", s);
        CHECK(StringPropEquals(kDevice, kAudioDevicePropertyDeviceUID, "SpatialBridge:Atmos714:0", s, sizeof(s)), "DeviceUID = \"%s\"", s);
        CHECK(StringPropEquals(kDevice, kAudioDevicePropertyModelUID, "SpatialBridge:Model", s, sizeof(s)), "ModelUID = \"%s\"", s);

        UInt32 v = GetU32(kDevice, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &err);
        CHECK(err == 0 && v == kAudioDeviceTransportTypeVirtual, "TransportType = virtual");
        v = GetU32(kDevice, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, &err);
        CHECK(err == 0 && v == 0, "IsHidden = 0");
        v = GetU32(kDevice, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, &err);
        CHECK(err == 0 && v == 1, "DeviceIsAlive = 1");
        v = GetU32(kDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput, &err);
        CHECK(err == 0 && v == 1, "CanBeDefaultDevice(output) = 1");
        v = GetU32(kDevice, kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeInput, &err);
        CHECK(err == 0 && v == 0, "CanBeDefaultDevice(input) = 0");
        v = GetU32(kDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeOutput, &err);
        CHECK(err == 0 && v == 1, "CanBeDefaultSystemDevice(output) = 1");
        v = GetU32(kDevice, kAudioDevicePropertyDeviceCanBeDefaultSystemDevice, kAudioObjectPropertyScopeInput, &err);
        CHECK(err == 0 && v == 0, "CanBeDefaultSystemDevice(input) = 0");
        v = GetU32(kDevice, kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal, &err);
        CHECK(err == 0 && v == kPeriod, "ZeroTimeStampPeriod = %u", v);
        v = GetU32(kDevice, kAudioDevicePropertyClockIsStable, kAudioObjectPropertyScopeGlobal, &err);
        CHECK(err == 0 && v == 1, "ClockIsStable = 1");

        AudioObjectID ids[8]; UInt32 sz = sizeof(ids);
        err = GetProp(kDevice, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, ids);
        CHECK(err == 0 && sz == 2 * sizeof(AudioObjectID) && ids[0] == kInStream && ids[1] == kOutStream, "Streams(global) = [%u, %u]", ids[0], ids[1]);
        sz = sizeof(ids);
        err = GetProp(kDevice, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, 0, NULL, &sz, ids);
        CHECK(err == 0 && sz == sizeof(AudioObjectID) && ids[0] == kInStream, "Streams(input) = [%u]", ids[0]);
        sz = sizeof(ids);
        err = GetProp(kDevice, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, ids);
        CHECK(err == 0 && sz == sizeof(AudioObjectID) && ids[0] == kOutStream, "Streams(output) = [%u]", ids[0]);
        sz = sizeof(ids);
        err = GetProp(kDevice, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, ids);
        CHECK(err == 0 && sz == 4 * sizeof(AudioObjectID), "OwnedObjects(global) count = %u", sz / 4);
        sz = sizeof(ids);
        err = GetProp(kDevice, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, ids);
        CHECK(err == 0 && sz == 2 * sizeof(AudioObjectID) && ids[0] == kVolume && ids[1] == kMute, "ControlList = [%u, %u]", ids[0], ids[1]);

        Float64 rate = ReadNominalRate();
        CHECK(rate == 48000.0, "NominalSampleRate = %.0f", rate);

        AudioValueRange ranges[8]; sz = sizeof(ranges);
        err = GetProp(kDevice, kAudioDevicePropertyAvailableNominalSampleRates, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, ranges);
        bool ok = (err == 0 && sz == 6 * sizeof(AudioValueRange) &&
                   ranges[0].mMinimum == 44100 && ranges[1].mMinimum == 48000 &&
                   ranges[2].mMinimum == 88200 && ranges[3].mMinimum == 96000 &&
                   ranges[4].mMinimum == 176400 && ranges[5].mMinimum == 192000);
        CHECK(ok, "AvailableNominalSampleRates = {44100, 48000, 88200, 96000, 176400, 192000}");

        UInt32 pair[2] = {0, 0}; sz = sizeof(pair);
        err = GetProp(kDevice, kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, pair);
        CHECK(err == 0 && pair[0] == 1 && pair[1] == 2, "PreferredChannelsForStereo = {%u, %u}", pair[0], pair[1]);

        /* 9.1.6: L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr */
        static const AudioChannelLabel expected[kCh] = {
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
            kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
            kAudioChannelLabel_LeftWide, kAudioChannelLabel_RightWide,
            kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight,
            kAudioChannelLabel_LeftTopMiddle, kAudioChannelLabel_RightTopMiddle,
            kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear,
        };
        AudioObjectPropertyScope scopes[2] = { kAudioObjectPropertyScopeOutput, kAudioObjectPropertyScopeInput };
        for (int si = 0; si < 2; si++) {
            UInt32 need = 0;
            err = GetSize(kDevice, kAudioDevicePropertyPreferredChannelLayout, scopes[si], &need);
            UInt32 expectSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + kCh * sizeof(AudioChannelDescription));
            AudioChannelLayout* layout = (AudioChannelLayout*)calloc(1, need ? need : 1);
            sz = need;
            OSStatus err2 = GetProp(kDevice, kAudioDevicePropertyPreferredChannelLayout, scopes[si], 0, NULL, &sz, layout);
            bool labelsOK = (err == 0 && err2 == 0 && need == expectSize && sz == expectSize &&
                             layout->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions &&
                             layout->mNumberChannelDescriptions == kCh);
            if (labelsOK)
                for (UInt32 i = 0; i < kCh; i++)
                    if (layout->mChannelDescriptions[i].mChannelLabel != expected[i]) labelsOK = false;
            printf("         labels(%s):", si == 0 ? "out" : "in");
            if (err2 == 0) for (UInt32 i = 0; i < layout->mNumberChannelDescriptions && i < kCh; i++) printf(" %u", layout->mChannelDescriptions[i].mChannelLabel);
            printf("\n");
            CHECK(labelsOK, "PreferredChannelLayout(%s scope): UseChannelDescriptions, 16 descs in 9.1.6 order (size %u)",
                  si == 0 ? "output" : "input", need);
            free(layout);
        }
    }

    /* ---------- 4. Streams ---------- */
    printf("\n[Streams]\n");
    {
        AudioObjectID streams[2] = { kInStream, kOutStream };
        for (int i = 0; i < 2; i++) {
            const char* nm = i == 0 ? "input" : "output";
            UInt32 dir = GetU32(streams[i], kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal, &err);
            CHECK(err == 0 && dir == (i == 0 ? 1u : 0u), "%s stream Direction = %u", nm, dir);
            UInt32 start = GetU32(streams[i], kAudioStreamPropertyStartingChannel, kAudioObjectPropertyScopeGlobal, &err);
            CHECK(err == 0 && start == 1, "%s stream StartingChannel = 1", nm);
            UInt32 active = GetU32(streams[i], kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, &err);
            CHECK(err == 0 && active == 1, "%s stream IsActive = 1", nm);

            AudioStreamBasicDescription f[2]; UInt32 sz = sizeof(f[0]);
            GetProp(streams[i], kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f[0]);
            sz = sizeof(f[1]);
            GetProp(streams[i], kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f[1]);
            bool ok = true;
            for (int k = 0; k < 2; k++) {
                ok = ok && f[k].mFormatID == kAudioFormatLinearPCM && f[k].mChannelsPerFrame == kCh &&
                     f[k].mBitsPerChannel == 32 && f[k].mBytesPerFrame == kCh * 4 && f[k].mFramesPerPacket == 1 &&
                     (f[k].mFormatFlags & kAudioFormatFlagIsFloat) && (f[k].mFormatFlags & kAudioFormatFlagIsPacked) &&
                     !(f[k].mFormatFlags & kAudioFormatFlagIsNonInterleaved) && f[k].mSampleRate == 48000.0;
            }
            CHECK(ok, "%s stream virtual+physical format: %u ch, 32-bit float, packed, interleaved, 48000 Hz", nm, f[0].mChannelsPerFrame);

            AudioStreamRangedDescription rd[64]; sz = sizeof(rd);
            err = GetProp(streams[i], kAudioStreamPropertyAvailablePhysicalFormats, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, rd);
            /* per layout (9.1.6 then 7.1.4): 6 rates x {float32, int32, int24, int16}, highest quality first within each rate */
            bool pok = (err == 0 && sz == 48 * sizeof(AudioStreamRangedDescription));
            static const UInt32 bits[4] = { 32, 32, 24, 16 };
            static const Float64 rates[6] = { 44100, 48000, 88200, 96000, 176400, 192000 };
            for (UInt32 k = 0; pok && k < 48; k++) {
                const AudioStreamBasicDescription* d = &rd[k].mFormat;
                UInt32 j = k % 24, ch = k < 24 ? kCh : 12;
                bool isFloat = (d->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
                pok = d->mSampleRate == rates[j / 4] && rd[k].mSampleRateRange.mMinimum == rates[j / 4] &&
                      d->mBitsPerChannel == bits[j % 4] && isFloat == (j % 4 == 0) &&
                      (isFloat || (d->mFormatFlags & kAudioFormatFlagIsSignedInteger)) &&
                      (d->mFormatFlags & kAudioFormatFlagIsPacked) && d->mChannelsPerFrame == ch && d->mBytesPerFrame == ch * bits[j % 4] / 8;
            }
            CHECK(pok, "%s stream AvailablePhysicalFormats = {16 ch, 12 ch} x 6 rates x {32f, 32i, 24i, 16i} (%u entries)", nm, (unsigned)(sz / sizeof(AudioStreamRangedDescription)));
            sz = sizeof(rd);
            err = GetProp(streams[i], kAudioStreamPropertyAvailableVirtualFormats, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, rd);
            bool vok = (err == 0 && sz == 12 * sizeof(AudioStreamRangedDescription));
            for (UInt32 k = 0; vok && k < 12; k++)
                vok = (rd[k].mFormat.mFormatFlags & kAudioFormatFlagIsFloat) && rd[k].mFormat.mBitsPerChannel == 32 && rd[k].mFormat.mChannelsPerFrame == (k < 6 ? kCh : 12u);
            CHECK(vok, "%s stream AvailableVirtualFormats = {16 ch, 12 ch} x 6 rates, all 32-bit float (%u entries)", nm, (unsigned)(sz / sizeof(AudioStreamRangedDescription)));
        }
    }

    /* ---------- 5. Controls ---------- */
    printf("\n[Controls]\n");
    {
        AudioClassID cls = 0; UInt32 sz = sizeof(cls);
        GetProp(kVolume, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &cls);
        CHECK(cls == kAudioVolumeControlClassID, "volume control class = kAudioVolumeControlClassID");
        sz = sizeof(cls);
        GetProp(kMute, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &cls);
        CHECK(cls == kAudioMuteControlClassID, "mute control class = kAudioMuteControlClassID");
        UInt32 scope = GetU32(kVolume, kAudioControlPropertyScope, kAudioObjectPropertyScopeGlobal, &err);
        CHECK(err == 0 && scope == kAudioObjectPropertyScopeOutput, "volume control scope = output");

        Float32 vol = GetF32(kVolume, kAudioLevelControlPropertyScalarValue, &err);
        CHECK(err == 0 && vol == 1.0f, "volume scalar default = %.2f", vol);
        Float32 db = GetF32(kVolume, kAudioLevelControlPropertyDecibelValue, &err);
        CHECK(err == 0 && db == 0.0f, "volume dB default = %.2f", db);
        AudioValueRange r; sz = sizeof(r);
        err = GetProp(kVolume, kAudioLevelControlPropertyDecibelRange, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &r);
        CHECK(err == 0 && r.mMinimum == -64.0 && r.mMaximum == 0.0, "dB range = [%.0f, %.0f]", r.mMinimum, r.mMaximum);

        Float32 conv = 0.5f; sz = sizeof(conv);
        err = GetProp(kVolume, kAudioLevelControlPropertyConvertScalarToDecibels, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &conv);
        Float32 back = conv; sz = sizeof(back);
        OSStatus err2 = GetProp(kVolume, kAudioLevelControlPropertyConvertDecibelsToScalar, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &back);
        CHECK(err == 0 && err2 == 0 && fabsf(back - 0.5f) < 1e-4f, "scalar 0.5 -> %.3f dB -> scalar %.4f (round trip)", conv, back);

        Boolean settable = false;
        AudioObjectPropertyAddress a = { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        err = (*gDriver)->IsPropertySettable(gDriver, kVolume, getpid(), &a, &settable);
        CHECK(err == 0 && settable, "volume scalar is settable");

        int before = gPropChangedCalls;
        Float32 half = 0.5f;
        err = SetProp(kVolume, kAudioLevelControlPropertyScalarValue, sizeof(half), &half);
        vol = GetF32(kVolume, kAudioLevelControlPropertyScalarValue, &err2);
        CHECK(err == 0 && vol == 0.5f && gPropChangedCalls == before + 1 && gLastChangedObject == kVolume,
              "set volume 0.5 -> reads %.2f, PropertiesChanged fired", vol);
        Float32 one = 1.0f;
        SetProp(kVolume, kAudioLevelControlPropertyScalarValue, sizeof(one), &one);
    }

    /* ---------- 6. Validation / robustness ---------- */
    printf("\n[Robustness]\n");
    {
        UInt32 tiny = 0; UInt32 sz = 2;
        err = GetProp(kDevice, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &tiny);
        CHECK(err == kAudioHardwareBadPropertySizeError, "too-small buffer -> kAudioHardwareBadPropertySizeError");
        UInt8 small[16]; sz = sizeof(small);
        err = GetProp(kDevice, kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, small);
        CHECK(err == kAudioHardwareBadPropertySizeError, "too-small channel layout buffer -> kAudioHardwareBadPropertySizeError");
        UInt32 junk = 0; sz = sizeof(junk);
        err = GetProp(kDevice, 'zzzz', kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &junk);
        CHECK(err == kAudioHardwareUnknownPropertyError, "unknown selector -> kAudioHardwareUnknownPropertyError");
        sz = sizeof(junk);
        err = GetProp(77, kAudioObjectPropertyClass, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &junk);
        CHECK(err == kAudioHardwareBadObjectError, "unknown object -> kAudioHardwareBadObjectError");
        AudioObjectPropertyAddress a = { 'zzzz', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        CHECK(!(*gDriver)->HasProperty(gDriver, kDevice, getpid(), &a), "HasProperty(unknown) = false");
        Float32 f = 48000;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(f), &f);
        CHECK(err == kAudioHardwareBadPropertySizeError, "set NominalSampleRate with Float32 size -> bad size");
        UInt32 v = 1;
        err = SetProp(kDevice, kAudioDevicePropertyTransportType, sizeof(v), &v);
        CHECK(err != 0, "set read-only property rejected (err=%d)", (int)err);
        CFStringRef uid = CFSTR("x");
        AudioObjectID dev = 0; sz = sizeof(dev);
        err = GetProp(kAudioObjectPlugInObject, kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &dev);
        (void)uid;
        CHECK(err == kAudioHardwareBadPropertySizeError, "TranslateUIDToDevice without qualifier -> bad size");
    }

    /* ---------- 7. IO ---------- */
    printf("\n[IO]\n");
    {
        AudioServerPlugInClientInfo ci = { 1, getpid(), true, CFSTR("dev.spatialbridge.harness") };
        err = (*gDriver)->AddDeviceClient(gDriver, kDevice, &ci);
        CHECK(err == 0, "AddDeviceClient");
        err = (*gDriver)->StartIO(gDriver, kDevice, 1);
        CHECK(err == 0, "StartIO");
        OSStatus e2;
        UInt32 running = GetU32(kDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, &e2);
        CHECK(running == 1, "DeviceIsRunning = 1 after StartIO");

        Boolean will = false, inPlace = false;
        (*gDriver)->WillDoIOOperation(gDriver, kDevice, 1, kAudioServerPlugInIOOperationWriteMix, &will, &inPlace);
        CHECK(will && inPlace, "WillDoIOOperation(WriteMix) = yes, in place");
        (*gDriver)->WillDoIOOperation(gDriver, kDevice, 1, kAudioServerPlugInIOOperationReadInput, &will, &inPlace);
        CHECK(will && inPlace, "WillDoIOOperation(ReadInput) = yes, in place");
        (*gDriver)->WillDoIOOperation(gDriver, kDevice, 1, kAudioServerPlugInIOOperationMixOutput, &will, &inPlace);
        CHECK(!will, "WillDoIOOperation(MixOutput) = no");

        Float64 st = -1; UInt64 ht = 0, seed = 0;
        UInt64 before = mach_absolute_time();
        err = (*gDriver)->GetZeroTimeStamp(gDriver, kDevice, 1, &st, &ht, &seed);
        CHECK(err == 0 && st == 0.0 && ht <= before && ht > 0 && seed != 0, "GetZeroTimeStamp right after start: sample %.0f, seed %llu", st, seed);

        /* Clock advance: wait ~2.2 periods and verify the time stamp moved by whole periods consistent with elapsed time. */
        mach_timebase_info_data_t tb; mach_timebase_info(&tb);
        Float64 rate = ReadNominalRate();
        usleep((useconds_t)(2.2 * kPeriod / rate * 1e6));
        Float64 st2; UInt64 ht2, seed2;
        (*gDriver)->GetZeroTimeStamp(gDriver, kDevice, 1, &st2, &ht2, &seed2);
        UInt64 now = mach_absolute_time();
        Float64 elapsedFrames = (Float64)(now - ht) * tb.numer / tb.denom / 1e9 * rate;
        Float64 expectPeriods = floor(elapsedFrames / kPeriod);
        Float64 htFrames = (Float64)(ht2 - ht) * tb.numer / tb.denom / 1e9 * rate;
        CHECK(st2 / kPeriod == expectPeriods && fmod(st2, kPeriod) == 0 && fabs(htFrames - st2) < 2.0 && ht2 <= now,
              "zero time stamp advanced to sample %.0f (%.0f periods), host-time delta = %.1f frames", st2, st2 / kPeriod, htFrames);

        /* Loopback at volume 1.0 */
        const UInt32 frames = 512;
        Float32* out = (Float32*)malloc(frames * kCh * sizeof(Float32));
        Float32* in  = (Float32*)malloc(frames * kCh * sizeof(Float32));
        Float32* ref = (Float32*)malloc(frames * kCh * sizeof(Float32));
        Float64 T = 4096;
        FillSignal(out, frames, T);
        memcpy(ref, out, frames * kCh * sizeof(Float32));
        err = DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, T, frames, out);
        memset(in, 0xFF, frames * kCh * sizeof(Float32));
        OSStatus err2 = DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T, frames, in);
        CHECK(err == 0 && err2 == 0 && memcmp(in, ref, frames * kCh * sizeof(Float32)) == 0,
              "WriteMix @%.0f then ReadInput @%.0f: %u frames x %u ch bit-identical", T, T, frames, (unsigned)kCh);

        /* Stale data must not repeat */
        memset(in, 0xFF, frames * kCh * sizeof(Float32));
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T, frames, in);
        CHECK(AllZero(in, frames * kCh), "re-reading the same slot (no new writer) returns silence");
        memset(in, 0xFF, frames * kCh * sizeof(Float32));
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T + kRingFrames, frames, in);
        CHECK(AllZero(in, frames * kCh), "reading one ring lap later returns silence, not stale audio");

        /* Channel isolation: each channel keeps its own data */
        for (UInt32 fr = 0; fr < frames; fr++) for (UInt32 c = 0; c < kCh; c++) out[fr * kCh + c] = (Float32)(c + 1) / 16.0f;
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, T, frames, out);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T, frames, in);
        bool chOK = true;
        for (UInt32 fr = 0; fr < frames && chOK; fr++) for (UInt32 c = 0; c < kCh; c++) if (in[fr * kCh + c] != (Float32)(c + 1) / 16.0f) { chOK = false; break; }
        CHECK(chOK, "channel ordering preserved (ch N carries value N/16 on all frames)");

        /* Wrap-around across the end of the ring */
        Float64 Tw = 3.0 * kRingFrames - 200;
        FillSignal(out, frames, Tw);
        memcpy(ref, out, frames * kCh * sizeof(Float32));
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, Tw, frames, out);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, Tw, frames, in);
        CHECK(memcmp(in, ref, frames * kCh * sizeof(Float32)) == 0, "ring wrap-around (write/read @%.0f) bit-identical", Tw);

        /* Negative sample time (input time just after start) */
        Float64 Tn = -256;
        FillSignal(out, frames, Tn);
        memcpy(ref, out, frames * kCh * sizeof(Float32));
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, Tn, frames, out);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, Tn, frames, in);
        CHECK(memcmp(in, ref, frames * kCh * sizeof(Float32)) == 0, "negative sample time (@%.0f) handled", Tn);

        /* Successive cycles: write N cycles ahead of the reader (realistic HAL ordering) */
        bool seqOK = true;
        Float64 base = 10000;
        for (int cyc = 0; cyc < 8; cyc++) {
            FillSignal(out, frames, base + cyc * frames);
            DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, base + cyc * frames, frames, out);
            if (cyc >= 2) {
                Float64 rt = base + (cyc - 2) * frames;
                FillSignal(ref, frames, rt);
                DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, rt, frames, in);
                if (memcmp(in, ref, frames * kCh * sizeof(Float32)) != 0) seqOK = false;
            }
        }
        CHECK(seqOK, "continuous stream with reader 2 cycles behind writer is bit-identical");

        /* Volume / mute are applied by the host app after rendering: the loopback stays bit-identical */
        Float32 half = 0.5f;
        SetProp(kVolume, kAudioLevelControlPropertyScalarValue, sizeof(half), &half);
        FillSignal(out, frames, T);
        memcpy(ref, out, frames * kCh * sizeof(Float32));
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, T, frames, out);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T, frames, in);
        CHECK(memcmp(in, ref, frames * kCh * sizeof(Float32)) == 0, "volume 0.5: loopback stays bit-identical (volume applied after rendering)");

        UInt32 m = 1;
        SetProp(kMute, kAudioBooleanControlPropertyValue, sizeof(m), &m);
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, T, frames, out);
        memset(in, 0xFF, frames * kCh * sizeof(Float32));
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T, frames, in);
        CHECK(memcmp(in, ref, frames * kCh * sizeof(Float32)) == 0, "mute: loopback stays bit-identical (mute applied after rendering)");
        m = 0;
        SetProp(kMute, kAudioBooleanControlPropertyValue, sizeof(m), &m);
        Float32 one = 1.0f;
        SetProp(kVolume, kAudioLevelControlPropertyScalarValue, sizeof(one), &one);
        Float32 zero = 0.0f;
        SetProp(kVolume, kAudioLevelControlPropertyScalarValue, sizeof(zero), &zero);
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, T, frames, out);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, T, frames, in);
        CHECK(memcmp(in, ref, frames * kCh * sizeof(Float32)) == 0, "volume 0: loopback stays bit-identical");
        SetProp(kVolume, kAudioLevelControlPropertyScalarValue, sizeof(one), &one);

        err = (*gDriver)->StopIO(gDriver, kDevice, 1);
        CHECK(err == 0, "StopIO");
        running = GetU32(kDevice, kAudioDevicePropertyDeviceIsRunning, kAudioObjectPropertyScopeGlobal, &e2);
        CHECK(running == 0, "DeviceIsRunning = 0 after StopIO");
        err = (*gDriver)->StopIO(gDriver, kDevice, 1);
        CHECK(err != 0, "unbalanced StopIO is rejected without crashing");
        err = (*gDriver)->RemoveDeviceClient(gDriver, kDevice, &ci);
        CHECK(err == 0, "RemoveDeviceClient");
        free(out); free(in); free(ref);
    }

    /* ---------- 8. Sample-rate changes ---------- */
    printf("\n[Sample rate]\n");
    {
        /* (a) host performs the change synchronously from inside RequestDeviceConfigurationChange */
        gPerformMode = kModeSynchronous;
        int req0 = gConfigRequests;
        Float64 r = 96000;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        CHECK(err == 0 && gConfigRequests == req0 + 1 && ReadNominalRate() == 96000.0,
              "set 96000 (host performs synchronously, no deadlock) -> %.0f", ReadNominalRate());

        /* (b) deferred: nothing changes until PerformDeviceConfigurationChange */
        gPerformMode = kModeDeferred;
        r = 44100;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        Float64 mid = ReadNominalRate();
        CHECK(err == 0 && gHasPending && gPendingAction == 44100 && mid == 96000.0,
              "set 44100 (deferred): request issued, rate still %.0f before perform", mid);
        err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, gPendingAction, NULL);
        gHasPending = false;
        CHECK(err == 0 && ReadNominalRate() == 44100.0, "PerformDeviceConfigurationChange -> %.0f", ReadNominalRate());

        AudioStreamBasicDescription f; UInt32 sz = sizeof(f);
        GetProp(kOutStream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f);
        CHECK(f.mSampleRate == 44100.0, "stream virtual format follows device rate (%.0f)", f.mSampleRate);

        /* (c) via stream physical format */
        f.mSampleRate = 88200;
        err = SetProp(kInStream, kAudioStreamPropertyPhysicalFormat, sizeof(f), &f);
        CHECK(err == 0 && gHasPending && gPendingAction == 88200, "set input stream physical format @88200 -> change requested");
        (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, gPendingAction, NULL);
        gHasPending = false;
        CHECK(ReadNominalRate() == 88200.0, "rate after physical-format change = %.0f", ReadNominalRate());

        /* (d) invalid requests */
        int req1 = gConfigRequests;
        r = 22050;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        CHECK(err != 0 && gConfigRequests == req1 && ReadNominalRate() == 88200.0, "unsupported 22050 rejected (err=%d), no request", (int)err);
        f.mChannelsPerFrame = 2; f.mBytesPerFrame = f.mBytesPerPacket = 8; f.mSampleRate = 48000;
        err = SetProp(kOutStream, kAudioStreamPropertyVirtualFormat, sizeof(f), &f);
        CHECK(err == kAudioDeviceUnsupportedFormatError && gConfigRequests == req1, "stereo format rejected with kAudioDeviceUnsupportedFormatError");
        r = 88200;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        CHECK(err == 0 && gConfigRequests == req1, "setting the current rate is a no-op (no request)");
        err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, 12345, NULL);
        CHECK(err != 0 && ReadNominalRate() == 88200.0, "Perform with bogus action rejected, rate unchanged");

        /* IO at the new rate still loops back */
        (*gDriver)->StartIO(gDriver, kDevice, 1);
        Float64 st; UInt64 ht, seed;
        (*gDriver)->GetZeroTimeStamp(gDriver, kDevice, 1, &st, &ht, &seed);
        Float32 buf[256 * kCh], got[256 * kCh];
        FillSignal(buf, 256, 777);
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, 777, 256, buf);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, 777, 256, got);
        CHECK(memcmp(buf, got, sizeof(buf)) == 0, "loopback after rate change bit-identical");
        (*gDriver)->StopIO(gDriver, kDevice, 1);

        /* restore default */
        gPerformMode = kModeSynchronous;
        r = 48000;
        SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        CHECK(ReadNominalRate() == 48000.0, "restored 48000");
    }

    /* ---------- 9. High rates and bit depths ---------- */
    printf("\n[Bit depth / high rates]\n");
    {
        gPerformMode = kModeSynchronous;
        Float64 r = 192000;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        CHECK(err == 0 && ReadNominalRate() == 192000.0, "set 192000 -> %.0f", ReadNominalRate());
        r = 176400;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        CHECK(err == 0 && ReadNominalRate() == 176400.0, "set 176400 -> %.0f", ReadNominalRate());

        /* deferred physical-format change to 24-bit @ 96 kHz: rate + (format+1)<<32 in one action */
        gPerformMode = kModeDeferred;
        AudioStreamBasicDescription f; UInt32 sz = sizeof(f);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f);
        AudioStreamBasicDescription f24 = f;
        f24.mSampleRate = 96000;
        f24.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
        f24.mBitsPerChannel = 24; f24.mBytesPerFrame = f24.mBytesPerPacket = kCh * 3;
        err = SetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, sizeof(f24), &f24);
        CHECK(err == 0 && gHasPending && gPendingAction == (96000ull | (3ull << 32)),
              "set physical 24-bit @96000 (deferred): action = 0x%llx", (unsigned long long)gPendingAction);
        int writes0 = gStorageWrites;
        err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, gPendingAction, NULL);
        gHasPending = false;
        AudioStreamBasicDescription pf, vf; sz = sizeof(pf);
        GetProp(kInStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &pf);
        sz = sizeof(vf);
        GetProp(kInStream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &vf);
        CHECK(err == 0 && ReadNominalRate() == 96000.0 && pf.mBitsPerChannel == 24 && pf.mBytesPerFrame == kCh * 3 &&
              (pf.mFormatFlags & kAudioFormatFlagIsSignedInteger) && !(pf.mFormatFlags & kAudioFormatFlagIsFloat),
              "after perform: rate %.0f, physical %u-bit int (%u bytes/frame), both streams", ReadNominalRate(), pf.mBitsPerChannel, pf.mBytesPerFrame);
        CHECK((vf.mFormatFlags & kAudioFormatFlagIsFloat) && vf.mBitsPerChannel == 32 && vf.mSampleRate == 96000.0,
              "virtual format stays 32-bit float @%.0f", vf.mSampleRate);
        CHECK(gStorageWrites >= writes0 + 2, "rate and bit depth persisted (%d writes)", gStorageWrites - writes0);

        /* a 24-bit virtual format is not allowed (virtual is always float) */
        int req = gConfigRequests;
        err = SetProp(kOutStream, kAudioStreamPropertyVirtualFormat, sizeof(f24), &f24);
        CHECK(err == kAudioDeviceUnsupportedFormatError && gConfigRequests == req, "24-bit virtual format rejected");
        /* setting the current physical format again is a no-op */
        err = SetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, sizeof(f24), &f24);
        CHECK(err == 0 && gConfigRequests == req, "re-setting current physical format: no request");
        /* malformed: 24 bits but 4 bytes per sample, unsigned ints, bogus actions */
        AudioStreamBasicDescription bad = f24; bad.mBytesPerFrame = bad.mBytesPerPacket = kCh * 4;
        err = SetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, sizeof(bad), &bad);
        CHECK(err == kAudioDeviceUnsupportedFormatError, "24-bit in 4-byte container rejected");
        bad = f24; bad.mFormatFlags = kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
        err = SetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, sizeof(bad), &bad);
        CHECK(err == kAudioDeviceUnsupportedFormatError, "unsigned 24-bit rejected");
        err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, 48000ull | (5ull << 32), NULL);
        CHECK(err != 0 && ReadNominalRate() == 96000.0, "Perform with unknown format code rejected");
        err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, 48000ull | (1ull << 41), NULL);
        CHECK(err != 0 && ReadNominalRate() == 96000.0, "Perform with stray high bits rejected");

        /* IO round trips in every integer format: in -> ring (float) -> out must be bit-exact */
        static const struct { UInt32 bits, bytes, code; const char* name; } fmts[3] = {
            { 24, 3, 3, "24-bit" }, { 16, 2, 4, "16-bit" }, { 32, 4, 2, "32-bit int" } };
        (*gDriver)->StartIO(gDriver, kDevice, 1);
        for (int k = 0; k < 3; k++) {
            err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, 96000ull | ((UInt64)fmts[k].code << 32), NULL);
            enum { F = 200 };
            UInt8 in[F * kCh * 4], out[F * kCh * 4 + 16];
            memset(out, 0xAB, sizeof(out));
            /* full-scale extremes + a ramp; int32 restricted to 24-bit-exact values (float ring has a 24-bit mantissa) */
            for (UInt32 i = 0; i < F * kCh; i++) {
                SInt64 maxv = (1ll << (fmts[k].bits - 1)) - 1, minv = -(1ll << (fmts[k].bits - 1));
                SInt64 v = (i == 0) ? maxv : (i == 1) ? minv : ((SInt64)(i * 7919) % (maxv + 1)) * ((i & 1) ? -1 : 1);
                if (fmts[k].bits == 32) v = (v / 256) * 256;
                for (UInt32 b = 0; b < fmts[k].bytes; b++) in[i * fmts[k].bytes + b] = (UInt8)((UInt64)v >> (8 * b));
            }
            DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, 5000, F, (Float32*)(void*)in);
            DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, 5000, F, (Float32*)(void*)out);
            bool exact = memcmp(in, out, (size_t)F * kCh * fmts[k].bytes) == 0;
            bool untouched = out[(size_t)F * kCh * fmts[k].bytes] == 0xAB;
            CHECK(err == 0 && exact && untouched, "%s loopback bit-exact incl. full-scale extremes, wrote exactly %u bytes/frame", fmts[k].name, kCh * fmts[k].bytes);
        }
        /* a format change clears the loopback: audio written before it never comes back as noise */
        (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, 96000ull | (1ull << 32), NULL);
        Float32 loud[4 * kCh];
        for (UInt32 i = 0; i < 4 * kCh; i++) loud[i] = (i & 1) ? -0.9f : 0.9f;
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, 9000, 4, loud);
        (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, 96000ull | (4ull << 32), NULL);
        SInt16 after[4 * kCh];
        memset(after, 0x55, sizeof(after));
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, 9000, 4, (Float32*)(void*)after);
        bool silent = true;
        for (UInt32 i = 0; i < 4 * kCh; i++) silent = silent && after[i] == 0;
        CHECK(silent, "float -> 16-bit switch: stale float audio cleared, reads as 16-bit silence");
        (*gDriver)->StopIO(gDriver, kDevice, 1);

        /* back to float32 @ 48 kHz: loopback bit-identical again */
        gPerformMode = kModeSynchronous;
        AudioStreamBasicDescription f32 = f; f32.mSampleRate = 48000;
        err = SetProp(kInStream, kAudioStreamPropertyPhysicalFormat, sizeof(f32), &f32);
        sz = sizeof(pf);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &pf);
        CHECK(err == 0 && ReadNominalRate() == 48000.0 && (pf.mFormatFlags & kAudioFormatFlagIsFloat) && pf.mBitsPerChannel == 32,
              "restored 32-bit float @ %.0f", ReadNominalRate());
        CHECK(gStorageWrites > 0, "settings persisted through host WriteToStorage (%d writes)", gStorageWrites);
    }

    /* ---------- 10. Layout switch: 9.1.6 (16 ch) <-> 7.1.4 (12 ch) ---------- */
    printf("\n[Layout switch]\n");
    {
        static const AudioChannelLabel want714[12] = {
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
            kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight, kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_RightTopRear };
        AudioStreamBasicDescription f; UInt32 sz = sizeof(f);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f);
        CHECK(f.mChannelsPerFrame == kCh && f.mSampleRate == 48000.0, "starts at %u ch @ %.0f", f.mChannelsPerFrame, f.mSampleRate);

        /* deferred: 12-channel physical format -> action carries the channel count in bits 40..47 */
        gPerformMode = kModeDeferred;
        gHasPending = false;
        AudioStreamBasicDescription f12 = f;
        f12.mChannelsPerFrame = 12; f12.mBytesPerFrame = f12.mBytesPerPacket = 12 * 4;
        err = SetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, sizeof(f12), &f12);
        CHECK(err == 0 && gHasPending && gPendingAction == (48000ull | (12ull << 40)),
              "set physical 12 ch (deferred): action = 0x%llx", (unsigned long long)gPendingAction);
        /* nothing changes until the host performs it */
        sz = sizeof(f);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &f);
        CHECK(f.mChannelsPerFrame == kCh, "still %u ch before the host performs the change", f.mChannelsPerFrame);

        /* audio written in 9.1.6 must not come back after the switch */
        (*gDriver)->StartIO(gDriver, kDevice, 1);
        Float32 loud[8 * kCh];
        for (UInt32 i = 0; i < 8 * kCh; i++) loud[i] = (i & 1) ? -0.8f : 0.8f;
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, 20000, 8, loud);
        (*gDriver)->StopIO(gDriver, kDevice, 1);

        int writes0 = gStorageWrites;
        err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, gPendingAction, NULL);
        gHasPending = false;
        AudioStreamBasicDescription pf, vf, inf; sz = sizeof(pf);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &pf);
        sz = sizeof(vf);
        GetProp(kOutStream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &vf);
        sz = sizeof(inf);
        GetProp(kInStream, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &inf);
        CHECK(err == 0 && pf.mChannelsPerFrame == 12 && vf.mChannelsPerFrame == 12 && inf.mChannelsPerFrame == 12 &&
              pf.mBytesPerFrame == 48 && inf.mBytesPerFrame == 48 && ReadNominalRate() == 48000.0,
              "after perform: both streams %u ch, %u bytes/frame, rate %.0f", pf.mChannelsPerFrame, pf.mBytesPerFrame, ReadNominalRate());
        CHECK(gStorageWrites == writes0 + 1, "channel count persisted (%d write)", gStorageWrites - writes0);

        union { AudioChannelLayout l; UInt8 b[offsetof(AudioChannelLayout, mChannelDescriptions) + 32 * sizeof(AudioChannelDescription)]; } lay;
        UInt32 lsz = 0;
        GetSize(kDevice, kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, &lsz);
        UInt32 expect = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) + 12 * sizeof(AudioChannelDescription));
        sz = sizeof(lay);
        err = GetProp(kDevice, kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, &lay);
        bool lok = (err == 0 && lsz == expect && sz == expect && lay.l.mNumberChannelDescriptions == 12 &&
                    lay.l.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions);
        for (UInt32 i = 0; lok && i < 12; i++) lok = lay.l.mChannelDescriptions[i].mChannelLabel == want714[i];
        CHECK(lok, "PreferredChannelLayout = Atmos 7.1.4 (12 descriptions: L R C LFE Ls Rs Rls Rrs Vhl Vhr Ltr Rtr)");

        /* 12-channel loopback: bit-exact, exactly 12 channels written, no 9.1.6 leftovers */
        (*gDriver)->StartIO(gDriver, kDevice, 1);
        enum { F = 64 };
        Float32 in12[F * 12], out12[F * 12 + 8];
        for (UInt32 i = 0; i < F * 12; i++) in12[i] = (Float32)(0.001 * (i + 1)) * ((i & 1) ? -1.0f : 1.0f);
        for (UInt32 i = 0; i < F * 12 + 8; i++) out12[i] = 7.0f;
        Float32 stale[8 * 12];
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, 20000, 8, stale);
        CHECK(AllZero(stale, 8 * 12), "audio written in 9.1.6 before the switch does not come back");
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, 30000, F, in12);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, 30000, F, out12);
        CHECK(memcmp(in12, out12, sizeof(in12)) == 0 && out12[F * 12] == 7.0f,
              "12-channel loopback bit-exact, wrote exactly 12 channels per frame");
        (*gDriver)->StopIO(gDriver, kDevice, 1);

        /* the sample rate can change while in 7.1.4 and keeps the layout */
        gPerformMode = kModeSynchronous;
        Float64 r = 192000;
        err = SetProp(kDevice, kAudioDevicePropertyNominalSampleRate, sizeof(r), &r);
        sz = sizeof(pf);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &pf);
        CHECK(err == 0 && ReadNominalRate() == 192000.0 && pf.mChannelsPerFrame == 12, "rate change in 7.1.4: %.0f Hz, still %u ch", ReadNominalRate(), pf.mChannelsPerFrame);

        /* unsupported counts and malformed frames are refused */
        int req = gConfigRequests;
        AudioStreamBasicDescription bad = pf; bad.mChannelsPerFrame = 8; bad.mBytesPerFrame = bad.mBytesPerPacket = 32;
        err = SetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, sizeof(bad), &bad);
        CHECK(err == kAudioDeviceUnsupportedFormatError && gConfigRequests == req, "8-channel format rejected");
        bad = pf; bad.mChannelsPerFrame = 16;   /* 16 channels but 12-channel frame size */
        err = SetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, sizeof(bad), &bad);
        CHECK(err == kAudioDeviceUnsupportedFormatError && gConfigRequests == req, "16 ch with a 12-channel frame size rejected");
        err = (*gDriver)->PerformDeviceConfigurationChange(gDriver, kDevice, 192000ull | (8ull << 40), NULL);
        sz = sizeof(pf);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &pf);
        CHECK(err != 0 && pf.mChannelsPerFrame == 12, "Perform with an unsupported channel count rejected");

        /* back to 9.1.6 @ 48 kHz in one request (virtual format), then a 16-channel round trip */
        AudioStreamBasicDescription v16 = vf;
        v16.mSampleRate = 48000; v16.mChannelsPerFrame = kCh; v16.mBytesPerFrame = v16.mBytesPerPacket = kCh * 4;
        err = SetProp(kInStream, kAudioStreamPropertyVirtualFormat, sizeof(v16), &v16);
        sz = sizeof(pf);
        GetProp(kOutStream, kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, 0, NULL, &sz, &pf);
        CHECK(err == 0 && pf.mChannelsPerFrame == kCh && ReadNominalRate() == 48000.0, "restored %u ch @ %.0f via the virtual format", pf.mChannelsPerFrame, ReadNominalRate());
        sz = sizeof(lay);
        err = GetProp(kDevice, kAudioDevicePropertyPreferredChannelLayout, kAudioObjectPropertyScopeOutput, 0, NULL, &sz, &lay);
        CHECK(err == 0 && lay.l.mNumberChannelDescriptions == kCh && lay.l.mChannelDescriptions[8].mChannelLabel == kAudioChannelLabel_LeftWide,
              "PreferredChannelLayout back to 9.1.6 (16 descriptions, channel 9 = Lw)");
        (*gDriver)->StartIO(gDriver, kDevice, 1);
        Float32 in16[F * kCh], out16[F * kCh];
        FillSignal(in16, F, 40000);
        DoOp(kAudioServerPlugInIOOperationWriteMix, kOutStream, 40000, F, in16);
        DoOp(kAudioServerPlugInIOOperationReadInput, kInStream, 40000, F, out16);
        CHECK(memcmp(in16, out16, sizeof(in16)) == 0, "16-channel loopback bit-exact after switching back");
        (*gDriver)->StopIO(gDriver, kDevice, 1);
    }

done:
    printf("\n==== SUMMARY: %d passed, %d failed ====\n", gPass, gFail);
    return gFail == 0 && gPass > 0 ? 0 : 1;
}
