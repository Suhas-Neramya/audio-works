import AudioToolbox
import CoreAudio
import Foundation

/// Lightweight device description used by the engine (and `sbctl engine devices`).
public struct SpatialEngineDevice: Sendable {
    public var id: AudioObjectID
    public var uid: String
    public var name: String
    public var inputChannels: Int
    public var outputChannels: Int
    public var sampleRate: Double
    public var transportType: UInt32
    public var isAggregate: Bool { transportType == kAudioDeviceTransportTypeAggregate }

    public var transportName: String {
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeUSB: return "usb"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "bluetooth"
        case kAudioDeviceTransportTypeVirtual: return "virtual"
        case kAudioDeviceTransportTypeAggregate: return "aggregate"
        case kAudioDeviceTransportTypeHDMI: return "hdmi"
        case kAudioDeviceTransportTypeDisplayPort: return "displayport"
        case kAudioDeviceTransportTypeAirPlay: return "airplay"
        case kAudioDeviceTransportTypeThunderbolt: return "thunderbolt"
        default: return CoreAudioError.fourCC(OSStatus(bitPattern: transportType))
        }
    }
}

enum SEHAL {
    static func channelCount(_ device: AudioObjectID, input: Bool) -> Int {
        let addr = AudioObjectPropertyAddress(kAudioDevicePropertyStreamConfiguration,
                                              input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
        guard let size = try? AudioObject.dataSize(device, addr), size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        var a = addr
        var s = size
        guard AudioObjectGetPropertyData(device, &a, 0, nil, &s, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// Per-channel labels from kAudioDevicePropertyPreferredChannelLayout (layout tags are expanded with
    /// kAudioFormatProperty_ChannelLayoutForTag). nil if unavailable or bitmap-based.
    static func channelLabels(_ device: AudioObjectID, input: Bool) -> [AudioChannelLabel]? {
        var addr = AudioObjectPropertyAddress(kAudioDevicePropertyPreferredChannelLayout,
                                              input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return nil }
        return labels(fromLayout: raw, size: Int(size))
    }

    static func labels(fromLayout raw: UnsafeRawPointer, size: Int) -> [AudioChannelLabel]? {
        let header = MemoryLayout<AudioChannelLayout>.offset(of: \AudioChannelLayout.mChannelDescriptions) ?? 12
        guard size >= header else { return nil }
        let layout = raw.load(as: AudioChannelLayout.self)
        var tag = layout.mChannelLayoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
            let n = Int(layout.mNumberChannelDescriptions)
            let stride = MemoryLayout<AudioChannelDescription>.stride
            guard n > 0, size >= header + n * stride else { return nil }
            return (0..<n).map { raw.load(fromByteOffset: header + $0 * stride, as: AudioChannelDescription.self).mChannelLabel }
        }
        if tag == kAudioChannelLayoutTag_UseChannelBitmap { return nil }
        var outSize: UInt32 = 0
        guard AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size),
                                         &tag, &outSize) == noErr, outSize > 0 else { return nil }
        let expanded = UnsafeMutableRawPointer.allocate(byteCount: Int(outSize), alignment: 16)
        defer { expanded.deallocate() }
        guard AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag, UInt32(MemoryLayout<AudioChannelLayoutTag>.size),
                                     &tag, &outSize, expanded) == noErr else { return nil }
        guard expanded.load(as: AudioChannelLayout.self).mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions else { return nil }
        return labels(fromLayout: expanded, size: Int(outSize))
    }

    static func streamCount(_ device: AudioObjectID, input: Bool) -> Int {
        let addr = AudioObjectPropertyAddress(kAudioDevicePropertyStreams,
                                              input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput)
        return (try? AudioObject.getArray(device, addr, of: AudioStreamID.self).count) ?? 0
    }

    static func nominalRate(_ device: AudioObjectID) -> Double {
        (try? AudioObject.get(device, AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate), default: Float64(0))) ?? 0
    }

    static func availableRates(_ device: AudioObjectID) -> [Double] {
        let ranges = (try? AudioObject.getArray(device, AudioObjectPropertyAddress(kAudioDevicePropertyAvailableNominalSampleRates),
                                                of: AudioValueRange.self)) ?? []
        return ranges.map { $0.mMinimum }
    }

    static func bufferFrames(_ device: AudioObjectID) -> Int {
        Int((try? AudioObject.get(device, AudioObjectPropertyAddress(kAudioDevicePropertyBufferFrameSize), default: UInt32(512))) ?? 512)
    }

    static func name(_ device: AudioObjectID) -> String {
        (try? AudioObject.getString(device, AudioObjectPropertyAddress(kAudioObjectPropertyName))) ?? "?"
    }

    static func uid(_ device: AudioObjectID) -> String {
        (try? AudioObject.getString(device, AudioObjectPropertyAddress(kAudioDevicePropertyDeviceUID))) ?? ""
    }

    static func transport(_ device: AudioObjectID) -> UInt32 {
        (try? AudioObject.get(device, AudioObjectPropertyAddress(kAudioDevicePropertyTransportType), default: UInt32(0))) ?? 0
    }

    static func allDeviceIDs() -> [AudioObjectID] {
        (try? AudioObject.getArray(AudioObject.system, AudioObjectPropertyAddress(kAudioHardwarePropertyDevices),
                                   of: AudioObjectID.self)) ?? []
    }

    static func defaultOutputUID() -> String? {
        guard let id = try? AudioObject.get(AudioObject.system, AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice),
                                            default: AudioObjectID(0)), id != 0 else { return nil }
        return uid(id)
    }

    static func device(_ id: AudioObjectID) -> SpatialEngineDevice {
        SpatialEngineDevice(id: id, uid: uid(id), name: name(id), inputChannels: channelCount(id, input: true),
                            outputChannels: channelCount(id, input: false), sampleRate: nominalRate(id),
                            transportType: transport(id))
    }

    /// Heuristic: AUSpatialMixer head tracking only works with AirPods-class motion headphones.
    static func supportsHeadTracking(_ device: AudioObjectID) -> Bool {
        let t = transport(device)
        guard t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE else { return false }
        let n = name(device).lowercased()
        return n.contains("airpods") || n.contains("beats")
    }
}

public extension SpatialEngine {
    /// All audio devices with channel counts and nominal rate.
    static func listDevices() -> [SpatialEngineDevice] { SEHAL.allDeviceIDs().map(SEHAL.device) }
    static func defaultOutputDeviceUID() -> String? { SEHAL.defaultOutputUID() }
}
