import CoreAudio
import Foundation
import SpatialBridgeCore

// sbctl — command-line control and diagnostics for Spatial Bridge.

func usage() -> Int32 {
    print("""
    usage: sbctl <command>
      devices                     list audio devices and headphone classification
      snapshot                    JSON diagnostics snapshot of every device
      native create <uid>         create the native Spatial Audio aggregate for headphones <uid>
      native destroy [<uid>]      remove one (or all) native aggregates
      native list                 list native aggregates
      default <uid>               set default output device
      driver                      show driver state and version
      format [<rate>] [16|24|32|float]  show / set the Audio Works sample rate and bit depth
      status                      status reported by the running Audio Works app
      update [--install]          compare this copy with the latest release; --install replaces the app this tool is in
      engine ...                  Spatial Engine tests (engine help)
    """)
    return 2
}

func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }

func listDevices() -> Int32 {
    let snap = DeviceMonitor.capture()
    for d in snap.devices {
        let p = HeadphoneClassifier.profile(for: d)
        let mark = d.uid == snap.defaultOutputUID ? "*" : " "
        print("\(mark) [\(d.id)] \(pad(d.name, 34)) \(pad(d.transport.label, 12)) in:\(d.inputChannels) out:\(d.outputChannels) \(Int(d.nominalSampleRate))Hz  \(pad(p.confidence.rawValue, 13)) \(d.outputDataSource ?? "")")
        print("      uid=\(d.uid)  reasons=\(p.reasons.joined(separator: "; "))\(d.outputChannelLayout.isEmpty ? "" : "  layout=\(d.outputChannelLayout.joined(separator: " "))")")
    }
    return 0
}

func snapshotJSON() -> Int32 {
    let snap = DeviceMonitor.capture()
    let profiles = snap.devices.map { HeadphoneClassifier.profile(for: $0) }
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(profiles), let s = String(data: data, encoding: .utf8) { print(s) }
    return 0
}

func resolve(_ uidOrName: String) -> AudioDeviceInfo? {
    let all = AudioDevices.all()
    return all.first { $0.uid == uidOrName } ?? all.first { $0.name.localizedCaseInsensitiveContains(uidOrName) && $0.hasOutput }
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { exit(usage()) }

switch cmd {
case "devices": exit(listDevices())
case "snapshot": exit(snapshotJSON())
case "status":
    let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Spatial Bridge/status.txt")
    print((try? String(contentsOf: url, encoding: .utf8)) ?? "Audio Works app is not running (no status file)")
    exit(0)
case "driver":
    print("driver state: \(DriverManager.state)")
    print("installed version: \(DriverManager.installedVersion.map(String.init) ?? "-")  bundled: \(DriverManager.bundledVersion.map(String.init) ?? "-")  update: \(DriverManager.updateAvailable)")
    exit(0)
case "format":
    for a in args.dropFirst() {
        let depth: LoopbackFormat.BitDepth? = ["16": .int16, "24": .int24, "32": .int32, "float": .float32][a]
        do {
            if let depth { try LoopbackFormat.setBitDepth(depth) }
            else if let r = Double(a) { try LoopbackFormat.setSampleRate(r < 1000 ? r * 1000 : r) }
            else { print("bad argument: \(a)"); exit(2) }
        } catch { print("failed: \(error)"); exit(1) }
        Thread.sleep(forTimeInterval: 0.3)
    }
    print("rate: \(Int(LoopbackFormat.sampleRate)) Hz  depth: \(LoopbackFormat.bitDepth?.label ?? "-")")
    print("available rates: \(LoopbackFormat.availableRates.map { String(Int($0)) }.joined(separator: " "))")
    print("available depths: \(LoopbackFormat.availableDepths.map(\.label).joined(separator: ", "))")
    exit(0)
case "default":
    guard args.count > 1, let d = resolve(args[1]) else { print("device not found"); exit(1) }
    do { try AudioDevices.setDefaultOutput(d.id); print("default output -> \(d.name)") } catch { print(error); exit(1) }
    exit(0)
case "native":
    let sub = args.dropFirst().first ?? "list"
    switch sub {
    case "create":
        guard args.count > 2, let hp = resolve(args[2]) else { print("headphones not found"); exit(1) }
        do {
            let r = try NativeSpatialRoute.create(for: hp)
            print("created \(r.name) uid=\(r.aggregateUID) id=\(r.aggregateID) anchor=\(r.speakerUID)")
            if let info = AudioDevices.info(for: r.aggregateID) {
                let stereo = (try? AudioObject.getArray(r.aggregateID, .init(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput), of: UInt32.self)) ?? []
                print("  out channels=\(info.outputChannels) rate=\(info.nominalSampleRate) stereo=\(stereo)")
            }
        } catch { print("error: \(error)"); exit(1) }
    case "destroy":
        if args.count > 2, let hp = resolve(args[2]) {
            NativeSpatialRoute.destroy(uid: NativeSpatialRoute.aggregateUID(forHeadphoneUID: hp.uid))
        } else {
            NativeSpatialRoute.destroyAll()
        }
        print("destroyed")
    default:
        for r in NativeSpatialRoute.existingRoutes() {
            print("\(r.name)  uid=\(r.uid) out=\(r.outputChannels) headphones=\(NativeSpatialRoute.headphoneUID(ofAggregate: r.id) ?? "?")")
        }
    }
    exit(0)
case "update":
    Task.detached {
        do {
            let have = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
            let r = try await AppUpdate.latest()
            print("this copy \(have), latest release \(r.version)")
            if args.contains("--install"), AppUpdate.isNewer(r.version, than: have) {
                try await AppUpdate.install(r, over: Bundle.main.bundleURL)
                print("installed \(r.version) at \(Bundle.main.bundlePath)")
            }
            exit(0)
        } catch { print("update: \(error.localizedDescription)"); exit(1) }
    }
    dispatchMain()
case "engine":
    exit(EngineCLI.run(Array(args.dropFirst())))
default:
    exit(usage())
}
