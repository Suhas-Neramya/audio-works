import AudioToolbox
import CoreAudio
import Foundation

public enum AudioTransport: String, Codable, Sendable {
    case builtIn, usb, bluetooth, bluetoothLE, hdmi, displayPort, airPlay, aggregate, virtual, thunderbolt, pci, firewire, continuityCapture, unknown

    init(_ code: UInt32) {
        switch code {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeBluetooth: self = .bluetooth
        case kAudioDeviceTransportTypeBluetoothLE: self = .bluetoothLE
        case kAudioDeviceTransportTypeHDMI: self = .hdmi
        case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
        case kAudioDeviceTransportTypeAirPlay: self = .airPlay
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeAutoAggregate: self = .aggregate
        case kAudioDeviceTransportTypeVirtual: self = .virtual
        case kAudioDeviceTransportTypeThunderbolt: self = .thunderbolt
        case kAudioDeviceTransportTypePCI: self = .pci
        case kAudioDeviceTransportTypeFireWire: self = .firewire
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless: self = .continuityCapture
        default: self = .unknown
        }
    }

    public var label: String {
        switch self {
        case .builtIn: "Built-in"
        case .usb: "USB"
        case .bluetooth: "Bluetooth"
        case .bluetoothLE: "Bluetooth LE"
        case .hdmi: "HDMI"
        case .displayPort: "DisplayPort"
        case .airPlay: "AirPlay"
        case .aggregate: "Aggregate"
        case .virtual: "Virtual"
        case .thunderbolt: "Thunderbolt"
        case .pci: "PCI"
        case .firewire: "FireWire"
        case .continuityCapture: "Continuity"
        case .unknown: "Unknown"
        }
    }
}

/// Snapshot of one Core Audio device's properties.
public struct AudioDeviceInfo: Identifiable, Hashable, Codable, Sendable {
    public var id: AudioObjectID
    public var uid: String
    public var name: String
    public var manufacturer: String
    public var modelUID: String
    public var transport: AudioTransport
    public var inputChannels: Int
    public var outputChannels: Int
    public var nominalSampleRate: Double
    public var availableSampleRates: [Double]
    /// Current output data source name (e.g. "Headphones" for the built-in jack).
    public var outputDataSource: String?
    /// Four-char code of the output data source ('hdpn' = headphones, 'ispk' = internal speaker).
    public var outputDataSourceCode: UInt32?
    public var outputChannelLayout: [String]
    public var isAlive: Bool
    public var isHidden: Bool
    public var canBeDefaultOutput: Bool

    public var hasOutput: Bool { outputChannels > 0 }
    public var hasInput: Bool { inputChannels > 0 }
    public var isOwnedBySpatialBridge: Bool { uid.hasPrefix("SpatialBridge") }
    public var isSpatialBridgeLoopback: Bool { uid == SpatialBridgeIDs.loopbackDeviceUID }
}

public enum SpatialBridgeIDs {
    public static let loopbackDeviceUID = "SpatialBridge:Atmos714:0"
    public static let nativeAggregatePrefix = "SpatialBridge.Native."
    public static let tapAggregatePrefix = "SpatialBridge.Tap."
    /// Private multi-output aggregates of SpatialEngine (one per engine instance, UUID suffix).
    public static let multiAggregatePrefix = "SpatialBridge.Multi."
}

public enum AudioDevices {
    public static func allDeviceIDs() -> [AudioObjectID] {
        (try? AudioObject.getArray(AudioObject.system, .init(kAudioHardwarePropertyDevices), of: AudioObjectID.self)) ?? []
    }

    public static func all() -> [AudioDeviceInfo] {
        allDeviceIDs().compactMap(info(for:))
    }

    public static func info(for id: AudioObjectID) -> AudioDeviceInfo? {
        guard let uid = try? AudioObject.getString(id, .init(kAudioDevicePropertyDeviceUID)) else { return nil }
        let name = (try? AudioObject.getString(id, .init(kAudioObjectPropertyName))) ?? uid
        let manufacturer = (try? AudioObject.getString(id, .init(kAudioObjectPropertyManufacturer))) ?? ""
        let model = (try? AudioObject.getString(id, .init(kAudioDevicePropertyModelUID))) ?? ""
        let transportCode = (try? AudioObject.get(id, .init(kAudioDevicePropertyTransportType), default: UInt32(0))) ?? 0
        let rate = (try? AudioObject.get(id, .init(kAudioDevicePropertyNominalSampleRate), default: Float64(0))) ?? 0
        let ranges = (try? AudioObject.getArray(id, .init(kAudioDevicePropertyAvailableNominalSampleRates), of: AudioValueRange.self)) ?? []
        let rates = Array(Set(ranges.flatMap { r -> [Double] in
            let common: [Double] = [44100, 48000, 88200, 96000, 176400, 192000]
            return r.mMinimum == r.mMaximum ? [r.mMinimum] : common.filter { $0 >= r.mMinimum && $0 <= r.mMaximum }
        })).sorted()
        let alive = ((try? AudioObject.get(id, .init(kAudioDevicePropertyDeviceIsAlive), default: UInt32(1))) ?? 1) != 0
        let hidden = ((try? AudioObject.get(id, .init(kAudioDevicePropertyIsHidden), default: UInt32(0))) ?? 0) != 0
        let canDefault = ((try? AudioObject.get(id, .init(kAudioDevicePropertyDeviceCanBeDefaultDevice, kAudioObjectPropertyScopeOutput), default: UInt32(0))) ?? 0) != 0

        var sourceName: String?
        var sourceCode: UInt32?
        let dsAddr = AudioObjectPropertyAddress(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput)
        if AudioObject.has(id, dsAddr), let code = try? AudioObject.get(id, dsAddr, default: UInt32(0)) {
            sourceCode = code
            sourceName = dataSourceName(device: id, code: code)
        }

        return AudioDeviceInfo(
            id: id, uid: uid, name: name, manufacturer: manufacturer, modelUID: model,
            transport: AudioTransport(transportCode),
            inputChannels: channelCount(id, scope: kAudioObjectPropertyScopeInput),
            outputChannels: channelCount(id, scope: kAudioObjectPropertyScopeOutput),
            nominalSampleRate: rate, availableSampleRates: rates,
            outputDataSource: sourceName, outputDataSourceCode: sourceCode,
            outputChannelLayout: channelLabels(id, scope: kAudioObjectPropertyScopeOutput),
            isAlive: alive, isHidden: hidden, canBeDefaultOutput: canDefault
        )
    }

    public static func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        let addr = AudioObjectPropertyAddress(kAudioDevicePropertyStreamConfiguration, scope)
        guard let size = try? AudioObject.dataSize(id, addr), size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        var a = addr
        var s = size
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func dataSourceName(device: AudioObjectID, code: UInt32) -> String? {
        var addr = AudioObjectPropertyAddress(kAudioDevicePropertyDataSourceNameForIDCFString, kAudioObjectPropertyScopeOutput)
        var input = code
        var output: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &input) { inPtr in
            withUnsafeMutablePointer(to: &output) { outPtr in
                var translation = AudioValueTranslation(
                    mInputData: inPtr, mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                    mOutputData: outPtr, mOutputDataSize: UInt32(MemoryLayout<CFString?>.size))
                var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
                return AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &translation)
            }
        }
        guard status == noErr, let output else { return nil }
        return output.takeRetainedValue() as String
    }

    /// Human-readable labels of the preferred channel layout (e.g. ["L", "R"]).
    public static func channelLabels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> [String] {
        let addr = AudioObjectPropertyAddress(kAudioDevicePropertyPreferredChannelLayout, scope)
        guard AudioObject.has(id, addr), let size = try? AudioObject.dataSize(id, addr), size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment)
        defer { raw.deallocate() }
        var a = addr
        var s = size
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &s, raw) == noErr else { return [] }
        let layout = raw.assumingMemoryBound(to: AudioChannelLayout.self)
        let count = Int(layout.pointee.mNumberChannelDescriptions)
        guard layout.pointee.mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions, count > 0 else { return [] }
        let descs = UnsafeBufferPointer(start: withUnsafeMutablePointer(to: &layout.pointee.mChannelDescriptions) { $0 }, count: count)
        return descs.map { ChannelLabel.short($0.mChannelLabel) }
    }

    // MARK: Default devices

    public static func defaultOutputID() -> AudioObjectID {
        (try? AudioObject.get(AudioObject.system, .init(kAudioHardwarePropertyDefaultOutputDevice), default: AudioObjectID(0))) ?? 0
    }

    public static func defaultSystemOutputID() -> AudioObjectID {
        (try? AudioObject.get(AudioObject.system, .init(kAudioHardwarePropertyDefaultSystemOutputDevice), default: AudioObjectID(0))) ?? 0
    }

    // MARK: Output volume (main element, or per-channel elements 1/2 when there is no main control)

    private static func volumeElements(_ id: AudioObjectID) -> [AudioObjectPropertyElement] {
        let main = AudioObjectPropertyAddress(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain)
        if AudioObject.isSettable(id, main) { return [kAudioObjectPropertyElementMain] }
        return [1, 2].filter { AudioObject.isSettable(id, AudioObjectPropertyAddress(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, $0)) }
    }

    private static let virtualMainVolume = AudioObjectPropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)

    /// Every address whose change means "the output volume moved".
    public static func outputVolumeAddresses(_ id: AudioObjectID) -> [AudioObjectPropertyAddress] {
        (AudioObject.isSettable(id, virtualMainVolume) ? [virtualMainVolume] : [])
            + volumeElements(id).map { AudioObjectPropertyAddress(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, $0) }
    }

    /// The volume the Mac's own slider shows for a device (0…1), or nil without a volume control.
    /// Uses the virtual main control when there is one, which keeps the left / right balance.
    public static func mainVolume(_ id: AudioObjectID) -> Float? {
        if AudioObject.isSettable(id, virtualMainVolume), let v = try? AudioObject.get(id, virtualMainVolume, default: Float32(0)) { return v }
        return outputVolume(id)
    }

    public static func setMainVolume(_ id: AudioObjectID, _ value: Float) {
        let v = Float32(max(0, min(1, value)))
        if AudioObject.isSettable(id, virtualMainVolume), (try? AudioObject.set(id, virtualMainVolume, v)) != nil { return }
        setOutputVolume(id, v)
    }

    /// Output volume 0…1, or nil if the device has no settable volume control.
    public static func outputVolume(_ id: AudioObjectID) -> Float? {
        let els = volumeElements(id)
        guard !els.isEmpty else { return nil }
        let values = els.compactMap { try? AudioObject.get(id, AudioObjectPropertyAddress(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, $0), default: Float32(0)) }
        return values.isEmpty ? nil : values.max()
    }

    public static func setOutputVolume(_ id: AudioObjectID, _ value: Float) {
        let v = Float32(max(0, min(1, value)))
        for el in volumeElements(id) {
            try? AudioObject.set(id, AudioObjectPropertyAddress(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput, el), v)
        }
    }

    /// Playback latency in ms as the HAL reports it: device latency + safety offset + first output
    /// stream latency + IO buffer size, at the device's nominal rate. nil if the rate is unknown.
    public static func outputLatencyMS(_ id: AudioObjectID) -> Float? {
        let rate = (try? AudioObject.get(id, .init(kAudioDevicePropertyNominalSampleRate), default: Float64(0))) ?? 0
        guard rate > 0 else { return nil }
        let out = kAudioObjectPropertyScopeOutput
        let lat = (try? AudioObject.get(id, .init(kAudioDevicePropertyLatency, out), default: UInt32(0))) ?? 0
        let safety = (try? AudioObject.get(id, .init(kAudioDevicePropertySafetyOffset, out), default: UInt32(0))) ?? 0
        let buffer = (try? AudioObject.get(id, .init(kAudioDevicePropertyBufferFrameSize, out), default: UInt32(0))) ?? 0
        var stream: UInt32 = 0
        if let streams = try? AudioObject.getArray(id, .init(kAudioDevicePropertyStreams, out), of: AudioStreamID.self), let first = streams.first {
            stream = (try? AudioObject.get(first, .init(kAudioStreamPropertyLatency), default: UInt32(0))) ?? 0
        }
        return Float(Double(lat + safety + buffer + stream) / rate * 1000)
    }

    public static func setDefaultOutput(_ id: AudioObjectID, alsoSystemOutput: Bool = true) throws {
        try AudioObject.set(AudioObject.system, .init(kAudioHardwarePropertyDefaultOutputDevice), id)
        if alsoSystemOutput {
            try? AudioObject.set(AudioObject.system, .init(kAudioHardwarePropertyDefaultSystemOutputDevice), id)
        }
    }

    public static func builtInSpeakers(in devices: [AudioDeviceInfo]) -> AudioDeviceInfo? {
        let builtIn = devices.filter { $0.transport == .builtIn && $0.hasOutput }
        // Prefer a device whose data source is the internal speaker, then any not on the headphone jack.
        if let spk = builtIn.first(where: { $0.outputDataSourceCode == fourCC("ispk") }) { return spk }
        if let spk = builtIn.first(where: { $0.outputDataSourceCode != fourCC("hdpn") && $0.name.localizedCaseInsensitiveContains("speaker") }) { return spk }
        return builtIn.first(where: { $0.outputDataSourceCode != fourCC("hdpn") && !$0.name.localizedCaseInsensitiveContains("headphone") })
    }
}

public func fourCC(_ s: String) -> UInt32 {
    s.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
}

public enum ChannelLabel {
    public static func short(_ label: AudioChannelLabel) -> String {
        switch label {
        case kAudioChannelLabel_Left: "L"
        case kAudioChannelLabel_Right: "R"
        case kAudioChannelLabel_Center: "C"
        case kAudioChannelLabel_LFEScreen: "LFE"
        case kAudioChannelLabel_LeftSurround: "Ls"
        case kAudioChannelLabel_RightSurround: "Rs"
        case kAudioChannelLabel_RearSurroundLeft: "Rls"
        case kAudioChannelLabel_RearSurroundRight: "Rrs"
        case kAudioChannelLabel_VerticalHeightLeft: "Vhl"
        case kAudioChannelLabel_VerticalHeightRight: "Vhr"
        case kAudioChannelLabel_LeftTopRear: "Ltr"
        case kAudioChannelLabel_RightTopRear: "Rtr"
        case kAudioChannelLabel_LeftWide: "Lw"
        case kAudioChannelLabel_RightWide: "Rw"
        case kAudioChannelLabel_LeftTopMiddle: "Ltm"
        case kAudioChannelLabel_RightTopMiddle: "Rtm"
        case kAudioChannelLabel_LeftCenter: "Lc"
        case kAudioChannelLabel_RightCenter: "Rc"
        case kAudioChannelLabel_CenterSurround: "Cs"
        case kAudioChannelLabel_TopCenterSurround: "Ts"
        case kAudioChannelLabel_VerticalHeightCenter: "Vhc"
        case kAudioChannelLabel_TopBackCenter: "Tbc"
        case kAudioChannelLabel_TopBackLeft: "Tbl"
        case kAudioChannelLabel_TopBackRight: "Tbr"
        case kAudioChannelLabel_LeftSurroundDirect: "Lsd"
        case kAudioChannelLabel_RightSurroundDirect: "Rsd"
        case kAudioChannelLabel_LFE2: "LFE2"
        case kAudioChannelLabel_Mono: "M"
        case kAudioChannelLabel_Unknown, kAudioChannelLabel_Unused: "-"
        default: "#\(label)"
        }
    }
}
