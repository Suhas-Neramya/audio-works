import Foundation

/// Where the engine gets the audio it spatializes.
public enum SpatialSource: Equatable, Sendable {
    /// Process tap of everything playing to `outputDeviceUID` (stereo). The original audio is muted
    /// while tapped and only the rendered output is heard. Requires "System Audio Recording" consent.
    case systemTap(outputDeviceUID: String)
    /// Read the input stream of any input-capable device (normally the 16-ch 9.1.6 virtual device
    /// "SpatialBridge:Atmos714:0"). Channel count decides the speaker layout (1/2/6/8/12/16).
    case loopbackDevice(uid: String)
    /// Built-in test signal (pink-noise bursts cycling channel by channel; the LFE channel gets a
    /// 60 Hz tone) at about -20 dBFS. No capture, no TCC, no driver required.
    case testSignal(channels: Int)
    /// Same test signal with an explicit channel layout (AudioChannelLabel per channel, 1...32),
    /// positioned exactly as a loopback device advertising these labels would be.
    case testSignalLabels(labels: [UInt32])
    /// Test signal on `channels` channels that first plays a stereo-only pattern on ch0/ch1 for
    /// `stereoSeconds`, then all channels at once (exercises the adaptive upmix switching on and off).
    case testSignalStereoLead(channels: Int, stereoSeconds: Double)
    /// Per-app routing: private process tap (stereo mixdown, muted at its normal output while tapped) of every
    /// audio process whose bundle ID equals one of `bundleIDs` or starts with it plus "." (helpers). Follows
    /// the app as it launches / quits; silent while no matching process exists. Plays to `outputs` like
    /// any other source (style, EQ, delay, gain, fan-out). macOS 14.2+, needs "System Audio Recording".
    case processTap(bundleIDs: [String])

    public var isTestSignal: Bool {
        switch self {
        case .testSignal, .testSignalLabels, .testSignalStereoLead: return true
        default: return false
        }
    }
}

public enum SpatialRenderMode: String, Sendable, CaseIterable {
    /// Passthrough: multichannel is downmixed to stereo (ITU coefficients); no spatialization.
    case off
    /// Binaural rendering through AUSpatialMixer with a fixed head.
    case fixed
    /// Binaural rendering with AirPods-class head tracking (falls back to `.fixed` when unsupported).
    case headTracked
}

/// Maps to kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode.
public enum HRTFMode: String, Sendable, CaseIterable {
    case auto, on, off
}

/// How a 2-channel source is rendered.
public enum StereoStyle: String, Sendable, CaseIterable {
    /// Two point sources at +/-30 degrees.
    case virtualSpeakers
    /// One stereo bus in AUSpatialMixer AmbienceBed mode.
    case ambienceBed
    /// Real-time stereo -> 9.1.6 upmix (centre extraction, wides, decorrelated surround / height ambience,
    /// LFE) onto 16 virtual speakers. Fixed mode only; NOT Dolby Atmos (the format stays `.stereo`).
    /// 2-ch sources are always upmixed. Multichannel sources (9.1.6, 7.1.4, ...) are upmixed only while
    /// L/R alone carry signal (>= 1 s); any other active channel switches back to the raw channels at once.
    case upmix916
    /// Apple's own "Spatialize Stereo": the system's stereo upmixer (2 -> 5.1) into the system's
    /// spatializer with Apple's stereo headphone preset (`SEAppleStereo`). Fixed mode only; the format
    /// stays `.stereo`. Multichannel sources use it only while L/R alone carry signal, like `upmix916`.
    case appleSpatial
}

/// How surround and Atmos sound is turned into headphone sound.
public enum RenderTuning: String, Sendable, CaseIterable, Codable {
    /// The setup macOS loads for its own Spatial Audio on headphones (`SystemTuning`): Apple's speaker
    /// positions, listening room and bass level. Falls back to `dry` where it cannot be loaded.
    case system
    /// Virtual speakers only, no room.
    case dry
}

/// Channel content detected from the input meters.
public enum DetectedFormat: String, Sendable, CaseIterable {
    case silence
    case mono
    case stereo
    case surround5_1
    case surround7_1
    case atmos7_1_4
    case atmos9_1_6
    /// More than 12 channels with height / extra positions that are not the standard 9.1.6 layout
    /// (see `SpatialEngineStatus.inputChannels` for the count).
    case atmosExtended

    public var displayName: String {
        switch self {
        case .silence: return "Silence"
        case .mono: return "Mono"
        case .stereo: return "Stereo"
        case .surround5_1: return "5.1"
        case .surround7_1: return "7.1"
        case .atmos7_1_4: return "7.1.4"
        case .atmos9_1_6: return "9.1.6"
        case .atmosExtended: return "Atmos (extended)"
        }
    }
}

public struct SpatialEngineConfiguration: Equatable, Sendable {
    public var source: SpatialSource
    /// Headphones (device UID) the binaural output is played on.
    public var outputDeviceUID: String
    public var mode: SpatialRenderMode
    public var hrtf: HRTFMode
    public var stereoStyle: StereoStyle
    /// Virtual speaker distance in metres (clamped to >= 0.35).
    public var speakerDistance: Float
    /// Gain of the LFE channel (it is not spatialized) in dB. Default: `dolbyLFEGainDB`.
    public var lfeGainDB: Float

    /// LFE gain that reproduces the Dolby / SMPTE convention: the LFE channel plays +10 dB in-band
    /// relative to a main channel. Measured on AUSpatialMixer (headphones, point source at 1 m): a 60 Hz
    /// tone on the centre channel reaches each ear at -3.0 dB, so the bypassed LFE bus needs +7 dB.
    public static let dolbyLFEGainDB: Float = 7
    /// Final output gain in dB applied after rendering / downmix.
    public var outputGainDB: Float
    /// The app mirrors the Audio Works volume onto the volume control of `outputDeviceUID`, so the engine
    /// must not attenuate that output as well (only mute / zero); further outputs follow the slider in
    /// software. false = the engine applies the volume to everything.
    public var hardwareVolume: Bool = false
    /// Multi-output: every physical output to play to, each with its own delay, trims, gain, EQ and
    /// render style. Empty = legacy single output (`outputDeviceUID`, binaural, no EQ/delay).
    /// When non-empty, `outputDeviceUID` must be one of the enabled targets; it is the clock master.
    public var outputs: [OutputTarget] = []
    /// Rendering of sources with more than two channels (and of the 9.1.6 stereo upmix).
    public var tuning: RenderTuning = .dry

    public init(source: SpatialSource,
                outputDeviceUID: String,
                mode: SpatialRenderMode = .fixed,
                hrtf: HRTFMode = .auto,
                stereoStyle: StereoStyle = .virtualSpeakers,
                speakerDistance: Float = 1.0,
                lfeGainDB: Float = SpatialEngineConfiguration.dolbyLFEGainDB,
                outputGainDB: Float = 0) {
        self.source = source
        self.outputDeviceUID = outputDeviceUID
        self.mode = mode
        self.hrtf = hrtf
        self.stereoStyle = stereoStyle
        self.speakerDistance = speakerDistance
        self.lfeGainDB = lfeGainDB
        self.outputGainDB = outputGainDB
    }
}

public struct SpatialEngineStatus: Sendable {
    public var isRunning: Bool = false
    public var inputChannels: Int = 0
    public var sampleRate: Double = 0
    /// Per-input-channel RMS (linear, ~300 ms time constant). While `upmixActive`, these are instead the
    /// 16 upmixed virtual-speaker levels in 9.1.6 order (`inputChannels` still gives the source count).
    public var channelLevels: [Float] = []
    /// Stereo is being upmixed to 9.1.6 right now (StereoStyle.upmix916 in fixed mode; for multichannel
    /// sources only while L/R alone carry signal). `detectedFormat` stays `.stereo`.
    public var upmixActive: Bool = false
    /// The upmix in use is Apple's stereo spatializer (`StereoStyle.appleSpatial`): `channelLevels` are
    /// then its six 5.1 outputs (L R C LFE Ls Rs) and the tuning fields describe its renderer.
    public var appleStereoActive: Bool = false
    /// Output RMS (linear) for L and R after rendering + gain.
    public var outputLevels: [Float] = [0, 0]
    /// Multi-output: L/R RMS (linear) per output device UID, after that output's EQ/gain.
    public var outputLevelsByDevice: [String: [Float]] = [:]
    /// Multi-output: device-reported playback latency per output UID in ms (device + safety offset +
    /// stream latency + buffer), used by Auto-align. Present for every enabled target.
    public var outputLatencyMS: [String: Float] = [:]
    /// Pre-EQ octave-band levels (dBFS, the ten graphic EQ bands) per output device UID.
    public var outputSpectrumDB: [String: [Float]] = [:]
    /// Live state of the Dynamic EQ per output device UID that uses the Dynamic preset.
    public var dynamicEQ: [String: DynamicEQ.State] = [:]
    public var detectedFormat: DetectedFormat = .silence
    /// The mode actually rendered (headTracked falls back to fixed on unsupported headphones).
    public var effectiveMode: SpatialRenderMode = .off
    /// kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF readback.
    public var personalizedHRTFActive: Bool = false
    /// The macOS headphone tuning (room included) is loaded and in use.
    public var systemTuningActive: Bool = false
    /// Settings read back from the renderer that equal the macOS tuning files, and those that do not.
    public var tuningVerified: Int = 0
    public var tuningDifferences: [String] = []
    /// Why the macOS tuning is not in use although it was asked for. nil = no fallback.
    public var tuningFallback: String?
    public var headTrackingAvailable: Bool = false
    public var renderedFrames: Int64 = 0
    public var underruns: Int = 0
    /// Frames dropped because the capture side ran ahead (loopback path only).
    public var overruns: Int = 0
    /// Non-fatal information (e.g. head tracking fallback).
    public var notice: String?
    public var lastError: String?

    public init() {}
}

public enum SpatialEngineError: Error, CustomStringConvertible {
    case deviceNotFound(String)
    case unsupported(String)
    case audioUnit(OSStatus, String)
    case notRunning

    public var description: String {
        switch self {
        case .deviceNotFound(let uid): return "Audio device not found: \(uid)"
        case .unsupported(let why): return why
        case .audioUnit(let status, let op): return "\(op) failed: \(CoreAudioError.fourCC(status)) (\(status))"
        case .notRunning: return "Engine is not running"
        }
    }
}

@inline(__always)
func auCheck(_ status: OSStatus, _ op: @autoclosure () -> String) throws {
    if status != noErr { throw SpatialEngineError.audioUnit(status, op()) }
}
