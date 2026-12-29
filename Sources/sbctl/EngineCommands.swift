import CoreAudio
import Darwin
import Foundation
import SpatialBridgeCore

/// `sbctl engine ...` — exercises SpatialEngine against real hardware.
public enum EngineCLI {
    public static func run(_ args: [String]) -> Int32 {
        guard let sub = args.first else { return help() }
        let opts = Options(Array(args.dropFirst()))
        switch sub {
        case "devices": return devices()
        case "processes":
            for p in AudioProcesses.list().sorted(by: { $0.bundleID < $1.bundleID }) {
                print("\(p.isRunningOutput ? "*" : " ") pid \(String(p.pid).padding(toLength: 6, withPad: " ", startingAt: 0)) obj \(String(p.objectID).padding(toLength: 5, withPad: " ", startingAt: 0)) \(p.bundleID)")
            }
            return 0
        case "selftest": return selfTest()
        case "renderdump":
            // renderdump <dir> [rate]: impulse response of every 9.1.6 channel through the full render
            // path, plus noise in all channels at once and channel by channel (nothing may go missing).
            let dir = args.dropFirst().first ?? ".", rate = Double(args.dropFirst(2).first ?? "") ?? 48000
            func noise(_ n: Int, _ c: Int) -> Float {
                var x = UInt32(truncatingIfNeeded: n &* 2_654_435_761 &+ c &* 40_503 &+ 1)
                x ^= x << 13; x ^= x >> 17; x ^= x << 5; x ^= x << 13; x ^= x >> 17; x ^= x << 5
                return Float(Int32(bitPattern: x)) / 2147483648.0 * 0.05
            }
            func save(_ name: String, _ r: (left: [Float], right: [Float])) throws {
                try (r.left + r.right).withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
            do {
                let n = Int(rate / 2)
                try save("all.f32", SpatialEngine.renderOffline(sampleRate: rate, frames: n, fill: noise))
                for ch in 0..<16 {
                    try save("ir_\(ch).f32", SpatialEngine.renderOffline(sampleRate: rate, frames: n) { $0 == 0 && $1 == ch ? 1 : 0 })
                    try save("one_\(ch).f32", SpatialEngine.renderOffline(sampleRate: rate, frames: n) { $1 == ch ? noise($0, ch) : 0 })
                }
                return 0
            } catch { print("error: \(error)"); return 1 }
        case "hrtfdump":
            // Raw float32 L/R impulse responses per speaker (for offline tonal-balance analysis).
            let dir = args.dropFirst().first ?? "."
            do {
                for (i, s) in try SpatialEngine.speakerImpulses().enumerated() {
                    var data = Data()
                    for k in 0..<s.left.count { var a = s.left[k], b = s.right[k]; data.append(Data(bytes: &a, count: 4)); data.append(Data(bytes: &b, count: 4)) }
                    try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(String(format: "%02d_%@_%g_%g.f32", i, s.name, s.azimuth, s.elevation)))
                }
                return 0
            } catch { print("error: \(error)"); return 1 }
        case "tone":
            if let spec = opts["labels"] {
                guard let labels = toneLabels(spec) else {
                    print("bad --labels: use atmos_max, atmos916, atmos714 or space/comma-separated AudioChannelLabel values (1...32)")
                    return 2
                }
                return runEngine(source: { _ in .testSignalLabels(labels: labels) }, opts: opts, defaultSeconds: 5)
            }
            let ch = Int(opts["channels"] ?? "2") ?? 2
            if opts["stereo-in-16"] != nil || opts["stereo-lead"] != nil {
                let lead = Double(opts["stereo-lead"] ?? "") ?? 2.5
                let n = opts["channels"] == nil ? 16 : ch
                return runEngine(source: { _ in .testSignalStereoLead(channels: n, stereoSeconds: lead) }, opts: opts, defaultSeconds: 5)
            }
            return runEngine(source: { _ in .testSignal(channels: ch) }, opts: opts, defaultSeconds: 5)
        case "tap":
            return runEngine(source: { out in .systemTap(outputDeviceUID: out) }, opts: opts, defaultSeconds: 10)
        case "apptap":
            guard let b = opts["bundle"] else { print("apptap requires --bundle <bundle id>[,<bundle id>...]"); return 2 }
            let ids = b.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            let procs = AudioProcesses.list().filter { p in ids.contains { p.bundleID == $0 || p.bundleID.hasPrefix($0 + ".") } }
            print("matching audio processes: " + (procs.isEmpty ? "none (engine waits for them)" :
                procs.map { "\($0.bundleID) pid \($0.pid)\($0.isRunningOutput ? " [playing]" : "")" }.joined(separator: ", ")))
            return runEngine(source: { _ in .processTap(bundleIDs: ids) }, opts: opts, defaultSeconds: 10)
        case "loopback":
            guard let input = opts["input"] else { print("loopback requires --input <uid>"); return 2 }
            return runEngine(source: { _ in .loopbackDevice(uid: input) }, opts: opts, defaultSeconds: 10)
        case "align": return align(opts)
        default:
            return help()
        }
    }

    /// Measure every output's latency with a microphone, align, and measure again through the delays.
    static func align(_ opts: Options) -> Int32 {
        guard let mic = opts["mic"], let spec = opts["outputs"], let targets = parseOutputs(spec, opts: opts), !targets.isEmpty else {
            print("align requires --outputs \"uid1[:delayMS],uid2...\" and --mic <uid> (plays audible noise bursts)"); return 2
        }
        let source: SpatialSource = opts["input"].map { .loopbackDevice(uid: $0) } ?? .testSignal(channels: 2)
        var config = SpatialEngineConfiguration(source: source, outputDeviceUID: targets[0].deviceUID)
        config.mode = .off
        config.outputs = targets
        let engine = SpatialEngine()
        do { try engine.start(config) } catch { print("start failed: \(error)"); return 1 }
        var code: Int32?
        Task { @MainActor in
            do {
                for through in [false, true] {
                    let r = try await engine.measureLatency(microphoneUID: mic, throughDelays: through)
                    print(through ? "through the delays:" : "devices alone:")
                    for t in config.outputs {
                        print("  \(t.deviceUID): " + (r[t.deviceUID].map { String(format: "%.2f ms (jitter %.2f)", $0.latencyMS, $0.jitterMS) } ?? "not heard"))
                    }
                    if !through, r.count == targets.count, let slowest = r.values.map(\.latencyMS).max(), opts["keep-delays"] == nil {
                        for i in config.outputs.indices { config.outputs[i].delayMS = slowest - r[config.outputs[i].deviceUID]!.latencyMS }
                        try engine.update(config)
                    }
                }
                code = 0
            } catch { print("error: \(error)"); code = 1 }
        }
        while code == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        engine.stop()
        return code!
    }

    /// Named label sets (match Driver/configure-identity.sh presets) or a raw list.
    static func toneLabels(_ spec: String) -> [UInt32]? {
        let l916: [UInt32] = [1, 2, 3, 4, 5, 6, 33, 34, 35, 36, 13, 15, 49, 51, 52, 54]
        switch spec {
        case "atmos916": return l916
        case "atmos714": return [1, 2, 3, 4, 5, 6, 33, 34, 13, 15, 52, 54]
        case "atmos_max": return l916 + [7, 8, 9, 14, 12, 17]
        default:
            let parts = spec.split(whereSeparator: { $0 == " " || $0 == "," })
            let values = parts.compactMap { UInt32($0) }
            guard values.count == parts.count, (1...32).contains(values.count) else { return nil }
            return values
        }
    }

    static func help() -> Int32 {
        print("""
        usage: sbctl engine <command> [options]
          devices                                   list devices (uid, in/out channels, rate)
          processes                                 audio process objects (* = playing) for apptap --bundle
          selftest                                  offline impulse test of AUSpatialMixer (ITD/ILD per direction)
          tone     [--output <uid>] [--channels 1...32] [--seconds 5]   (12 = 7.1.4, 16 = Atmos 9.1.6)
                   [--labels atmos_max|atmos916|atmos714|"1 2 3 ..."]   explicit channel layout (overrides --channels)
                   [--stereo-in-16 [--stereo-lead <sec, default 2.5>]]   stereo-only on ch0/1 of a 16-ch signal
                                                         (or --channels N), then all channels at once
          tap      [--output <uid>] [--seconds 10]
          apptap   --bundle <id>[,<id>...] [--outputs ...|--output <uid>] [--seconds 10]
                   per-app process tap (app muted at its own output while tapped; helpers "<id>.*" included)
                   [--also <id>]  run a second engine instance tapping <id> to the same outputs
          loopback --input <uid> [--output <uid>] [--seconds 10]
          align    --outputs ... --mic <uid> [--input <uid>] [--keep-delays]   measure latencies by microphone and align
        multi-output (tone / loopback / tap):
          --outputs "uid1[:delayMS[:binaural|stereo]],uid2..."   play to every listed output (UID or name);
                                                         clock master = --output if listed, else the first
          --eq uid=preset[,uid=preset]        EQ preset per output (Bass Boost, Vocal, Loudness, ...)
          --solo <channel>                    isolate one speaker channel (0-based, 9.1.6 order)
          --out-gain uid=dB[,...]   --mute uid[,uid]   --trim uid=L/R[,...] (ms)
          --toggle <sec> --toggle-what outputs   cycle live changes: delay, EQ, style, mute (no restart)
        common options:
          --mode off|fixed|headTracked   --hrtf auto|on|off
          --tuning system|dry   (system: the macOS headphone tuning with its room, for surround / Atmos)
          --style (or --stereo-style) virtualSpeakers|ambienceBed|upmix916|appleSpatial
                (upmix916: stereo -> 9.1.6; appleSpatial: Apple's own stereo spatializer; both fixed mode)
          --gain <dB>   --distance <m>
          --toggle <sec> [--toggle-what mode|style|hrtf]
          (live update() every <sec>: mode off<->fixed, stereo style, or HRTF on<->off)
        --output defaults to the current default output device.
        """)
        return 2
    }

    struct Options {
        var values: [String: String] = [:]
        init(_ args: [String]) {
            var i = 0
            while i < args.count {
                let a = args[i]
                if a.hasPrefix("--") {
                    let key = String(a.dropFirst(2))
                    if i + 1 < args.count, !args[i + 1].hasPrefix("--") { values[key] = args[i + 1]; i += 1 } else { values[key] = "1" }
                }
                i += 1
            }
        }
        subscript(_ k: String) -> String? { values[k] }
    }

    static func devices() -> Int32 {
        let def = SpatialEngine.defaultOutputDeviceUID()
        for d in SpatialEngine.listDevices() {
            let mark = d.uid == def ? "*" : " "
            print("\(mark) \(d.name.padding(toLength: 32, withPad: " ", startingAt: 0)) in:\(String(d.inputChannels).padding(toLength: 3, withPad: " ", startingAt: 0)) out:\(String(d.outputChannels).padding(toLength: 3, withPad: " ", startingAt: 0)) \(Int(d.sampleRate))Hz  \(d.transportName.padding(toLength: 10, withPad: " ", startingAt: 0)) uid=\(d.uid)")
        }
        return 0
    }

    static func selfTest() -> Int32 {
        print("offline AUSpatialMixer impulse response (48 kHz, headphones, point source @1 m)")
        print("   az    el   ITD(samples)  ITD(us)  ILD L/R(dB)")
        let dirs: [(Float, Float)] = [(-90, 0), (-30, 0), (0, 0), (30, 0), (90, 0), (-110, 0), (-150, 0), (180, 0), (-45, 45), (45, 45),
                                      (-60, 0), (60, 0), (-90, 45), (90, 45)]  // 9.1.6 wides + top-middle
        for (az, el) in dirs {
            do {
                let m = try SpatialEngine.measureImpulse(azimuth: az, elevation: el)
                print(String(format: "%5.0f %5.0f   %6d       %6.0f    %6.1f", az, el, m.itdSamples,
                             Double(m.itdSamples) / 48000 * 1e6, m.ildDB))
            } catch {
                print("az \(az): \(error)"); return 1
            }
        }
        let ot = SpatialEngine.outputDSPSelfTest()
        print(String(format: "output EQ (peak +6 dB @ 1 kHz, Q 1): 100 Hz %+.2f dB, 1 kHz %+.2f dB, 10 kHz %+.2f dB", ot.eqGainDB100, ot.eqGainDB1k, ot.eqGainDB10k))
        print("output delay (10 ms, right trim 2.5 ms): L at \(ot.delayMeasuredL) (expect \(ot.delayExpectedL)), R at \(ot.delayMeasuredR) (expect \(ot.delayExpectedR))")
        print("output downmix bit-exact for stereo-only input: 2-ch \(ot.downmixBitExact2ch ? "yes" : "NO"), 16-ch \(ot.downmixBitExact16ch ? "yes" : "NO")")
        print("output DSP: \(ot.passed ? "PASS" : "FAIL")")
        do {
            let pc = try SpatialEngine.speakerPlacementCheck()
            for l in ["7.1.4", "9.1.6"] {
                print("speaker positions vs Apple's own \(l) placement (difference dB, below -100 = identical): "
                      + pc.rows.filter { $0.layout == l }.map { String(format: "%@ %.0f", $0.name, $0.mismatchDB) }.joined(separator: "  "))
            }
            print("speaker positions: \(pc.passed ? "PASS" : "FAIL")")
        } catch { print("speaker positions: error \(error)") }
        do {
            let st = try SpatialEngine.systemTuningSelfTest()
            for r in st.rows {
                print(String(format: "macOS headphone tuning, %@ at %.0f kHz: room rings %.0f ms (%.1f dB of the sound; without the tuning %.1f ms), LFE vs centre %+.1f dB (without %+.1f), %d settings equal to the macOS files, %d different%@  %@",
                             r.layout, r.sampleRate / 1000, r.roomMS, r.roomDB, r.dryRoomMS, r.lfeDB, r.dryLFEDB, r.verified, r.differences.count,
                             r.differences.isEmpty ? "" : " (" + r.differences.joined(separator: ", ") + ")", r.passed ? "PASS" : "FAIL"))
            }
            print("macOS headphone tuning: \(st.passed ? "PASS" : "FAIL")")
        } catch { print("macOS headphone tuning: error \(error)") }
        do {
            let st = try SpatialEngine.appleStereoSelfTest()
            func db(_ v: [Float]) -> String { zip(["L", "R", "C", "LFE", "Ls", "Rs"], v).map { String(format: "%@ %.0f", $0.0, $0.1) }.joined(separator: " ") }
            for r in st.rows {
                print(String(format: "Apple spatial upmix at %.0f kHz: same sound in both channels -> %@ dB; unrelated -> %@ dB; delay %.1f ms (at least %.1f); output %+.1f dB, peak %.2f; %d render errors; %d settings equal to the macOS files, %d different  %@",
                             r.sampleRate / 1000, db(r.sameDB), db(r.unrelatedDB), Double(r.delay) / r.sampleRate * 1000, Double(r.declaredDelay) / r.sampleRate * 1000, r.outputDB, r.peak, r.renderErrors, r.verified, r.differences.count, r.passed ? "PASS" : "FAIL"))
            }
            print("Apple spatial upmix: \(st.passed ? "PASS" : "FAIL")")
        } catch { print("Apple spatial upmix: error \(error)") }
        print("update check: \(AppUpdate.selfTest() ? "PASS" : "FAIL")")
        for r in EQSettings.appleEarphoneSelfTest() {
            print(String(format: "Apple earphone EQ \"%@\": %@", r.name, r.maxDifferenceDB.map { String(format: "largest difference from Apple's EQ unit %.3f dB, loudest point %+.2f dB  %@", $0, r.peakDB, $0 < 0.05 && r.peakDB <= 0.05 ? "PASS" : "FAIL") } ?? "Apple's file or EQ unit not available on this Mac  SKIPPED"))
        }
        let at = SpatialEngine.alignmentSelfTest()
        func ms(_ v: [Double?]) -> String { v.map { $0.map { String(format: "%.1f", $0) } ?? "-" }.joined(separator: " / ") }
        for r in at.rows { print("alignment, \(r.title): true \(ms(r.expected)) ms, measured \(ms(r.found)) ms  \(r.passed ? "PASS" : "FAIL")") }
        print(String(format: "10 000 ms delay: %d samples off; mute takes effect after %.0f ms", at.longDelayError, at.muteMS))
        print("output alignment: \(at.passed ? "PASS" : "FAIL")")
        let dt = SpatialEngine.dynamicEQSelfTest()
        func row(_ v: [Float]) -> String { v.map { String(format: "%+5.1f", $0) }.joined(separator: " ") }
        print("dynamic EQ bands (Hz):      " + EQSettings.graphicFrequencies.map { String(format: "%5@", $0 >= 1000 ? "\(Int($0 / 1000))k" : "\(Int($0))") }.joined(separator: " "))
        print("  analyser, 1 kHz sine (dB):" + row(dt.sineBandsDB).dropFirst(0))
        print("  balanced mix, gains:      " + row(dt.balancedGains))
        print("  bass-heavy mix, gains:    " + row(dt.bassHeavyGains))
        print("  quiet passage, gains:     " + row(dt.quietGains))
        print("dynamic EQ: \(dt.passed ? "PASS" : "FAIL")")
        var resOK = true
        for sr in [44100.0, 48000, 96000, 192000] {
            let rt = SpatialEngine.resamplerSelfTest(sampleRate: sr)
            let cells = zip(rt.frequencies, zip(rt.gainsDB, rt.wobbleDB)).map { f, gw in
                String(format: "%@ %+.2f/%.2f", f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))", gw.0, gw.1)
            }
            print(String(format: "loopback resampler %3.0f kHz, %d taps, ratio %.5f (gain/wobble dB): ", sr / 1000, rt.taps, rt.ratio)
                  + cells.joined(separator: "  ") + "  " + (rt.passed ? "PASS" : "FAIL"))
            resOK = resOK && rt.passed
        }
        let lin = SpatialEngine.resamplerSelfTest(sampleRate: 48000, linear: true)
        print("  (reference, old linear interpolation at 48 kHz: " + zip(lin.frequencies, zip(lin.gainsDB, lin.wobbleDB)).map { f, gw in
            String(format: "%@ %+.2f/%.2f", f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))", gw.0, gw.1) }.joined(separator: "  ") + ")")
        for (a, b) in [(192000.0, 48000.0), (96000, 48000), (192000, 44100), (48000, 44100), (44100, 48000), (48000, 96000)] {
            let r = SpatialEngine.outputResamplerSelfTest(from: a, to: b)
            print(String(format: "output converter %3.0f -> %2.0f kHz, %d taps (dB): ", a / 1000, b / 1000, r.taps)
                + zip(r.frequencies, r.gainsDB).map { String(format: "%@ %+.3f", $0 >= 1000 ? "\(Int($0 / 1000))k" : "\(Int($0))", $1) }.joined(separator: "  ")
                + String(format: "  residual %.0f", r.residualDB) + (r.aliasDB.map { String(format: "  alias %.0f", $0) } ?? "") + (r.passed ? "  PASS" : "  FAIL"))
            resOK = resOK && r.passed
        }
        return ot.passed && dt.passed && resOK ? 0 : 1
    }

    /// Private multi-output aggregates visible to this process.
    static func multiAggregates() -> [String] {
        SpatialEngine.listDevices().map(\.uid).filter { $0.hasPrefix(SpatialBridgeIDs.multiAggregatePrefix) }
    }

    /// Device UID by exact UID, else by (case-insensitive) name, among output devices.
    static func outputUID(_ s: String) -> String? {
        let devs = SpatialEngine.listDevices()
        if devs.contains(where: { $0.uid == s }) { return s }
        return devs.first { $0.outputChannels > 0 && $0.name.localizedCaseInsensitiveContains(s) }?.uid
    }

    /// `uid[:delayMS[:style]]` entries (UIDs may contain ':'; the longest prefix naming a device wins).
    static func parseOutputs(_ spec: String, opts: Options) -> [OutputTarget]? {
        var targets: [OutputTarget] = []
        for entry in spec.split(separator: ",").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !entry.isEmpty {
            let parts = entry.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            var found: (uid: String, rest: [String])?
            for cut in stride(from: parts.count, through: max(parts.count - 2, 1), by: -1) {
                if let uid = outputUID(parts[0..<cut].joined(separator: ":")) { found = (uid, Array(parts[cut...])); break }
            }
            guard let f = found else { print("--outputs: no output device matches \"\(entry)\""); return nil }
            var t = OutputTarget(deviceUID: f.uid)
            if f.rest.count >= 1 {
                guard let d = Float(f.rest[0]) else { print("--outputs: bad delay in \"\(entry)\""); return nil }
                t.delayMS = d
            }
            if f.rest.count >= 2 {
                guard let st = OutputRenderStyle(rawValue: f.rest[1]) else { print("--outputs: style must be binaural or stereo"); return nil }
                t.style = st
            }
            targets.append(t)
        }
        func perOutput(_ key: String, _ apply: (inout OutputTarget, String) -> Bool) -> Bool {
            guard let v = opts[key] else { return true }
            for item in v.split(separator: ",") {
                let kv = String(item)
                let (k, val): (String, String)
                if let eq = kv.lastIndex(of: "=") { (k, val) = (String(kv[..<eq]), String(kv[kv.index(after: eq)...])) } else { (k, val) = (kv, "") }
                guard let uid = outputUID(k), let i = targets.firstIndex(where: { $0.deviceUID == uid }) else {
                    print("--\(key): \"\(k)\" is not one of --outputs"); return false
                }
                guard apply(&targets[i], val) else { print("--\(key): bad value \"\(val)\""); return false }
            }
            return true
        }
        func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let ok = perOutput("eq") { t, v in
            if norm(v) == norm(DynamicEQ.presetName) { t.eq = .dynamic; return true }
            guard let name = (EQSettings.presetGains.map(\.name) + EQSettings.applePresets.map(\.name)).first(where: { norm($0) == norm(v) }) else { return false }
            t.eq = EQSettings.preset(name)
            return true
        } && perOutput("out-gain") { t, v in
            guard let g = Float(v) else { return false }
            t.gainDB = g
            return true
        } && perOutput("mute") { t, _ in
            t.muted = true
            return true
        } && perOutput("trim") { t, v in
            let lr = v.split(separator: "/").compactMap { Float($0) }
            guard lr.count == 2 else { return false }
            t.leftTrimMS = lr[0]; t.rightTrimMS = lr[1]
            return true
        }
        return ok && !targets.isEmpty ? targets : nil
    }

    /// User + system CPU time of this process, seconds.
    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    static func db(_ v: Float) -> String {
        v <= 0.000_01 ? "  -inf" : String(format: "%6.1f", 20 * log10f(v))
    }

    static func line(_ s: SpatialEngineStatus, t: Double) -> String {
        let ins = s.channelLevels.map(db).joined(separator: " ")
        var out = String(format: "[%5.1fs] run=%@ mode=%@ %dch@%.0f fmt=%@%@ frames=%lld under=%d over=%d hrtfPers=%@ out[L R]=%@ %@ dBFS",
                         t, s.isRunning ? "y" : "n", s.effectiveMode.rawValue, s.inputChannels, s.sampleRate,
                         s.detectedFormat.displayName, s.appleStereoActive ? " (Apple spatial upmix)" : s.upmixActive ? " (upmixed 9.1.6)" : "", s.renderedFrames, s.underruns, s.overruns,
                         s.personalizedHRTFActive ? "y" : "n", db(s.outputLevels[0]), db(s.outputLevels[1]))
        out += (s.appleStereoActive ? "\n         Apple 5.1 (L R C LFE Ls Rs) dBFS: " : s.upmixActive ? "\n         virtual 9.1.6 dBFS: " : "\n         in dBFS: ") + ins
        for (uid, l) in s.outputLevelsByDevice.sorted(by: { $0.key < $1.key }) {
            out += String(format: "\n         out %@: %@ %@ dBFS  lat %.1f ms", String(uid.prefix(40)), db(l[0]), db(l[1]), s.outputLatencyMS[uid] ?? -1)
        }
        if s.systemTuningActive {
            out += "\n         rendering: macOS headphone tuning, \(s.tuningVerified) values equal to the system files, \(s.tuningDifferences.count) different"
                + (s.tuningDifferences.isEmpty ? "" : " (" + s.tuningDifferences.joined(separator: ", ") + ")")
        }
        if let f = s.tuningFallback { out += "\n         rendering fallback: \(f)" }
        if let n = s.notice { out += "\n         notice: \(n)" }
        if let e = s.lastError { out += "\n         ERROR: \(e)" }
        return out
    }

    static func runEngine(source: (String) -> SpatialSource, opts: Options, defaultSeconds: Double) -> Int32 {
        guard let output = opts["output"] ?? SpatialEngine.defaultOutputDeviceUID() else {
            print("no output device"); return 1
        }
        var config = SpatialEngineConfiguration(source: source(output), outputDeviceUID: output)
        if let m = opts["mode"] { guard let v = SpatialRenderMode(rawValue: m) else { print("bad --mode"); return 2 }; config.mode = v }
        if let t = opts["tuning"] { guard let v = RenderTuning(rawValue: t) else { print("bad --tuning"); return 2 }; config.tuning = v }
        if let h = opts["hrtf"] { guard let v = HRTFMode(rawValue: h) else { print("bad --hrtf"); return 2 }; config.hrtf = v }
        if let st = opts["style"] ?? opts["stereo-style"] {
            guard let v = StereoStyle(rawValue: st) else { print("bad --style / --stereo-style"); return 2 }
            config.stereoStyle = v
        }
        if let g = opts["gain"], let v = Float(g) { config.outputGainDB = v }
        if let d = opts["distance"], let v = Float(d) { config.speakerDistance = v }
        let seconds = Double(opts["seconds"] ?? "") ?? defaultSeconds
        let toggle = Double(opts["toggle"] ?? "") ?? 0
        if let spec = opts["outputs"] {
            guard let targets = parseOutputs(spec, opts: opts) else { return 2 }
            config.outputs = targets
            if opts["output"] == nil, let first = targets.first { config.outputDeviceUID = first.deviceUID }
            for t in targets {
                print(String(format: "  output %@: delay %.0f ms trims %.1f/%.1f ms gain %+.1f dB%@ style %@ eq %@",
                             t.deviceUID, t.delayMS, t.leftTrimMS, t.rightTrimMS, t.gainDB, t.muted ? " MUTED" : "",
                             t.style.rawValue, t.eq.isNeutral ? "off" : t.eq.presetName))
            }
        }
        let baseConfig = config
        var toggleStep = 0

        print("engine: source=\(config.source) output=\(config.outputDeviceUID) mode=\(config.mode.rawValue) hrtf=\(config.hrtf.rawValue) style=\(config.stereoStyle.rawValue)")
        let engine = SpatialEngine()
        var maxOut: Float = 0
        var updates = 0
        var formatsSeen: [DetectedFormat] = []
        var lastUpmix = false
        let t0 = Date()
        engine.onStatusChange = { s in
            updates += 1
            maxOut = max(maxOut, s.outputLevels.max() ?? 0)
            if s.isRunning && !formatsSeen.contains(s.detectedFormat) { formatsSeen.append(s.detectedFormat) }
            if updates % 10 == 0 {
                for (uid, d) in s.dynamicEQ.sorted(by: { $0.key < $1.key }) {
                    print(String(format: "   -> [%5.2fs] dynamic EQ %@ level %.0f dB %@: %@", Date().timeIntervalSince(t0),
                                 uid, d.levelDB, d.active ? "live" : "idle",
                                 d.gains.map { String(format: "%+.1f", $0) }.joined(separator: " ")))
                }
            }
            if s.isRunning && s.upmixActive != lastUpmix {
                lastUpmix = s.upmixActive
                print(String(format: "   -> [%5.2fs] upmix %@ (fmt=%@)", Date().timeIntervalSince(t0),
                             s.upmixActive ? "ENGAGED" : "released", s.detectedFormat.displayName))
            }
        }
        do { try engine.start(config) } catch {
            print("start failed: \(error)")
            return 1
        }
        if let v = opts["solo"], let n = Int(v) { engine.soloChannel = n; print("solo: channel \(n)") }
        var recordRate: Double = 0
        if opts["record"] != nil { recordRate = engine.startRecording(seconds: (Double(opts["seconds"] ?? "10") ?? 10) + 1) }
        // apptap --also <bundle>: a second, independent engine instance in this process (coexistence test).
        var second: SpatialEngine?
        if let also = opts["also"] {
            var c2 = config
            c2.source = .processTap(bundleIDs: also.split(separator: ",").map(String.init))
            let e2 = SpatialEngine()
            do { try e2.start(c2); second = e2; print("second engine: source=\(c2.source)") } catch { print("second engine start failed: \(error)") }
        }

        var interrupted = false
        signal(SIGINT, SIG_IGN)
        let sig = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sig.setEventHandler { interrupted = true }
        sig.resume()

        let begin = Date()
        let cpuStart = cpuSeconds()
        var nextPrint = 1.0
        var nextToggle = toggle
        while !interrupted {
            let t = Date().timeIntervalSince(begin)
            if t >= seconds { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            if toggle > 0 && t >= nextToggle {
                nextToggle += toggle
                var c = engine.configuration ?? config
                let what = opts["toggle-what"] ?? "mode"
                switch what {
                case "outputs":
                    // Live per-output changes; the engine must not restart (frames keep counting).
                    guard !c.outputs.isEmpty else { break }
                    let last = c.outputs.count - 1
                    let base = baseConfig.outputs
                    var desc = ""
                    switch toggleStep % 4 {
                    case 0:
                        c.outputs[last].delayMS = c.outputs[last].delayMS == base[last].delayMS ? (base[last].delayMS == 0 ? 200 : 0) : base[last].delayMS
                        desc = "delay[\(last)] = \(Int(c.outputs[last].delayMS)) ms"
                    case 1:
                        c.outputs[0].eq = c.outputs[0].eq.presetName == "Bass Boost" ? base[0].eq : EQSettings.preset("Bass Boost")
                        desc = "eq[0] = \(c.outputs[0].eq.isNeutral ? "off" : c.outputs[0].eq.presetName)"
                    case 2:
                        c.outputs[0].style = c.outputs[0].style == .binaural ? .stereo : .binaural
                        desc = "style[0] = \(c.outputs[0].style.rawValue)"
                    default:
                        c.outputs[last].muted.toggle()
                        desc = "muted[\(last)] = \(c.outputs[last].muted)"
                    }
                    toggleStep += 1
                    let before = engine.status.renderedFrames
                    do { try engine.update(c) } catch { print("update failed: \(error)") }
                    let after = engine.status.renderedFrames
                    print("   -> live update: \(desc)\(after < before ? "  (ENGINE RESTARTED)" : "")")
                    continue
                case "style": c.stereoStyle = c.stereoStyle == .virtualSpeakers ? .ambienceBed : .virtualSpeakers
                case "hrtf": c.hrtf = c.hrtf == .off ? .on : .off
                default: c.mode = c.mode == .off ? (config.mode == .off ? .fixed : config.mode) : .off
                }
                do {
                    try engine.update(c)
                    print("   -> update(mode: \(c.mode.rawValue), style: \(c.stereoStyle.rawValue), hrtf: \(c.hrtf.rawValue))")
                } catch { print("update failed: \(error)") }
            }
            if t >= nextPrint {
                nextPrint += 1
                print(line(engine.status, t: t))
            }
        }
        let final = engine.status
        let cpuPct = (cpuSeconds() - cpuStart) / max(Date().timeIntervalSince(begin), 0.001) * 100
        let multiWhileRunning = multiAggregates()
        if let e2 = second {
            let s2 = e2.status
            print(String(format: "second engine: frames=%lld underruns=%d out L/R %@ %@ dBFS notice=%@ error=%@", s2.renderedFrames, s2.underruns,
                         db(s2.outputLevels[0]), db(s2.outputLevels[1]), s2.notice ?? "-", s2.lastError ?? "none"))
            e2.stop()
        }
        if let path = opts["record"] {
            let samples = engine.takeRecording()
            writeStereoWAV(path: path, samples: samples, rate: recordRate)
            print(String(format: "recorded %d frames @ %.0f Hz -> %@", samples.count / 2, recordRate, path))
        }
        engine.stop()
        sig.cancel()
        signal(SIGINT, SIG_DFL)
        if !config.outputs.isEmpty {
            // Destruction is reflected in the HAL device list asynchronously.
            for _ in 0..<40 where !multiAggregates().isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            print("      multi-output aggregates: \(multiWhileRunning.count) while running\(multiWhileRunning.isEmpty ? "" : " (\(multiWhileRunning.joined(separator: ", ")))"), \(multiAggregates().count) after stop")
            for (uid, l) in final.outputLevelsByDevice.sorted(by: { $0.key < $1.key }) {
                print(String(format: "      output %@: final L/R %@ %@ dBFS, latency %.1f ms", uid, db(l[0]), db(l[1]), final.outputLatencyMS[uid] ?? -1))
            }
        }
        print(String(format: "done: frames=%lld underruns=%d overruns=%d peakOutRMS=%@ dBFS statusCallbacks=%d cpu=%.1f%% (process, of one core) error=%@",
                     final.renderedFrames, final.underruns, final.overruns, db(maxOut), updates, cpuPct, final.lastError ?? "none"))
        print("      formats seen: \(formatsSeen.map(\.displayName).joined(separator: " -> ")) (final: \(final.detectedFormat.displayName))")
        return final.renderedFrames > 0 && final.lastError == nil ? 0 : 1
    }
}


/// Write interleaved stereo float32 samples as a 32-bit float WAV.
func writeStereoWAV(path: String, samples: [Float], rate: Double) {
    var d = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
    let bytes = UInt32(samples.count * 4)
    d.append("RIFF".data(using: .ascii)!); u32(36 + bytes); d.append("WAVE".data(using: .ascii)!)
    d.append("fmt ".data(using: .ascii)!); u32(16); u16(3); u16(2); u32(UInt32(rate)); u32(UInt32(rate) * 8); u16(8); u16(32)
    d.append("data".data(using: .ascii)!); u32(bytes)
    samples.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
    try? d.write(to: URL(fileURLWithPath: path))
}
