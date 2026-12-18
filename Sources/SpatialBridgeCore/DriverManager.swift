import CoreAudio
import Foundation

/// Installs / removes the Spatial Bridge 7.1.4 virtual output (an AudioServerPlugIn in
/// /Library/Audio/Plug-Ins/HAL). Installing a HAL plug-in needs administrator rights but does not
/// require disabling SIP; macOS prompts for the password.
public enum DriverManager {
    public static let installedPath = "/Library/Audio/Plug-Ins/HAL/SpatialBridge.driver"

    public enum State: Equatable, Sendable {
        case notInstalled
        case installedNotLoaded   // bundle on disk, coreaudiod hasn't published the device (restart pending / load failure)
        case active               // device is published by Core Audio
    }

    public static var state: State {
        if AudioObject.deviceID(forUID: SpatialBridgeIDs.loopbackDeviceUID) != kAudioObjectUnknown { return .active }
        return FileManager.default.fileExists(atPath: installedPath) ? .installedNotLoaded : .notInstalled
    }

    /// Bundled driver + scripts inside the app (Contents/Resources/Driver).
    public static var bundledDriverDirectory: URL? {
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("Driver"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Driver/build"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("SpatialBridge.driver").path) }
    }

    /// CFBundleVersion of a driver bundle (nil if unreadable).
    static func bundleVersion(at bundlePath: String) -> Int? {
        let plist = URL(fileURLWithPath: bundlePath).appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plist), let v = dict["CFBundleVersion"] as? String else { return nil }
        return Int(v.split(separator: ".").first ?? "")
    }

    public static var installedVersion: Int? { bundleVersion(at: installedPath) }
    public static var bundledVersion: Int? {
        bundledDriverDirectory.flatMap { bundleVersion(at: $0.appendingPathComponent("SpatialBridge.driver").path) }
    }

    /// True when the installed driver is older than the one shipped inside this app (e.g. the
    /// installed one predates high-sample-rate / 24-bit support).
    public static var updateAvailable: Bool {
        guard FileManager.default.fileExists(atPath: installedPath), let bundled = bundledVersion else { return false }
        return (installedVersion ?? 0) < bundled
    }

    public static func install() throws {
        guard let dir = bundledDriverDirectory else {
            throw NSError(domain: "SpatialBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Bundled driver not found."])
        }
        let src = dir.appendingPathComponent("SpatialBridge.driver").path
        let script = """
        set -e
        rm -rf '\(installedPath)'
        /usr/bin/ditto '\(src)' '\(installedPath)'
        /usr/sbin/chown -R root:wheel '\(installedPath)'
        /bin/chmod -R go-w '\(installedPath)'
        /usr/bin/xattr -dr com.apple.quarantine '\(installedPath)' 2>/dev/null || true
        /bin/launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || /usr/bin/killall coreaudiod
        """
        try runAsAdmin(script, prompt: "Audio Works wants to install its Dolby Atmos 9.1.6 virtual audio output.")
    }

    public static func uninstall() throws {
        let script = """
        rm -rf '\(installedPath)'
        /bin/launchctl kickstart -k system/com.apple.audio.coreaudiod 2>/dev/null || /usr/bin/killall coreaudiod
        """
        try runAsAdmin(script, prompt: "Audio Works wants to remove its virtual audio output.")
    }

    /// Run a shell script as root through the standard macOS administrator prompt.
    static func runAsAdmin(_ script: String, prompt: String) throws {
        let escaped = script.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let apple = "do shell script \"\(escaped)\" with prompt \"\(prompt)\" with administrator privileges"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", apple]
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "unknown error"
            throw NSError(domain: "SpatialBridge", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: msg.trimmingCharacters(in: .whitespacesAndNewlines)])
        }
    }
}
