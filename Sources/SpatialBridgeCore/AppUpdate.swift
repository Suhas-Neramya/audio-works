import CryptoKit
import Foundation

/// Self-update from the public GitHub releases page. This is the only network request Audio Works makes;
/// it carries nothing but the standard request headers.
public enum AppUpdate {
    public struct Release: Sendable, Equatable {
        public let version: String
        public let dmg: URL
        public let sha256: String
    }

    public enum Failure: LocalizedError {
        case message(String)
        public var errorDescription: String? { if case .message(let m) = self { m } else { nil } }
    }

    static let latestURL = URL(string: "https://api.github.com/repos/Suhas-Neramya/audio-works/releases/latest")!

    public static func isNewer(_ a: String, than b: String) -> Bool { a.compare(b, options: .numeric) == .orderedDescending }

    /// Reads GitHub's "latest release" answer. Only an https github.com disk image with a SHA-256 is accepted.
    static func parse(_ data: Data) throws -> Release {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = o["tag_name"] as? String, let assets = o["assets"] as? [[String: Any]] else {
            throw Failure.message("GitHub's answer could not be read")
        }
        for a in assets {
            guard let name = a["name"] as? String, name.hasSuffix(".dmg"),
                  let s = a["browser_download_url"] as? String, let url = URL(string: s),
                  url.scheme == "https", url.host == "github.com",
                  let digest = a["digest"] as? String, digest.hasPrefix("sha256:") else { continue }
            return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag, dmg: url, sha256: String(digest.dropFirst(7)))
        }
        throw Failure.message("The latest release has no disk image with a checksum")
    }

    public static func latest() async throws -> Release {
        var req = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.message("GitHub did not answer") }
        return try parse(data)
    }

    /// Downloads the release, checks its SHA-256 and replaces `app` with the copy inside the disk image.
    /// Nothing is replaced unless the download matches the checksum and holds the same app in exactly that version.
    public static func install(_ r: Release, over app: URL) async throws {
        let fm = FileManager.default
        guard app.pathExtension == "app", let id = Bundle(url: app)?.bundleIdentifier else {
            throw Failure.message("Audio Works is not running from an app bundle")
        }
        let work = fm.temporaryDirectory.appendingPathComponent("AudioWorksUpdate-\(UUID().uuidString)")
        let mount = work.appendingPathComponent("mount"), dmg = work.appendingPathComponent("update.dmg")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let (tmp, resp) = try await URLSession.shared.download(from: r.dmg)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.message("The download failed") }
        try fm.moveItem(at: tmp, to: dmg)
        let hash = SHA256.hash(data: try Data(contentsOf: dmg)).map { String(format: "%02x", $0) }.joined()
        guard hash == r.sha256.lowercased() else { throw Failure.message("The download does not match its checksum") }

        try run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path])
        defer { try? run("/usr/bin/hdiutil", ["detach", mount.path, "-force"]) }
        guard let src = try fm.contentsOfDirectory(at: mount, includingPropertiesForKeys: nil).first(where: { $0.pathExtension == "app" }),
              let b = Bundle(url: src), b.bundleIdentifier == id,
              b.infoDictionary?["CFBundleShortVersionString"] as? String == r.version else {
            throw Failure.message("The download does not contain Audio Works \(r.version)")
        }
        // Staged next to the app so the final swap is a rename on the same volume.
        let staged = app.deletingLastPathComponent().appendingPathComponent(".\(app.lastPathComponent).update")
        try? fm.removeItem(at: staged)
        do {
            try fm.copyItem(at: src, to: staged)
            _ = try fm.replaceItemAt(app, withItemAt: staged)
        } catch {
            try? fm.removeItem(at: staged)
            throw Failure.message("Could not replace \(app.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure.message("\(URL(fileURLWithPath: tool).lastPathComponent) failed (\(p.terminationStatus))") }
    }

    /// Offline check of the version comparison and of what is accepted from GitHub's answer.
    public static func selfTest() -> Bool {
        func json(_ url: String, _ digest: String) -> Data {
            Data(#"{"tag_name":"v2.10.0","assets":[{"name":"notes.txt"},{"name":"A.dmg","browser_download_url":"\#(url)","digest":"\#(digest)"}]}"#.utf8)
        }
        let good = try? parse(json("https://github.com/o/r/releases/download/v2.10.0/A.dmg", "sha256:ab12"))
        return good == Release(version: "2.10.0", dmg: URL(string: "https://github.com/o/r/releases/download/v2.10.0/A.dmg")!, sha256: "ab12")
            && (try? parse(json("http://github.com/o/r/A.dmg", "sha256:ab12"))) == nil
            && (try? parse(json("https://example.com/A.dmg", "sha256:ab12"))) == nil
            && (try? parse(json("https://github.com/o/r/A.dmg", ""))) == nil
            && isNewer("2.10.0", than: "2.9.1") && isNewer("2.2.1", than: "2.2.0")
            && !isNewer("2.2.0", than: "2.2.0") && !isNewer("2.1.0", than: "2.2.0")
    }
}
