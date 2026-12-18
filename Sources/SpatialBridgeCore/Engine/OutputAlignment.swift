import Accelerate
import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// MARK: - Output alignment
//
// Bluetooth devices do not report how late they really play (codec, radio and the device's own buffer), so
// the delay between outputs is measured acoustically: one after the other, every output plays its own short
// noise burst a few times, a microphone records them, and a matched filter finds each burst's arrival.

// MARK: Test sounds (render thread)

struct SEProbeEvent {
    var code: Int
    var chain: Int     // -1 = every output
    var start: Int     // frame
}

/// What to play. `throughDelay` = injected before the delay lines (checks the alignment, by-ear clicks);
/// otherwise at the end of the chain (measures the device alone).
struct SEProbePlan {
    var codes: [[Float]]
    var events: [SEProbeEvent]
    var amplitude: Float
    var throughDelay: Bool
    var loopFrames = 0     // 0 = once
}

struct SEProbeState {
    var codes: UnsafeMutablePointer<Float>     // codeCount x codeLen
    var codeLen: Int
    var events: UnsafeMutablePointer<SEProbeEvent>
    var eventCount: Int
    var amplitude: Float
    var throughDelay: Bool
    var loopFrames: Int
    var frame: Int           // render thread
    var startHost: UInt64    // render thread, 0 until the first block
}

func seMakeProbe(_ plan: SEProbePlan) -> UnsafeMutablePointer<SEProbeState> {
    let len = plan.codes.map(\.count).max() ?? 0
    let codes = UnsafeMutablePointer<Float>.allocate(capacity: max(len * plan.codes.count, 1))
    codes.initialize(repeating: 0, count: max(len * plan.codes.count, 1))
    for (k, c) in plan.codes.enumerated() { for (i, v) in c.enumerated() { codes[k * len + i] = v } }
    let events = UnsafeMutablePointer<SEProbeEvent>.allocate(capacity: max(plan.events.count, 1))
    for (i, e) in plan.events.enumerated() { (events + i).initialize(to: e) }
    let p = UnsafeMutablePointer<SEProbeState>.allocate(capacity: 1)
    p.initialize(to: SEProbeState(codes: codes, codeLen: len, events: events, eventCount: plan.events.count,
                                  amplitude: plan.amplitude, throughDelay: plan.throughDelay, loopFrames: plan.loopFrames,
                                  frame: 0, startHost: 0))
    return p
}

func seFreeProbe(_ p: UnsafeMutablePointer<SEProbeState>) {
    p.pointee.codes.deallocate()
    p.pointee.events.deallocate()
    p.deallocate()
}

/// Add output `chain`'s test sounds to one block (both channels).
@inline(__always)
func seProbeMix(_ p: UnsafeMutablePointer<SEProbeState>, _ chain: Int, _ L: UnsafeMutablePointer<Float>, _ R: UnsafeMutablePointer<Float>,
                _ frames: Int, gain: Float) {
    let len = p.pointee.codeLen, loop = p.pointee.loopFrames, a = p.pointee.amplitude * gain
    for e in 0..<p.pointee.eventCount {
        let ev = p.pointee.events[e]
        if ev.chain >= 0 && ev.chain != chain { continue }
        let code = p.pointee.codes + ev.code * len
        var rel = p.pointee.frame - ev.start                 // position in the code at the block start
        if loop > 0 && rel >= 0 { rel %= loop }
        // A looping event may both end and restart inside one block.
        var from = max(-rel, 0)
        while from < frames {
            let pos = rel + from
            let n = min(len - pos, frames - from)
            if n > 0 { for i in 0..<n { let v = a * code[pos + i]; L[from + i] += v; R[from + i] += v } }
            if loop <= 0 { break }
            rel -= loop
            from = max(-rel, 0)
        }
    }
}

// MARK: Signals and analysis

enum SEAlignment {
    static let codeSeconds = 0.2
    static let repeats = 5
    static let slotSeconds = 0.34
    /// Longest latency looked for (AirPlay speakers take about 2 s).
    static let maxLatency = 3.0

    private static func mix(_ x: UInt64) -> UInt64 {
        var z = x &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    private static func unit(_ x: UInt64) -> Double { Double(mix(x) >> 11) / Double(1 << 53) }

    /// Burst of output `index`: 600–6600 Hz noise with its own fixed phases, peak 1. Defined in
    /// continuous time, so the engine's and the microphone's version match at any two sample rates.
    static func code(_ index: Int, rate: Double) -> [Float] {
        let n = Int(codeSeconds * rate)
        var acc = [Double](repeating: 0, count: n)
        for m in Int(600 * codeSeconds)...Int(6600 * codeSeconds) {
            let w = 2 * Double.pi * Double(m) / codeSeconds / rate
            let ph = 2 * Double.pi * unit(UInt64(index) << 32 | UInt64(m))
            let c = cos(w), s = sin(w)
            var re = cos(ph), im = sin(ph)
            for i in 0..<n { acc[i] += re; (re, im) = (re * c - im * s, re * s + im * c) }
        }
        let edge = 0.010 * rate
        for i in 0..<n {
            let d = Double(min(i, n - 1 - i))
            if d < edge { acc[i] *= 0.5 - 0.5 * cos(Double.pi * d / edge) }
        }
        let peak = acc.map(abs).max() ?? 1
        return acc.map { Float($0 / peak) }
    }

    /// Short 2 kHz tick for aligning by ear.
    static func click(rate: Double) -> [Float] {
        (0..<Int(0.012 * rate)).map { let t = Double($0) / rate; return Float(sin(2 * .pi * 2000 * t) * exp(-t / 0.002) * min(t / 0.0003, 1)) }
    }

    /// One output's turn: when its bursts start, and the latencies (s) looked for.
    struct Turn { var output: Int; var times: [Double]; var range: ClosedRange<Double>; var end: Double }

    /// Every output gets its own turn and the next one waits until this one must have been heard. (Bursts of
    /// several outputs in between each other are quicker, but in an echoing room a loud output then shows up
    /// in the result of one that was not heard at all.) The gaps are irregular, so that a neighbouring
    /// burst never sits at the same distance twice.
    static func schedule(_ outputs: [(output: Int, range: ClosedRange<Double>)]) -> [Turn] {
        var turns: [Turn] = [], at = 0.0
        for o in outputs {
            let times = (0..<repeats).map { at + (Double($0) + 0.3 * unit(UInt64($0) &+ 77)) * slotSeconds }
            let end = times.last! + codeSeconds + o.range.upperBound
            turns.append(Turn(output: o.output, times: times, range: o.range, end: end))
            at = end
        }
        return turns
    }

    /// Longest latency to expect from a device, by the way it is connected.
    static func longestLatency(transport: UInt32) -> Double {
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt,
             kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire: 0.4
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: 0.7     // TVs process sound with the picture
        case kAudioDeviceTransportTypeAirPlay: maxLatency
        default: 1.2
        }
    }

    struct Arrival { var latency: Double; var spread: Double; var level: Float }

    /// Find every output's latency in `rec` (mono, `rate` Hz). `origin` = time of the schedule's zero
    /// within the recording, in seconds. nil = that output was not heard reliably.
    static func analyze(_ rec: [Float], rate: Double, origin: Double, schedule: [Turn]) -> [Int: Arrival] {
        guard rec.count > 1000 else { return [:] }
        let codeLen = Int(codeSeconds * rate)
        var log2n = vDSP_Length(1)
        while (1 << log2n) < rec.count + codeLen { log2n += 1 }
        let n = 1 << Int(log2n)
        guard let fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [:] }
        defer { vDSP_destroy_fftsetup(fft) }
        func spectrum(_ x: [Float]) -> (re: [Float], im: [Float]) {
            var re = x + [Float](repeating: 0, count: n - x.count), im = [Float](repeating: 0, count: n)
            re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
                var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(fft, &z, 1, log2n, FFTDirection(FFT_FORWARD))
            } }
            return (re, im)
        }
        let R = spectrum(rec)
        var found: [Int: Arrival] = [:]
        for turn in schedule {
            let first = Int(((turn.range.lowerBound - 0.020) * rate).rounded())      // 20 ms early: the device's own clock offset
            let window = Int(turn.range.upperBound * rate) - first
            let T = spectrum(code(turn.output, rate: rate))
            // Correlation with the positive frequencies only: its magnitude is the envelope, no carrier ripple.
            var re = [Float](repeating: 0, count: n), im = re
            for k in 1..<(n / 2) {
                re[k] = R.re[k] * T.re[k] + R.im[k] * T.im[k]
                im[k] = R.im[k] * T.re[k] - R.re[k] * T.im[k]
            }
            re.withUnsafeMutableBufferPointer { r in im.withUnsafeMutableBufferPointer { i in
                var z = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                vDSP_fft_zip(fft, &z, 1, log2n, FFTDirection(FFT_INVERSE))
            } }
            // One row of envelope per repeat, indexed by latency.
            let rows: [[Float]] = turn.times.map { time in
                let at = Int(((origin + time) * rate).rounded()) + first
                return (0..<window).map { i in
                    let j = at + i
                    return j >= 0 && j < rec.count ? hypotf(re[j], im[j]) : 0
                }
            }
            // The median over the repeats keeps only what comes back at the same latency every time.
            let med = (0..<window).map { i in rows.map { $0[i] }.sorted()[repeats / 2] }
            guard let peak = med.indices.max(by: { med[$0] < med[$1] }), med[peak] > 0 else { continue }
            let floor = max(med.sorted()[window / 2], .leastNormalMagnitude)
            let clarity = Double(med[peak] / floor)
            guard clarity > 7 else { continue }
            // A real arrival is strong in (nearly) every repeat and at the same place; chance hits are not.
            // One repeat may be lost to a cough or a device waking up.
            func steady(_ p: Int, _ least: (_ row: [Float]) -> Float) -> [Int]? {
                let r = Int(0.0015 * rate)
                let own = rows.compactMap { row -> Int? in
                    let near = (max(p - r, 0)...min(p + r, window - 1)).max { row[$0] < row[$1] }!
                    return row[near] >= least(row) ? near : nil
                }.sorted()
                guard own.count >= repeats - 1 else { return nil }
                let same = own.filter { abs($0 - own[own.count / 2]) <= Int(0.0005 * rate) }
                return same.count >= repeats - 1 ? same : nil
            }
            let top = med[peak]
            guard var arrivals = steady(peak, { 0.5 * $0.max()! }) else { continue }
            // Direct sound first: a wall reflection may be louder than the path straight to the microphone.
            for i in max(peak - Int(0.025 * rate), 1)..<peak
            where med[i] >= max(0.25 * top, 3.5 * floor) && med[i] >= med[i - 1] && med[i] >= med[i + 1] {
                if let a = steady(i, { _ in 0.5 * med[i] }) { arrivals = a; break }
            }
            found[turn.output] = Arrival(latency: Double(arrivals[arrivals.count / 2] + first) / rate,
                                         spread: Double(arrivals.last! - arrivals.first!) / rate, level: top)
        }
        return found
    }
}

// MARK: Microphone

private struct SEMicState {
    var buf: UnsafeMutablePointer<Float>
    var cap: Int
    var pos: Int = 0
    var firstHost: UInt64 = 0
    var lastHost: UInt64 = 0
    var lastPos: Int = 0
}

private let seMicProc: AudioDeviceIOProc = { _, _, input, time, _, _, client in
    guard let client else { return noErr }
    let s = client.assumingMemoryBound(to: SEMicState.self)
    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    guard let b = abl.first, let d = b.mData, b.mNumberChannels > 0 else { return noErr }
    let nch = Int(b.mNumberChannels), n = min(Int(b.mDataByteSize) / (4 * nch), s.pointee.cap - s.pointee.pos)
    if n <= 0 { return noErr }
    let x = d.assumingMemoryBound(to: Float.self), out = s.pointee.buf + s.pointee.pos
    for i in 0..<n { out[i] = x[i * nch] }
    if s.pointee.firstHost == 0 { s.pointee.firstHost = time.pointee.mHostTime }
    s.pointee.lastHost = time.pointee.mHostTime
    s.pointee.lastPos = s.pointee.pos
    s.pointee.pos += n
    return noErr
}

/// Records one microphone into memory while a measurement runs. The audio never leaves this object.
private final class SEMicRecorder {
    private let state: UnsafeMutablePointer<SEMicState>
    private let device: AudioObjectID
    private var proc: AudioDeviceIOProcID?
    let nominalRate: Double
    let latency: Double      // s, the microphone's own

    init(device: AudioObjectID, seconds: Double) throws {
        self.device = device
        nominalRate = SEHAL.nominalRate(device)
        guard nominalRate > 0, SEHAL.channelCount(device, input: true) > 0 else { throw SpatialEngineError.unsupported("That device has no microphone") }
        let scope = kAudioObjectPropertyScopeInput
        var frames = (try? AudioObject.get(device, .init(kAudioDevicePropertyLatency, scope), default: UInt32(0))) ?? 0
        if let st = (try? AudioObject.getArray(device, .init(kAudioDevicePropertyStreams, scope), of: AudioStreamID.self))?.first {
            frames += (try? AudioObject.get(st, .init(kAudioStreamPropertyLatency), default: UInt32(0))) ?? 0
        }
        latency = Double(frames) / nominalRate
        let cap = Int(seconds * nominalRate)
        let buf = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        buf.initialize(repeating: 0, count: cap)
        state = .allocate(capacity: 1)
        state.initialize(to: SEMicState(buf: buf, cap: cap))
        // Fully initialized from here on: a throw runs deinit, which frees everything.
        try caCheck(AudioDeviceCreateIOProcID(device, seMicProc, state, &proc), "Microphone")
        try caCheck(AudioDeviceStart(device, proc), "Microphone start")
    }

    func stop() {
        guard let p = proc else { return }
        AudioDeviceStop(device, p)
        AudioDeviceDestroyIOProcID(device, p)
        proc = nil
    }

    /// Samples, their true rate, and the host time (s) of the first one. Call after `stop()`.
    func take() -> (samples: [Float], rate: Double, start: Double)? {
        let s = state.pointee
        guard s.pos > 0, s.firstHost > 0 else { return nil }
        let t0 = seHostSeconds(s.firstHost), t1 = seHostSeconds(s.lastHost)
        var rate = nominalRate
        if s.lastPos > Int(nominalRate), t1 > t0 {
            let r = Double(s.lastPos) / (t1 - t0)
            if abs(r / nominalRate - 1) < 0.001 { rate = r }
        }
        return (Array(UnsafeBufferPointer(start: s.buf, count: s.pos)), rate, t0)
    }

    deinit {
        stop()
        state.pointee.buf.deallocate()
        state.deallocate()
    }
}

func seHostSeconds(_ h: UInt64) -> Double { Double(AudioConvertHostTimeToNanos(h)) / 1e9 }

// MARK: - Engine API

/// How late one output really plays, measured with a microphone.
public struct LatencyMeasurement: Codable, Hashable, Sendable {
    public var latencyMS: Float
    /// Scatter between the repeats.
    public var jitterMS: Float
    public init(latencyMS: Float, jitterMS: Float) { self.latencyMS = latencyMS; self.jitterMS = jitterMS }
}

@MainActor
public extension SpatialEngine {
    /// Multi-output: silence the programme and time every output's test sound with the microphone.
    /// `throughDelays` = include the configured delays (all outputs should then agree). Outputs that were
    /// not heard are missing from the result. The programme stays silent until `endAlignment()`.
    func measureLatency(microphoneUID: String, throughDelays: Bool = false) async throws -> [String: LatencyMeasurement] {
        guard let uids = core?.multiOutput?.uids else { throw SpatialEngineError.unsupported("Multi-output is not playing") }
        var result = try await playAndListen(microphoneUID, outputs: uids, throughDelays: throughDelays, amplitude: 0.2)
        // Faint ones (headphones next to loud speakers): again, alone and louder.
        let missing = uids.filter { result[$0] == nil }
        if !missing.isEmpty {
            result.merge(try await playAndListen(microphoneUID, outputs: missing, throughDelays: throughDelays, amplitude: 0.5)) { a, _ in a }
        }
        return result
    }

    private func playAndListen(_ microphoneUID: String, outputs: [String], throughDelays: Bool, amplitude: Float) async throws -> [String: LatencyMeasurement] {
        guard let m = core?.multiOutput, let rate = core?.sampleRate else { throw SpatialEngineError.unsupported("Multi-output is not playing") }
        let mic = AudioObject.deviceID(forUID: microphoneUID)
        guard mic != kAudioObjectUnknown else { throw SpatialEngineError.deviceNotFound(microphoneUID) }
        let indices = m.uids.indices.filter { outputs.contains(m.uids[$0]) }
        guard !indices.isEmpty else { return [:] }
        m.setHush(pre: true, post: !throughDelays)
        // The lead lets the programme already inside the Bluetooth link run out.
        let lead = 0.7
        let plan = SEAlignment.schedule(indices.map { k in
            let uid = m.uids[k], delay = throughDelays ? Double(configuration?.outputs.first { $0.deviceUID == uid }?.delayMS ?? 0) / 1000 : 0
            return (k, delay...(delay + SEAlignment.longestLatency(transport: SEHAL.transport(AudioObject.deviceID(forUID: uid)))))
        })
        let play = plan.last?.end ?? 0
        let recorder = try SEMicRecorder(device: mic, seconds: lead + play + 1.5)
        defer { recorder.stop() }
        let codes = await Task.detached { indices.map { SEAlignment.code($0, rate: rate) } }.value
        try await Task.sleep(nanoseconds: UInt64(lead * 1e9))
        guard core?.multiOutput === m else { throw SpatialEngineError.unsupported("The outputs changed while measuring") }
        m.startProbe(SEProbePlan(codes: codes, events: plan.flatMap { e in
            e.times.map { SEProbeEvent(code: indices.firstIndex(of: e.output)!, chain: e.output, start: Int($0 * rate)) }
        }, amplitude: amplitude, throughDelay: throughDelays))
        try await Task.sleep(nanoseconds: UInt64(play * 1e9))
        guard core?.multiOutput === m else { throw SpatialEngineError.unsupported("The outputs changed while measuring") }
        let start = m.probeStartHostTime
        m.stopProbe()
        recorder.stop()
        guard start > 1, let r = recorder.take() else { throw SpatialEngineError.unsupported("The microphone delivered no sound") }
        let origin = seHostSeconds(start) - r.start + recorder.latency
        let found = await Task.detached { SEAlignment.analyze(r.samples, rate: r.rate, origin: origin, schedule: plan) }.value
        var result: [String: LatencyMeasurement] = [:]
        for (k, a) in found { result[m.uids[k]] = LatencyMeasurement(latencyMS: Float(a.latency * 1000), jitterMS: Float(a.spread * 1000)) }
        return result
    }

    /// Tick on every output at once, through the delays, instead of the programme (align by ear).
    func startSyncClicks() {
        guard let m = core?.multiOutput, let rate = core?.sampleRate else { return }
        m.setHush(pre: true, post: false)
        m.startProbe(SEProbePlan(codes: [SEAlignment.click(rate: rate)], events: [SEProbeEvent(code: 0, chain: -1, start: Int(0.1 * rate))],
                                 amplitude: 0.35, throughDelay: true, loopFrames: Int(1.5 * rate)))
    }

    /// Stop any test sound and bring the programme back.
    func endAlignment() {
        guard let m = core?.multiOutput else { return }
        m.stopProbe()
        m.setHush(pre: false, post: false)
    }
}
