import AppKit
import Foundation

/// Apple Music's "Dolby Atmos" playback setting (Music → Settings → Playback).
///
/// Measured on macOS 27: with **Automatic** Music decodes Atmos to a discrete 7.1.4 bed for the
/// Audio Works output (height channels populated). With **Always On** it renders Atmos to
/// binaural stereo itself, so only 2 channels reach Audio Works.
enum AppleMusicAtmos {
    enum Setting: Equatable {
        case automatic, alwaysOn, off, unknown(Int)

        init(raw: Int?) {
            switch raw {
            case 10?: self = .automatic
            case 20?: self = .alwaysOn
            case 0?: self = .off
            case let v?: self = .unknown(v)
            case nil: self = .automatic   // never changed: Music's default is Automatic
            }
        }

        var label: String {
            switch self {
            case .automatic: "Automatic"
            case .alwaysOn: "Always On"
            case .off: "Off"
            case .unknown(let v): "Unknown (\(v))"
            }
        }
    }

    static let domain = "com.apple.Music"
    static let key = "preferredDolbyAtmosPlaySetting"

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/com.apple.Music.plist")
    }

    /// Reads Music's preferences file directly (never blocks on cfprefsd; may lag a running
    /// Music app by a few seconds, which is fine for a status indicator).
    static func read() -> Setting {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return Setting(raw: nil) }
        return Setting(raw: plist[key] as? Int)
    }

    /// Switch Music to Automatic. Music caches the value, so it is quit first and relaunched in the
    /// background if it was running. Returns an error message on failure.
    static func setAutomatic() -> String? {
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: domain).isEmpty
        if running {
            NSRunningApplication.runningApplications(withBundleIdentifier: domain).forEach { $0.terminate() }
            for _ in 0..<50 where !NSRunningApplication.runningApplications(withBundleIdentifier: domain).isEmpty {
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        p.arguments = ["write", domain, key, "-int", "10"]
        do { try p.run(); p.waitUntilExit() } catch { return "Could not change the Music setting: \(error.localizedDescription)" }
        if running, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: domain) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
        return p.terminationStatus == 0 ? nil : "defaults write failed (\(p.terminationStatus))"
    }
}
