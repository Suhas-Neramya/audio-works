import CoreAudio
import Foundation

/// A process Core Audio knows about (macOS 14.2+ process objects).
public struct AudioProcessInfo: Hashable, Sendable, Identifiable {
    public var id: AudioObjectID { objectID }
    public var objectID: AudioObjectID
    public var pid: pid_t
    public var bundleID: String
    /// The process is currently producing output.
    public var isRunningOutput: Bool
    /// Bundle ID of the app this process belongs to (helpers folded into their parent app).
    public var appBundleID: String
}

public enum AudioProcesses {
    /// Helper bundle IDs that should be attributed to a different app.
    private static let aliases: [String: String] = [
        "com.apple.WebKit.GPU": "com.apple.Safari",
        "com.apple.WebKit.WebContent": "com.apple.Safari",
    ]

    /// Folds helper processes into their app: "com.google.Chrome.helper.renderer" → "com.google.Chrome",
    /// "com.microsoft.teams2.helper" → "com.microsoft.teams2". `knownApps` are bundle IDs of running apps.
    public static func appBundleID(for bundleID: String, knownApps: Set<String>) -> String {
        if let a = aliases[bundleID] { return a }
        if knownApps.contains(bundleID) { return bundleID }
        // Longest running-app bundle ID that prefixes this one.
        if let parent = knownApps.filter({ bundleID.hasPrefix($0 + ".") }).max(by: { $0.count < $1.count }) { return parent }
        if let r = bundleID.range(of: ".helper", options: .caseInsensitive) { return String(bundleID[..<r.lowerBound]) }
        return bundleID
    }

    public static func list(knownApps: Set<String> = []) -> [AudioProcessInfo] {
        let ids = (try? AudioObject.getArray(AudioObject.system, .init(kAudioHardwarePropertyProcessObjectList), of: AudioObjectID.self)) ?? []
        return ids.compactMap { id in
            let pid = (try? AudioObject.get(id, .init(kAudioProcessPropertyPID), default: pid_t(0))) ?? 0
            let bundle = (try? AudioObject.getString(id, .init(kAudioProcessPropertyBundleID))) ?? ""
            guard pid > 0, !bundle.isEmpty else { return nil }
            let running = ((try? AudioObject.get(id, .init(kAudioProcessPropertyIsRunningOutput), default: UInt32(0))) ?? 0) != 0
            return AudioProcessInfo(objectID: id, pid: pid, bundleID: bundle, isRunningOutput: running,
                                    appBundleID: appBundleID(for: bundle, knownApps: knownApps))
        }
    }
}
