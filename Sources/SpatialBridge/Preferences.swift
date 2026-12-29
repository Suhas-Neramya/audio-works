import Foundation
import SpatialBridgeCore

/// Which spatial path the user wants for their headphones.
enum SpatialRoute: String, CaseIterable, Identifiable, Codable {
    /// Apple's AUSpatialMixer (headphone HRTF) fed by the 7.1.4 Audio Works output: Dolby Atmos/multichannel.
    case atmosEngine
    /// Apple's AUSpatialMixer fed by a tap of everything playing to the headphones (stereo, all apps).
    case stereoEngine
    /// Experimental: macOS's system spatial pipeline via an aggregate anchored on the built-in speakers.
    case native
    /// Leave the headphones alone.
    case off

    var id: String { rawValue }

    var title: String {
        switch self {
        case .native: "Built-in speaker aggregate"
        case .atmosEngine: "Dolby Atmos & Multichannel"
        case .stereoEngine: "Stereo only"
        case .off: "Off"
        }
    }

    var subtitle: String {
        switch self {
        case .native: "Experimental: macOS’s own spatial pipeline, anchored on the built-in speakers."
        case .atmosEngine: "Dolby Atmos 9.1.6, surround and stereo from every app, in 3D. Recommended."
        case .stereoEngine: "3D for stereo while the headphones themselves are the Sound output. No Atmos."
        case .off: "Headphones play normally."
        }
    }

    var symbol: String {
        switch self {
        case .native: "airpods.gen3"
        case .atmosEngine: "hifispeaker.2"
        case .stereoEngine: "headphones"
        case .off: "speaker.slash"
        }
    }
}

/// UserDefaults-backed preferences.
final class Preferences {
    private let d = UserDefaults.standard

    init() {
        d.register(defaults: [
            "route": SpatialRoute.atmosEngine.rawValue,
            "mode": SpatialRenderMode.fixed.rawValue,
            "hrtf": HRTFMode.auto.rawValue,
            "stereoStyle": StereoStyle.virtualSpeakers.rawValue,
            "tuning": RenderTuning.system.rawValue,
            "autoActivate": true,
            "showMenuBarIcon": true,
            "autoUpdate": true,
            "outputGainDB": 0.0,
        ])
        for k in ["room", "clarityEQ"] { d.removeObject(forKey: k) }   // removed features
    }

    var route: SpatialRoute {
        get { SpatialRoute(rawValue: d.string(forKey: "route") ?? "") ?? .atmosEngine }
        set { d.set(newValue.rawValue, forKey: "route") }
    }
    var mode: SpatialRenderMode {
        get { SpatialRenderMode(rawValue: d.string(forKey: "mode") ?? "") ?? .fixed }
        set { d.set(newValue.rawValue, forKey: "mode") }
    }
    var hrtf: HRTFMode {
        get { HRTFMode(rawValue: d.string(forKey: "hrtf") ?? "") ?? .auto }
        set { d.set(newValue.rawValue, forKey: "hrtf") }
    }
    var stereoStyle: StereoStyle {
        get { StereoStyle(rawValue: d.string(forKey: "stereoStyle") ?? "") ?? .virtualSpeakers }
        set { d.set(newValue.rawValue, forKey: "stereoStyle") }
    }
    /// Surround / Atmos rendering: the macOS headphone tuning (with its room) or dry.
    var tuning: RenderTuning {
        get { RenderTuning(rawValue: d.string(forKey: "tuning") ?? "") ?? .system }
        set { d.set(newValue.rawValue, forKey: "tuning") }
    }
    /// The "turn macOS Spatial Audio off for Audio Works on AirPods" hint was dismissed.
    var appleSpatialHintDismissed: Bool {
        get { d.bool(forKey: "appleSpatialHintDismissed") }
        set { d.set(newValue, forKey: "appleSpatialHintDismissed") }
    }
    var outputGainDB: Float {
        get { d.float(forKey: "outputGainDB") }
        set { d.set(newValue, forKey: "outputGainDB") }
    }
    /// Switch the system output automatically when eligible headphones connect.
    var autoActivate: Bool {
        get { d.bool(forKey: "autoActivate") }
        set { d.set(newValue, forKey: "autoActivate") }
    }
    var autoUpdate: Bool {
        get { d.bool(forKey: "autoUpdate") }
        set { d.set(newValue, forKey: "autoUpdate") }
    }
    var showMenuBarIcon: Bool {
        get { d.bool(forKey: "showMenuBarIcon") }
        set { d.set(newValue, forKey: "showMenuBarIcon") }
    }
    /// The headphones the user picked explicitly (nil = most recently connected eligible device).
    var preferredHeadphoneUID: String? {
        get { d.string(forKey: "preferredHeadphoneUID") }
        set { d.set(newValue, forKey: "preferredHeadphoneUID") }
    }
    /// uid → true (force headphones) / false (exclude).
    var headphoneOverrides: [String: Bool] {
        get { (d.dictionary(forKey: "headphoneOverrides") as? [String: Bool]) ?? [:] }
        set { d.set(newValue, forKey: "headphoneOverrides") }
    }
    /// Devices seen before, with the last time they connected (uid → epoch seconds).
    var lastSeen: [String: Double] {
        get { (d.dictionary(forKey: "lastSeen") as? [String: Double]) ?? [:] }
        set { d.set(newValue, forKey: "lastSeen") }
    }
    /// Multi-output: play through every enabled output target at once.
    var multiOutputEnabled: Bool {
        get { d.bool(forKey: "multiOutputEnabled") }
        set { d.set(newValue, forKey: "multiOutputEnabled") }
    }
    /// Per-device output settings (delay, trims, gain, style, EQ), keyed by device UID.
    var outputTargets: [String: OutputTarget] {
        get {
            guard let data = d.data(forKey: "outputTargets"),
                  let v = try? JSONDecoder().decode([String: OutputTarget].self, from: data) else { return [:] }
            return v
        }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: "outputTargets") }
    }
    /// Latency measured by microphone, keyed by device UID.
    var measuredLatency: [String: StoredLatency] {
        get { d.data(forKey: "measuredLatency").flatMap { try? JSONDecoder().decode([String: StoredLatency].self, from: $0) } ?? [:] }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: "measuredLatency") }
    }
    /// Per-app routing: app bundle ID → output device UIDs. Absent / empty = follows the system output.
    var appRoutes: [String: [String]] {
        get { (d.dictionary(forKey: "appRoutes") as? [String: [String]]) ?? [:] }
        set { d.set(newValue, forKey: "appRoutes") }
    }
    /// Per-headphone route preference (uid → route).
    var perDeviceRoute: [String: String] {
        get { (d.dictionary(forKey: "perDeviceRoute") as? [String: String]) ?? [:] }
        set { d.set(newValue, forKey: "perDeviceRoute") }
    }
}
