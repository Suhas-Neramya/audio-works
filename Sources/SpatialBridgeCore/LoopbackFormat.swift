import CoreAudio
import Foundation

/// Sample rate, bit depth and speaker layout of the Audio Works virtual output. The driver offers
/// 44.1–192 kHz, 16/24/32-bit integer or 32-bit float, and Dolby Atmos 9.1.6 or 7.1.4. Apps always hand Core Audio float32; the bit depth picks what
/// the device advertises (what Audio MIDI Setup shows and what apps like Apple Music match to the source).
public enum LoopbackFormat {
    public enum BitDepth: String, CaseIterable, Identifiable, Sendable {
        case int16, int24, int32, float32
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .int16: return "16-bit"
            case .int24: return "24-bit"
            case .int32: return "32-bit"
            case .float32: return "32-bit float"
            }
        }
        var bits: UInt32 { self == .int16 ? 16 : self == .int24 ? 24 : 32 }
        var bytes: UInt32 { self == .int16 ? 2 : self == .int24 ? 3 : 4 }
        var isFloat: Bool { self == .float32 }
    }

    static var deviceID: AudioObjectID { AudioObject.deviceID(forUID: SpatialBridgeIDs.loopbackDeviceUID) }

    /// The first output stream of the device (the driver keeps both streams on the same format).
    static func outputStream(_ device: AudioObjectID) -> AudioObjectID? {
        let addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                              mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        return (try? AudioObject.getArray(device, addr, of: AudioObjectID.self))?.first
    }

    static func physicalFormat(_ stream: AudioObjectID) -> AudioStreamBasicDescription? {
        try? AudioObject.get(stream, AudioObjectPropertyAddress(kAudioStreamPropertyPhysicalFormat),
                             default: AudioStreamBasicDescription())
    }

    public static var sampleRate: Double {
        let id = deviceID
        guard id != kAudioObjectUnknown else { return 0 }
        return (try? AudioObject.get(id, AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate), default: Float64(0))) ?? 0
    }

    /// Rates the installed driver offers (an older driver tops out at 96 kHz).
    public static var availableRates: [Double] {
        let id = deviceID
        guard id != kAudioObjectUnknown else { return [] }
        let ranges = (try? AudioObject.getArray(id, AudioObjectPropertyAddress(kAudioDevicePropertyAvailableNominalSampleRates),
                                                of: AudioValueRange.self)) ?? []
        return Array(Set(ranges.map(\.mMinimum))).sorted()
    }

    public static var bitDepth: BitDepth? {
        let id = deviceID
        guard id != kAudioObjectUnknown, let s = outputStream(id), let f = physicalFormat(s) else { return nil }
        return depth(of: f)
    }

    /// Bit depths the installed driver offers.
    public static var availableDepths: [BitDepth] {
        let id = deviceID
        guard id != kAudioObjectUnknown, let s = outputStream(id) else { return [] }
        let list = (try? AudioObject.getArray(s, AudioObjectPropertyAddress(kAudioStreamPropertyAvailablePhysicalFormats),
                                              of: AudioStreamRangedDescription.self)) ?? []
        let found = Set(list.compactMap { depth(of: $0.mFormat) })
        return BitDepth.allCases.filter(found.contains)
    }

    /// Channels of the device right now: 16 = Dolby Atmos 9.1.6, 12 = 7.1.4 (0 when not installed).
    public static var channels: Int {
        let id = deviceID
        guard id != kAudioObjectUnknown, let s = outputStream(id), let f = physicalFormat(s) else { return 0 }
        return Int(f.mChannelsPerFrame)
    }

    /// Channel counts the installed driver can switch between (one entry for a driver older than v4).
    public static var availableChannelCounts: [Int] {
        let id = deviceID
        guard id != kAudioObjectUnknown, let s = outputStream(id) else { return [] }
        let list = (try? AudioObject.getArray(s, AudioObjectPropertyAddress(kAudioStreamPropertyAvailablePhysicalFormats),
                                              of: AudioStreamRangedDescription.self)) ?? []
        return Array(Set(list.map { Int($0.mFormat.mChannelsPerFrame) })).sorted(by: >)
    }

    /// Switches the device between 9.1.6 (16) and 7.1.4 (12), keeping sample rate and bit depth.
    /// The driver remembers the choice across restarts.
    public static func setChannels(_ count: Int) throws {
        let id = deviceID
        guard id != kAudioObjectUnknown, let s = outputStream(id), var f = physicalFormat(s) else {
            throw NSError(domain: "SpatialBridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Audio Works output not installed."])
        }
        guard Int(f.mChannelsPerFrame) != count else { return }
        let bytesPerSample = f.mChannelsPerFrame > 0 ? f.mBytesPerFrame / f.mChannelsPerFrame : 4
        f.mChannelsPerFrame = UInt32(count)
        f.mBytesPerFrame = bytesPerSample * UInt32(count)
        f.mBytesPerPacket = f.mBytesPerFrame
        try AudioObject.set(s, AudioObjectPropertyAddress(kAudioStreamPropertyPhysicalFormat), f)
    }

    static func depth(of f: AudioStreamBasicDescription) -> BitDepth? {
        guard f.mFormatID == kAudioFormatLinearPCM else { return nil }
        if f.mFormatFlags & kAudioFormatFlagIsFloat != 0 { return f.mBitsPerChannel == 32 ? .float32 : nil }
        switch f.mBitsPerChannel { case 16: return .int16; case 24: return .int24; case 32: return .int32; default: return nil }
    }

    public static func setSampleRate(_ rate: Double) throws {
        let id = deviceID
        guard id != kAudioObjectUnknown else { throw NSError(domain: "SpatialBridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Audio Works output not installed."]) }
        try AudioObject.set(id, AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate), Float64(rate))
    }

    public static func setBitDepth(_ depth: BitDepth) throws {
        let id = deviceID
        guard id != kAudioObjectUnknown, let s = outputStream(id), var f = physicalFormat(s) else {
            throw NSError(domain: "SpatialBridge", code: 2, userInfo: [NSLocalizedDescriptionKey: "Audio Works output not installed."])
        }
        f.mFormatID = kAudioFormatLinearPCM
        f.mFormatFlags = (depth.isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger)
            | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked
        f.mBitsPerChannel = depth.bits
        f.mFramesPerPacket = 1
        f.mBytesPerFrame = depth.bytes * f.mChannelsPerFrame
        f.mBytesPerPacket = f.mBytesPerFrame
        try AudioObject.set(s, AudioObjectPropertyAddress(kAudioStreamPropertyPhysicalFormat), f)
    }
}
