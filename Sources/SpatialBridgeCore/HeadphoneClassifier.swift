import Foundation

/// How confident we are that an output device is a pair of headphones.
public enum HeadphoneConfidence: String, Codable, Sendable, Comparable {
    case notHeadphones, possible, likely, certain

    private var rank: Int { [.notHeadphones: 0, .possible: 1, .likely: 2, .certain: 3][self]! }
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
}

/// Capability profile for one connected output device.
public struct DeviceCapabilityProfile: Identifiable, Hashable, Codable, Sendable {
    public var id: String { device.uid }
    public var device: AudioDeviceInfo
    public var confidence: HeadphoneConfidence
    public var reasons: [String]
    /// Physical output channels reported by macOS (2 for virtually every headset — "7.1" headsets are stereo
    /// transducers with virtual surround done on Windows/consoles).
    public var physicalOutputChannels: Int { device.outputChannels }
    /// True if the device has a microphone (headset).
    public var isHeadset: Bool { device.hasInput }
    /// Head tracking needs Apple-class motion data; no third-party device exposes it to macOS.
    public var supportsHeadTracking: Bool { false }
    public var isEligible: Bool { confidence >= .possible }
}

public enum HeadphoneClassifier {
    /// Brand/model fragments of headphones and headsets (lowercased).
    static let headphoneHints = [
        "headphone", "headset", "earbud", "earphone", "buds", "airpods", "beats", "jabra", "turtle beach", "stealth",
        "hyperx", "cloud", "steelseries", "arctis", "logitech g", "astro", "razer", "kraken", "blackshark", "barracuda",
        "corsair", "virtuoso", "hs80", "void", "sennheiser", "epos", "sony wh", "wh-1000", "wf-1000", "inzone", "bose",
        "quietcomfort", "audio-technica", "ath-", "plantronics", "poly ", "voyager", "evolve", "elite", "momentum",
        "nothing ear", "galaxy buds", "pixel buds", "skullcandy", "jbl tune", "jbl live", "jbl quantum", "anker soundcore",
        "soundcore", "sonos ace", "marshall", "shure", "akg", "beyerdynamic", "focusrite", "fiio", "btr", "dac",
        "usb-c to 3.5", "headphone jack", "audeze", "maxwell", "xbox wireless headset", "playstation", "pulse",
    ]
    /// Fragments that indicate a non-headphone output.
    static let speakerHints = [
        "speaker", "soundbar", "homepod", "display", "monitor", "tv", "receiver", "studio display", "hdmi", "sonos one",
        "sonos era", "boom", "flip", "charge", "pill",
    ]

    public static func profile(for device: AudioDeviceInfo, overrides: [String: Bool] = [:]) -> DeviceCapabilityProfile {
        var reasons: [String] = []
        let text = (device.name + " " + device.manufacturer).lowercased()

        func result(_ c: HeadphoneConfidence) -> DeviceCapabilityProfile {
            DeviceCapabilityProfile(device: device, confidence: c, reasons: reasons)
        }

        if let forced = overrides[device.uid] {
            reasons.append(forced ? "Marked as headphones by user" : "Excluded by user")
            return result(forced ? .certain : .notHeadphones)
        }
        guard device.hasOutput, device.isAlive else {
            reasons.append("No output streams")
            return result(.notHeadphones)
        }
        if device.isOwnedBySpatialBridge {
            reasons.append("Audio Works device")
            return result(.notHeadphones)
        }

        let hasHeadphoneHint = headphoneHints.contains { text.contains($0) }
        let hasSpeakerHint = speakerHints.contains { text.contains($0) }

        switch device.transport {
        case .builtIn:
            if device.outputDataSourceCode == fourCC("hdpn") || text.contains("headphone") {
                reasons.append("Built-in headphone jack")
                return result(.certain)
            }
            reasons.append("Built-in speakers")
            return result(.notHeadphones)
        case .bluetooth, .bluetoothLE:
            if hasSpeakerHint && !hasHeadphoneHint {
                reasons.append("Bluetooth device named like a speaker")
                return result(.possible)
            }
            reasons.append("Bluetooth audio output")
            if hasHeadphoneHint { reasons.append("Name matches known headphone brand/model") }
            return result(hasHeadphoneHint || device.hasInput ? .certain : .likely)
        case .usb:
            if hasSpeakerHint && !hasHeadphoneHint {
                reasons.append("USB device named like a speaker")
                return result(.possible)
            }
            reasons.append("USB audio output")
            if hasHeadphoneHint { reasons.append("Name matches known headphone brand/model") }
            if device.hasInput { reasons.append("Has microphone (headset)") }
            if hasHeadphoneHint { return result(.certain) }
            return result(device.hasInput ? .likely : .possible)
        case .thunderbolt, .firewire, .pci:
            reasons.append("Audio interface / DAC output")
            return result(hasHeadphoneHint ? .likely : .possible)
        case .hdmi, .displayPort, .airPlay:
            reasons.append("\(device.transport.label) output (speakers/TV)")
            return result(.notHeadphones)
        case .aggregate, .virtual, .continuityCapture:
            reasons.append("\(device.transport.label) device")
            return result(.notHeadphones)
        case .unknown:
            reasons.append("Unknown transport")
            return result(hasHeadphoneHint ? .likely : .notHeadphones)
        }
    }
}
