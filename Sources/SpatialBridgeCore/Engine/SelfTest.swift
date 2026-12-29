import Accelerate
import AudioToolbox
import Foundation

/// Offline measurement of AUSpatialMixer's response to an impulse from one direction.
public struct SpatialImpulseMeasurement: Sendable {
    public var azimuth: Float
    public var elevation: Float
    /// Onset of right ear minus onset of left ear, in samples (> 0: sound reaches the left ear first).
    public var itdSamples: Int
    /// Left energy over right energy, dB.
    public var ildDB: Float
    public var leftEnergy: Float
    public var rightEnergy: Float
}

public extension SpatialEngine {
    /// Render an impulse through a fresh AUSpatialMixer (no device involved) and measure ITD / ILD.
    /// Useful to verify that binaural (HRTF) rendering is really taking place.
    static func measureImpulse(azimuth: Float, elevation: Float = 0, sampleRate: Double = 48000,
                               hrtf: HRTFMode = .auto) throws -> SpatialImpulseMeasurement {
        let (left, right) = try binauralImpulse(azimuth: azimuth, elevation: elevation, sampleRate: sampleRate, hrtf: hrtf)
        let peak = max(left.map(abs).max() ?? 0, right.map(abs).max() ?? 0)
        func onset(_ x: [Float]) -> Int { x.firstIndex { abs($0) > peak * 0.1 } ?? -1 }
        let el = left.reduce(0) { $0 + $1 * $1 }, er = right.reduce(0) { $0 + $1 * $1 }
        return SpatialImpulseMeasurement(azimuth: azimuth, elevation: elevation, itdSamples: onset(right) - onset(left),
                                         ildDB: 10 * log10f(max(el, 1e-12) / max(er, 1e-12)), leftEnergy: el, rightEnergy: er)
    }

    /// Binaural impulse response (left, right; 4096 frames) of a fresh AUSpatialMixer for one direction.
    static func binauralImpulse(azimuth: Float, elevation: Float = 0, sampleRate: Double = 48000,
                                hrtf: HRTFMode = .auto) throws -> ([Float], [Float]) {
        var layout = SESpeakerLayout.forChannels(1)
        layout.speakers[0].azimuth = azimuth
        layout.speakers[0].elevation = elevation
        let core = SERenderCore(channels: 1, sampleRate: sampleRate, layout: layout)
        let setup = SEMixerSetup(channels: 1, sampleRate: sampleRate, stereoStyle: .virtualSpeakers, hrtf: hrtf,
                                 headTracking: false, distance: 1, lfeGainDB: 0)
        let mixer = try SESpatialMixer(setup: setup, layout: layout, refCon: UnsafeMutableRawPointer(core.state))
        core.setMixer(mixer.unit)
        let block = 512
        var left: [Float] = [], right: [Float] = []
        for b in 0..<8 {
            core.state.pointee.inBuf[0].update(repeating: 0, count: block)
            if b == 0 { core.state.pointee.inBuf[0][0] = 1 }
            seProcess(core.state, block)
            left.append(contentsOf: UnsafeBufferPointer(start: core.state.pointee.outL, count: block))
            right.append(contentsOf: UnsafeBufferPointer(start: core.state.pointee.outR, count: block))
        }
        if core.state.pointee.renderErrors > 0 {
            throw SpatialEngineError.audioUnit(core.state.pointee.lastRenderStatus, "AudioUnitRender(AUSpatialMixer)")
        }
        core.setMixer(nil)
        withExtendedLifetime(mixer) {}
        return (left, right)
    }
}

/// Offline checks of the per-output DSP chain (multi-output), run through the real render path
/// (seProcess in passthrough mode -> output chain) at 48 kHz.
public struct OutputDSPSelfTest: Sendable {
    /// Peak +6 dB @ 1 kHz (Q 1): measured gain at 100 Hz / 1 kHz / 10 kHz (expect ~0 / +6 / ~0 dB).
    public var eqGainDB100: Float
    public var eqGainDB1k: Float
    public var eqGainDB10k: Float
    /// Impulse through delayMS 10 + right trim 2.5 ms: expected / measured output sample.
    public var delayExpectedL: Int
    public var delayMeasuredL: Int
    public var delayExpectedR: Int
    public var delayMeasuredR: Int
    /// Passthrough downmix of stereo-only input (2-ch source, and L/R of a 16-ch source with the other
    /// channels silent) through a neutral chain is bit-identical to the input.
    public var downmixBitExact2ch: Bool
    public var downmixBitExact16ch: Bool

    public var passed: Bool {
        abs(eqGainDB1k - 6) < 0.3 && abs(eqGainDB100) < 0.5 && abs(eqGainDB10k) < 0.5
            && delayMeasuredL == delayExpectedL && delayMeasuredR == delayExpectedR
            && downmixBitExact2ch && downmixBitExact16ch
    }
}

public extension SpatialEngine {
    static func outputDSPSelfTest() -> OutputDSPSelfTest {
        let sr = 48000.0, block = 512
        /// Runs `blocks` blocks of a `channels`-ch source through one output chain; `fill(globalFrame, channel)`.
        func run(channels: Int, target: OutputTarget, blocks: Int, fill: (Int, Int) -> Float) -> (l: [Float], r: [Float]) {
            let layout = SESpeakerLayout.forChannels(channels)
            let core = SERenderCore(channels: channels, sampleRate: sr, layout: layout)
            core.setSpatial(false)
            let m = SEMultiOutput(uids: [target.deviceUID], channelMap: [(0, 2)], totalChannels: 2, sampleRate: sr, maxFrames: core.maxFrames)
            m.publish([target])
            core.attachMulti(m)
            var l: [Float] = [], r: [Float] = []
            for b in 0..<blocks {
                for c in 0..<channels {
                    let p = core.state.pointee.inBuf[c]
                    for i in 0..<block { p[i] = fill(b * block + i, c) }
                }
                seProcess(core.state, block)
                let chain = m.state.pointee.chains[0]
                l.append(contentsOf: UnsafeBufferPointer(start: chain.bufL, count: block))
                r.append(contentsOf: UnsafeBufferPointer(start: chain.bufR, count: block))
            }
            withExtendedLifetime(m) {}
            withExtendedLifetime(core) {}
            return (l, r)
        }

        // EQ: +6 dB peak at 1 kHz
        var eqTarget = OutputTarget(deviceUID: "selftest", style: .stereo)
        eqTarget.eq = EQSettings(enabled: true, preampDB: 0, bands: [EQBand(kind: .peak, frequency: 1000, gainDB: 6, q: 1)], presetName: "Custom")
        func gain(at f: Double) -> Float {
            let amp: Float = 0.25
            let out = run(channels: 2, target: eqTarget, blocks: 40) { n, _ in amp * Float(sin(2 * Double.pi * f * Double(n) / sr)) }
            let tail = out.l.suffix(out.l.count / 2)
            let rms = sqrt(tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count))
            return 20 * log10f(rms / (amp / sqrtf(2)))
        }
        let g100 = gain(at: 100), g1k = gain(at: 1000), g10k = gain(at: 10000)

        // Delay: 10 ms, right trim 2.5 ms
        let dTarget = OutputTarget(deviceUID: "selftest", delayMS: 10, rightTrimMS: 2.5, style: .stereo)
        let imp = run(channels: 2, target: dTarget, blocks: 4) { n, _ in n == 0 ? 0.5 : 0 }
        func peakIndex(_ x: [Float]) -> Int { x.indices.max { abs(x[$0]) < abs(x[$1]) } ?? -1 }
        let expL = 480, expR = 600

        // Downmix bit-exactness (neutral chain, 0 dB): stereo-only input
        func noise(_ n: Int, _ c: Int) -> Float {
            var x = UInt32(truncatingIfNeeded: n &* 2_654_435_761 &+ c &* 40_503 &+ 1)
            x ^= x << 13; x ^= x >> 17; x ^= x << 5
            return Float(Int32(bitPattern: x)) / 2147483648.0 * 0.5
        }
        let flat = OutputTarget(deviceUID: "selftest", style: .stereo)
        func exact(channels: Int) -> Bool {
            let out = run(channels: channels, target: flat, blocks: 20) { n, c in c < 2 ? noise(n, c) : 0 }
            for i in 0..<out.l.count where out.l[i] != noise(i, 0) || out.r[i] != noise(i, 1) { return false }
            return true
        }
        return OutputDSPSelfTest(eqGainDB100: g100, eqGainDB1k: g1k, eqGainDB10k: g10k,
                                 delayExpectedL: expL, delayMeasuredL: peakIndex(imp.l), delayExpectedR: expR, delayMeasuredR: peakIndex(imp.r),
                                 downmixBitExact2ch: exact(channels: 2), downmixBitExact16ch: exact(channels: 16))
    }
}

/// Offline checks of the Dynamic EQ: the octave-band analyser (through the real render path) and the
/// control law on synthetic spectra.
public struct DynamicEQSelfTest: Sendable {
    /// 1 kHz sine at −15 dBFS peak: analyser level per band (dB). Expect the 1 kHz band highest (≈ −18 dB,
    /// the sine's mean square) and the neighbouring octaves ≥ 9 dB below.
    public var sineBandsDB: [Float]
    /// Gains after 10 s of a reference-balanced mix at −14 dBFS (expect ≈ 0 everywhere).
    public var balancedGains: [Float]
    /// Gains after 10 s with +8 dB on 31–125 Hz (expect bass cut ≈ −4 dB, rest ≈ 0).
    public var bassHeavyGains: [Float]
    /// Gains after 10 s of a balanced mix at −42 dBFS (expect loudness lift: bass and air up).
    public var quietGains: [Float]

    public var passed: Bool {
        let peak = sineBandsDB.indices.max { sineBandsDB[$0] < sineBandsDB[$1] }
        return peak == 5 && abs(sineBandsDB[5] - (-18)) < 1.5 && sineBandsDB[4] < sineBandsDB[5] - 9 && sineBandsDB[6] < sineBandsDB[5] - 9
            && balancedGains.allSatisfy { abs($0) < 0.3 }
            && bassHeavyGains[0...2].allSatisfy { $0 < -3 } && bassHeavyGains[4...9].allSatisfy { abs($0) < 0.6 }
            && quietGains[0] > 2.5 && quietGains[9] > 1.5 && abs(quietGains[5]) < 0.3
    }
}

public extension SpatialEngine {
    static func dynamicEQSelfTest() -> DynamicEQSelfTest {
        // Analyser: 1 kHz sine through a real output chain.
        let sr = 48000.0, block = 512
        let core = SERenderCore(channels: 2, sampleRate: sr, layout: SESpeakerLayout.forChannels(2))
        core.setSpatial(false)
        var target = OutputTarget(deviceUID: "selftest", style: .stereo)
        target.eq = .dynamic
        let m = SEMultiOutput(uids: [target.deviceUID], channelMap: [(0, 2)], totalChannels: 2, sampleRate: sr, maxFrames: core.maxFrames)
        m.publish([target])
        core.attachMulti(m)
        let amp: Float = 0.1778   // −15 dBFS peak → mean square −18 dB
        for b in 0..<200 {
            for c in 0..<2 {
                let p = core.state.pointee.inBuf[c]
                for i in 0..<block { p[i] = amp * Float(sin(2 * Double.pi * 1000 * Double(b * block + i) / sr)) }
            }
            seProcess(core.state, block)
        }
        let sine = m.bandEnergies(0).map { 10 * log10f(max($0, 1e-12)) }
        withExtendedLifetime(m) {}
        withExtendedLifetime(core) {}

        // Control law on synthetic spectra: reference shape scaled to a total level, plus offsets.
        func spectrum(levelDB: Float, offsets: [Float] = Array(repeating: 0, count: DynamicEQ.bandCount)) -> [Float] {
            let shape = zip(DynamicEQ.reference, offsets).map { powf(10, ($0 + $1) / 10) }
            let scale = powf(10, levelDB / 10) / shape.reduce(0, +)
            return shape.map { $0 * scale }
        }
        func settle(_ e: [Float]) -> [Float] {
            var s = DynamicEQ.State()
            for _ in 0..<100 { s = DynamicEQ.step(s, energies: e, dt: 0.1) }
            return s.gains
        }
        return DynamicEQSelfTest(
            sineBandsDB: sine,
            balancedGains: settle(spectrum(levelDB: -14)),
            bassHeavyGains: settle(spectrum(levelDB: -14, offsets: [8, 8, 8, 0, 0, 0, 0, 0, 0, 0])),
            quietGains: settle(spectrum(levelDB: -42)))
    }
}

/// Offline check of the loopback ring's drift-compensating resampler: sines through the real ring
/// reader while the producer runs 0.2 % fast (so the read phase sweeps every fractional position).
public struct ResamplerSelfTest: Sendable {
    public var sampleRate: Double
    public var taps: Int
    public var ratio: Double
    public var frequencies: [Double]
    /// Steady-state gain per frequency (dB). Expect ≈ 0 up to 20 kHz.
    public var gainsDB: [Float]
    /// Peak-to-peak level change between 2048-frame windows (dB): amplitude modulation from the
    /// changing read phase. Linear interpolation gave ~0.5 dB at 10 kHz and ~2.5 dB at 18 kHz.
    public var wobbleDB: [Float]
    public var passed: Bool {
        gainsDB.allSatisfy { abs($0) < 0.1 } && wobbleDB.allSatisfy { $0 < 0.1 } && abs(ratio - 1) > 0.001
    }
}

public extension SpatialEngine {
    /// `linear`: run the old linear interpolator instead (reference only).
    static func resamplerSelfTest(sampleRate sr: Double = 48000, linear: Bool = false) -> ResamplerSelfTest {
        let freqs: [Double] = [100, 1000, 5000, 10000, 14000, 16000, 18000, 20000]
        let block = 512, amp: Float = 0.5
        var gains: [Float] = [], wobble: [Float] = [], taps = 0, ratio = 1.0
        for f in freqs {
            let core = SERenderCore(channels: 1, sampleRate: sr, layout: SESpeakerLayout.forChannels(1))
            core.attachRing(capacityFrames: 16384, targetFill: 1024)
            guard let r = core.state.pointee.ring else { continue }
            if linear { r.pointee.taps = 0 }
            taps = r.pointee.taps
            var t = 0
            var out: [Float] = []
            for b in 0..<900 {
                let w = r.pointee.writeIndex
                for i in 0..<(block + 1) {
                    r.pointee.data[(w + i) & r.pointee.mask] = amp * Float(sin(2 * Double.pi * f * Double(t) / sr))
                    t += 1
                }
                r.pointee.writeIndex = w + block + 1
                seRingReadIntoInputs(core.state, r, block)
                if b >= 300 { out.append(contentsOf: UnsafeBufferPointer(start: core.state.pointee.inBuf[0], count: block)) }
            }
            ratio = r.pointee.ratio
            withExtendedLifetime(core) {}
            let inRMS = Double(amp) / 2.0.squareRoot()
            let rms = (out.reduce(0) { $0 + Double($1) * Double($1) } / Double(max(out.count, 1))).squareRoot()
            gains.append(Float(20 * log10(max(rms, 1e-12) / inRMS)))
            var lo = Double.infinity, hi = 0.0
            // Windows of a whole number of cycles (>= 2048 frames), so the sine itself does not ripple.
            let win = Int((ceil(2048 * f / sr) * sr / f).rounded())
            for s in stride(from: 0, to: out.count - win, by: win) {
                let m = (out[s..<(s + win)].reduce(0) { $0 + Double($1) * Double($1) } / Double(win)).squareRoot()
                lo = min(lo, m); hi = max(hi, m)
            }
            wobble.append(Float(20 * log10(max(hi, 1e-12) / max(lo, 1e-12))))
        }
        return ResamplerSelfTest(sampleRate: sr, taps: taps, ratio: ratio, frequencies: freqs, gainsDB: gains, wobbleDB: wobble)
    }
}

public extension SpatialEngine {
    /// Binaural impulse responses for every 9.1.6 speaker position the engine renders (LFE excluded).
    static func speakerImpulses(sampleRate: Double = 48000) throws -> [(name: String, azimuth: Float, elevation: Float, left: [Float], right: [Float])] {
        try SESpeakerLayout.forChannels(16).speakers.filter { !$0.isLFE }.map { sp in
            let (l, r) = try binauralImpulse(azimuth: sp.azimuth, elevation: sp.elevation, sampleRate: sampleRate)
            return (sp.name, sp.azimuth, sp.elevation, l, r)
        }
    }
}

public extension SpatialEngine {
    /// Runs a 16-channel (9.1.6) signal through the engine's real render path (mixer, gain; no device)
    /// and returns the headphone signal. `fill(frame, channel)` supplies the input.
    static func renderOffline(sampleRate: Double, frames: Int, tuning: RenderTuning = .dry, channels: Int = 16,
                              fill: (Int, Int) -> Float) throws -> (left: [Float], right: [Float]) {
        let layout = SESpeakerLayout.forChannels(channels)
        let core = SERenderCore(channels: channels, sampleRate: sampleRate, layout: layout)
        let setup = SEMixerSetup(channels: channels, sampleRate: sampleRate, stereoStyle: .virtualSpeakers, hrtf: .auto,
                                 headTracking: false, distance: 1, lfeGainDB: SpatialEngineConfiguration.dolbyLFEGainDB, tuning: tuning)
        let mixer = try SESpatialMixer(setup: setup, layout: layout, refCon: UnsafeMutableRawPointer(core.state))
        if tuning == .system, !mixer.systemBed { throw SpatialEngineError.unsupported("The macOS headphone tuning did not load") }
        core.setLFEFilter(!mixer.systemBed)
        core.setMixer(mixer.unit)
        let block = 512
        var left: [Float] = [], right: [Float] = []
        for b in 0..<(frames + block - 1) / block {
            for c in 0..<channels { for i in 0..<block { core.state.pointee.inBuf[c][i] = fill(b * block + i, c) } }
            seProcess(core.state, block)
            left.append(contentsOf: UnsafeBufferPointer(start: core.state.pointee.outL, count: block))
            right.append(contentsOf: UnsafeBufferPointer(start: core.state.pointee.outR, count: block))
        }
        core.setMixer(nil)
        withExtendedLifetime(mixer) {}
        if core.state.pointee.renderErrors > 0 {
            throw SpatialEngineError.audioUnit(core.state.pointee.lastRenderStatus, "AudioUnitRender(AUSpatialMixer)")
        }
        return (left, right)
    }
}

/// Offline check that the macOS headphone tuning loads and does what it should.
public struct SystemTuningSelfTest: Sendable {
    public struct Row: Sendable {
        public var layout: String
        public var sampleRate: Double
        /// Centre channel: how long the room rings (ms) and its share of the sound (dB relative to all of it).
        public var roomMS: Double
        public var roomDB: Float
        /// The same without the tuning (expect next to nothing).
        public var dryRoomMS: Double
        /// 50 Hz on the LFE channel relative to 50 Hz on the centre channel, dB.
        public var lfeDB: Float
        public var dryLFEDB: Float
        public var peak: Float
        /// Settings read back from the renderer and equal to the macOS files / differing.
        public var verified: Int
        public var differences: [String]
        public var passed: Bool { verified > 20 && differences.isEmpty && roomMS > 100 && roomDB > -15 && roomDB < -2 && dryRoomMS < 5 && lfeDB > 3 && lfeDB < 9 && peak.isFinite && peak < 4 }
    }
    public var rows: [Row]
    public var passed: Bool { !rows.isEmpty && rows.allSatisfy(\.passed) }
}

public extension SpatialEngine {
    static func systemTuningSelfTest() throws -> SystemTuningSelfTest {
        var rows: [SystemTuningSelfTest.Row] = []
        for (channels, rate) in [(16, 48000.0), (16, 192000.0), (12, 48000.0), (8, 48000.0), (6, 48000.0)] {
            // The room fades in after the mixer starts: 6 s of silence first, then one impulse on the centre.
            let warm = Int(6 * rate), second = Int(rate)
            func room(_ tuning: RenderTuning) throws -> (ms: Double, db: Float, peak: Float) {
                let r = try renderOffline(sampleRate: rate, frames: warm + second, tuning: tuning, channels: channels) { $0 == warm && $1 == 2 ? 1 : 0 }
                let l = Array(r.left[warm...]), rr = Array(r.right[warm...])
                let both = zip(l, rr).map { abs($0) + abs($1) }, peak = both.max() ?? 0
                guard peak > 0, let on = both.firstIndex(where: { $0 > 0.1 * peak }), let last = both.lastIndex(where: { $0 > 0.001 * peak }) else { return (0, -200, 0) }
                func e(_ from: Int) -> Float { (from..<l.count).reduce(Float(0)) { $0 + l[$1] * l[$1] + rr[$1] * rr[$1] } }
                return (Double(last - on) / rate * 1000, 10 * log10f(max(e(min(on + Int(0.005 * rate), l.count)), 1e-20) / max(e(0), 1e-20)), peak)
            }
            /// Level of a 50 Hz tone on `channel` at the left ear, once settled.
            func tone(_ tuning: RenderTuning, _ channel: Int) throws -> Float {
                let n = Int(3 * rate)
                let r = try renderOffline(sampleRate: rate, frames: n, tuning: tuning, channels: channels) { $1 == channel ? Float(sin(2 * Double.pi * 50 * Double($0) / rate)) : 0 }
                let tail = r.left[(n - Int(rate))...]
                return 10 * log10f(max(2 * tail.reduce(0) { $0 + $1 * $1 } / Float(tail.count), 1e-20))
            }
            let sys = try room(.system), dry = try room(.dry)
            let check: (Int, [String]) = try {
                let layout = SESpeakerLayout.forChannels(channels)
                let core = SERenderCore(channels: channels, sampleRate: rate, layout: layout)
                let m = try SESpatialMixer(setup: SEMixerSetup(channels: channels, sampleRate: rate, stereoStyle: .virtualSpeakers, hrtf: .auto, headTracking: false,
                                                               distance: 1, lfeGainDB: 0, tuning: .system), layout: layout, refCon: UnsafeMutableRawPointer(core.state))
                return (m.tuningVerified, m.tuningDifferences)
            }()
            rows.append(.init(layout: SESpeakerLayout.forChannels(channels).speakers.count == 16 ? "9.1.6" : channels == 12 ? "7.1.4" : channels == 8 ? "7.1" : "5.1",
                              sampleRate: rate, roomMS: sys.ms, roomDB: sys.db, dryRoomMS: dry.ms,
                              lfeDB: try tone(.system, 3) - tone(.system, 2), dryLFEDB: try tone(.dry, 3) - tone(.dry, 2), peak: sys.peak,
                              verified: check.0, differences: check.1))
        }
        return SystemTuningSelfTest(rows: rows)
    }
}

/// Offline check of the output sample-rate converter (render rate -> headphone rate).
public struct OutputResamplerSelfTest: Sendable {
    public var inputRate: Double, outputRate: Double
    public var taps: Int
    public var frequencies: [Double]
    public var gainsDB: [Float]
    /// Everything in the output that is not the test tone, dB relative to it (worst frequency).
    public var residualDB: Float
    /// Loudest alias below 20 kHz of ultrasonic tones, dB (decimation only).
    public var aliasDB: Float?
    public var passed: Bool { gainsDB.allSatisfy { abs($0) < 0.05 } && residualDB < -90 && (aliasDB ?? -200) < -100 }
}

private struct SEToneSource { var w: Double; var n: Int }

public extension SpatialEngine {
    static func outputResamplerSelfTest(from inRate: Double, to outRate: Double) -> OutputResamplerSelfTest {
        let freqs: [Double] = [20, 100, 1000, 5000, 10000, 14000, 16000, 18000, 20000]
        var taps = 0
        func run(_ f: Double) -> [Double] {
            var src = SEToneSource(w: 2 * Double.pi * f / inRate, n: 0)
            return withUnsafeMutablePointer(to: &src) { p in
                let r = SEOutputResampler(inputRate: inRate, outputRate: outRate, channels: 1, pull: { ctx, n, out in
                    let t = ctx.assumingMemoryBound(to: SEToneSource.self)
                    let d = out.pointee.mBuffers.mData!.assumingMemoryBound(to: Float.self)
                    for i in 0..<n { d[i] = 0.5 * Float(sin(t.pointee.w * Double(t.pointee.n + i))) }
                    t.pointee.n += n
                }, ctx: UnsafeMutableRawPointer(p))
                taps = r.taps
                let abl = AudioBufferList.allocate(maximumBuffers: 1)
                let b = UnsafeMutablePointer<Float>.allocate(capacity: 1024)
                defer { b.deallocate(); free(abl.unsafeMutablePointer) }
                var out: [Double] = []
                // Odd block sizes too: the read position must survive any callback size.
                for k in 0..<(Int(outRate) / 500 + 20) {
                    let n = [512, 471, 1024, 64][k % 4]
                    abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(n * 4), mData: UnsafeMutableRawPointer(b))
                    seResampleOutput(r.state, n, abl)
                    for i in 0..<n { out.append(Double(b[i])) }
                }
                return withExtendedLifetime(r) { Array(out[2400..<(2400 + Int(outRate))]) }
            }
        }
        /// Least-squares sine fit at `f`: (amplitude, residual RMS).
        func fit(_ x: [Double], _ f: Double) -> (Double, Double) {
            let w = 2 * Double.pi * f / outRate
            var ss = 0.0, cc = 0.0, sc = 0.0, xs = 0.0, xc = 0.0
            for (i, v) in x.enumerated() { let s = sin(w * Double(i)), c = cos(w * Double(i)); ss += s * s; cc += c * c; sc += s * c; xs += v * s; xc += v * c }
            let det = ss * cc - sc * sc, a = (xs * cc - xc * sc) / det, b = (xc * ss - xs * sc) / det
            var e = 0.0
            for (i, v) in x.enumerated() { let d = v - a * sin(w * Double(i)) - b * cos(w * Double(i)); e += d * d }
            return ((a * a + b * b).squareRoot(), (e / Double(x.count)).squareRoot())
        }
        var gains: [Float] = [], res = -200.0
        for f in freqs {
            let (a, e) = fit(run(f), f)
            gains.append(Float(20 * log10(a / 0.5)))
            res = max(res, 20 * log10(max(e, 1e-12) / (a / 2.0.squareRoot())))
        }
        var alias: Float?
        if inRate > outRate {
            // Tones that fold to 18 kHz and 5 kHz.
            for f in [outRate - 18000, outRate - 5000] where f < inRate / 2 {
                let x = run(f)
                let rms = (x.reduce(0) { $0 + $1 * $1 } / Double(x.count)).squareRoot()
                alias = max(alias ?? -300, Float(20 * log10(max(rms, 1e-12) / (0.5 / 2.0.squareRoot()))))
            }
        }
        return OutputResamplerSelfTest(inputRate: inRate, outputRate: outRate, taps: taps, frequencies: freqs, gainsDB: gains,
                                       residualDB: Float(res), aliasDB: alias)
    }
}

/// Offline check of the output alignment: the real output chains play the test sounds, each output gets its own
/// latency, loudness and room, a noisy "microphone" hears the sum, and the analysis has to find the latencies.
public struct AlignmentSelfTest: Sendable {
    public struct Row: Sendable {
        public var title: String
        /// Per output: true latency and the one found (ms; nil = not heard).
        public var expected: [Double?]
        public var found: [Double?]
        /// ms; wider in strong echo, where a reflection can bury the direct sound.
        public var tolerance = 0.5
        public var passed: Bool {
            zip(expected, found).allSatisfy { e, f in
                switch (e, f) { case (nil, nil): true; case let (e?, f?): abs(e - f) < tolerance; default: false }
            }
        }
    }
    public var rows: [Row]
    /// 10 000 ms delay through the real chain: samples off target (0 = exact).
    public var longDelayError: Int
    /// Samples needed until a mute is silent while a 10 s delay is set (expect about 15 ms).
    public var muteMS: Double
    public var passed: Bool { rows.allSatisfy(\.passed) && longDelayError == 0 && muteMS < 40 }
}

public extension SpatialEngine {
    static func alignmentSelfTest() -> AlignmentSelfTest {
        let sr = 48000.0, block = 512

        /// Render `seconds` of the probe through `targets`, then mix what a microphone at 44.1 or 48 kHz would hear.
        func run(_ title: String, _ targets: [OutputTarget], latencies: [Double], levels: [Float], noise: Float, throughDelay: Bool,
                 micRate: Double = 48000, playing: [Int]? = nil, echo: Float = 0, talk: Float = 0, expected: [Double?]) -> AlignmentSelfTest.Row {
            let core = SERenderCore(channels: 2, sampleRate: sr, layout: SESpeakerLayout.forChannels(2))
            core.setSpatial(false)
            let m = SEMultiOutput(uids: targets.map(\.deviceUID), channelMap: targets.indices.map { ($0 * 2, 2) }, totalChannels: targets.count * 2,
                                  sampleRate: sr, maxFrames: core.maxFrames)
            m.publish(targets)
            core.attachMulti(m)
            m.setHush(pre: true, post: !throughDelay)
            let plan = SEAlignment.schedule((playing ?? Array(targets.indices)).map { k in
                let d = throughDelay ? Double(targets[k].delayMS) / 1000 : 0
                return (k, d...(d + (latencies[k] > 1000 ? SEAlignment.maxLatency : k == 0 ? 0.7 : 1.2)))
            })
            let total = Int((plan.last?.end ?? 0) * sr)
            var outs = targets.map { _ in [Float]() }
            var t = 0
            var rng = SystemRandomNumberGenerator()
            for b in 0..<(total / block + 10) {
                if b == 10 {
                    m.startProbe(SEProbePlan(codes: targets.indices.map { SEAlignment.code($0, rate: sr) },
                                             events: plan.flatMap { e in e.times.map { SEProbeEvent(code: e.output, chain: e.output, start: Int($0 * sr)) } },
                                             amplitude: 0.2, throughDelay: throughDelay))
                }
                // Programme music keeps arriving; it must not leak into the measurement.
                for c in 0..<2 { for i in 0..<block { core.state.pointee.inBuf[c][i] = 0.3 * Float(sin(Double(t + i) * 0.13)) } }
                seProcess(core.state, block)
                t += block
                if b >= 10 { for k in targets.indices { outs[k].append(contentsOf: UnsafeBufferPointer(start: m.state.pointee.chains[k].bufL, count: block)) } }
            }
            // Microphone: starts 0.5 s early, every output late by its own latency plus a louder reflection.
            let pre = 0.5, count = Int((pre + Double(total) / sr) * micRate)
            var rec = (0..<count).map { _ in noise * Float.random(in: -1...1, using: &rng) }
            for k in targets.indices where levels[k] > 0 {
                let paths: [(Double, Float)] = [(0, 1), (0.0041, 1.2), (0.0097, -0.7)]
                for (extra, g) in paths {
                    for j in 0..<count {
                        let x = (Double(j) / micRate - pre - latencies[k] / 1000 - extra) * sr
                        let i = Int(x.rounded(.down))
                        if i >= 0, i + 1 < outs[k].count { let f = Float(x - Double(i)); rec[j] += g * levels[k] * (outs[k][i] * (1 - f) + outs[k][i + 1] * f) }
                    }
                }
            }
            // Room: a dense tail fading by 60 dB in 0.5 s, `echo` x the direct sound in total.
            if echo > 0 {
                let dry = rec, taps = 1500
                for _ in 0..<taps {
                    let at = Double.random(in: 0.003...0.5, using: &rng)
                    let g = echo * Float(pow(10, -3 * at / 0.5)) * Float.random(in: -1...1, using: &rng) / sqrtf(Float(taps) / 40)
                    let d = Int(at * micRate)
                    dry.withUnsafeBufferPointer { s in rec.withUnsafeMutableBufferPointer { o in
                        var g = g
                        vDSP_vsma(s.baseAddress!, 1, &g, o.baseAddress! + d, 1, o.baseAddress! + d, 1, vDSP_Length(count - d))
                    } }
                }
            }
            // Somebody talking: bursts of band-limited noise of changing strength, a few per second.
            if talk > 0 {
                var lp: Float = 0, hp: Float = 0, env: Float = 0, goal: Float = 0
                for j in 0..<count {
                    if j % Int(0.12 * micRate) == 0 { goal = Bool.random(using: &rng) ? talk * Float.random(in: 0.2...1, using: &rng) : 0 }
                    env += (goal - env) * 0.002
                    lp += (Float.random(in: -1...1, using: &rng) - lp) * 0.35
                    hp += (lp - hp) * 0.05
                    rec[j] += env * (lp - hp)
                }
            }
            let r = SEAlignment.analyze(rec, rate: micRate, origin: pre, schedule: plan)
            withExtendedLifetime(core) {}
            return .init(title: title, expected: expected, found: targets.indices.map { r[$0].map { $0.latency * 1000 } }, tolerance: echo > 1 ? 12 : 0.5)
        }
        func t(_ id: String, delay: Float = 0, gain: Float = 0) -> OutputTarget {
            OutputTarget(deviceUID: id, gainDB: gain, delayMS: delay, style: .stereo)
        }
        let two = [t("a"), t("b")]
        let rows = [
            run("speakers + Bluetooth", two, latencies: [12, 213.4], levels: [0.3, 0.1], noise: 0.003, throughDelay: false, expected: [12, 213.4]),
            run("faint Bluetooth next to loud speakers", two, latencies: [8, 287], levels: [0.3, 0.01], noise: 0.004, throughDelay: false, micRate: 44100, expected: [8, 287]),
            run("the faint one again on its own", two, latencies: [8, 287], levels: [0.3, 0.01], noise: 0.004, throughDelay: false, micRate: 44100,
                playing: [1], expected: [nil, 287]),
            run("second output not heard", two, latencies: [12, 200], levels: [0.3, 0], noise: 0.003, throughDelay: false, expected: [12, nil]),
            run("nothing heard", two, latencies: [0, 0], levels: [0, 0], noise: 0.01, throughDelay: false, expected: [nil, nil]),
            run("4 outputs incl. 2.1 s AirPlay", [t("a"), t("b"), t("c"), t("d")], latencies: [11, 168, 254.2, 2100], levels: [0.3, 0.08, 0.1, 0.2], noise: 0.003,
                throughDelay: false, expected: [11, 168, 254.2, 2100]),
            run("check after aligning (through the delays)", [t("a", delay: 201), t("b")], latencies: [12, 213.4], levels: [0.3, 0.1], noise: 0.003,
                throughDelay: true, expected: [213, 213.4]),
        ] + (0..<40).map { k in
            run("echoing room \(k + 1), second output silent", two, latencies: [12.9, 20], levels: [0.3, 0], noise: 0.002, throughDelay: false,
                echo: 1 + Float(k % 3), expected: [12.9, nil])
        } + (0..<20).map { k in
            run("talking \(k + 1), second output silent", two, latencies: [12.9, 20], levels: [0.3, 0], noise: 0.002, throughDelay: false,
                talk: 0.3, expected: [12.9, nil])
        } + (0..<4).map { k in
            run("echoing room \(k + 1), speakers + Bluetooth", two, latencies: [12.9, 213.4], levels: [0.3, 0.1], noise: 0.002, throughDelay: false,
                echo: 0.5 + 0.5 * Float(k), expected: [12.9, 213.4])
        }

        // 10 s delay, and mute acting at once in spite of it
        let core = SERenderCore(channels: 2, sampleRate: sr, layout: SESpeakerLayout.forChannels(2))
        core.setSpatial(false)
        var target = t("long", delay: OutputTarget.maxDelayMS)
        let m = SEMultiOutput(uids: ["long"], channelMap: [(0, 2)], totalChannels: 2, sampleRate: sr, maxFrames: core.maxFrames)
        m.publish([target])
        core.attachMulti(m)
        var first = -1, mutedAt = -1, silentAt = -1, n = 0
        for _ in 0..<Int(11.5 * sr) / block {
            for c in 0..<2 { for i in 0..<block { core.state.pointee.inBuf[c][i] = n + i >= 100 ? 0.25 : 0 } }
            if mutedAt < 0, n > Int(10.5 * sr) { target.muted = true; m.publish([target]); mutedAt = n }
            seProcess(core.state, block)
            let L = m.state.pointee.chains[0].bufL
            for i in 0..<block {
                if first < 0, L[i] != 0 { first = n + i }
                if mutedAt >= 0, L[i] != 0 { silentAt = n + i + 1 }
            }
            n += block
        }
        withExtendedLifetime(core) {}
        return AlignmentSelfTest(rows: rows, longDelayError: first - (100 + Int(10 * sr)), muteMS: Double(silentAt - mutedAt) / sr * 1000)
    }
}

/// Offline check of Apple's stereo spatializer (`StereoStyle.appleSpatial`).
public struct AppleStereoSelfTest: Sendable {
    public struct Row: Sendable {
        public var sampleRate: Double
        /// Upmixer outputs (dB relative to one input channel) for the same sound in both channels, and
        /// for two unrelated sounds: [L, R, C, LFE, Ls, Rs].
        public var sameDB: [Float]
        public var unrelatedDB: [Float]
        /// A click in, a click out: measured delay against the delay the chain declares (frames).
        public var delay: Int
        public var declaredDelay: Int
        /// Rendered level relative to the input, and the largest sample (uneven buffer sizes throughout).
        public var outputDB: Float
        public var peak: Float
        public var renderErrors: Int
        public var verified: Int
        public var differences: [String]
        public var passed: Bool {
            // Same sound in both channels belongs in the centre, unrelated sound in the front pair and
            // the surrounds; the output must be there, finite and on time.
            sameDB.count == 6 && unrelatedDB.count == 6 && sameDB[2] > sameDB[0] + 15 && sameDB[4] < -30
                && unrelatedDB[4] > -12 && unrelatedDB[0] > -6 && delay >= declaredDelay && Double(delay) <= 0.06 * sampleRate
                && outputDB > -20 && outputDB < 12 && peak.isFinite && peak < 4 && renderErrors == 0
                && verified > 20 && differences.isEmpty
        }
    }
    public var rows: [Row]
    public var passed: Bool { !rows.isEmpty && rows.allSatisfy(\.passed) }
}

public extension SpatialEngine {
    static func appleStereoSelfTest() throws -> AppleStereoSelfTest {
        var rows: [AppleStereoSelfTest.Row] = []
        for sr in [48000.0, 44100.0, 192000.0] {
            let maxFrames = 4096
            var seed: UInt64 = 88172645463325252
            func noise() -> Float { seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17; return Float(Int64(bitPattern: seed) >> 40) / Float(1 << 23) * 0.1 }
            let inL = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames), inR = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            let outL = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames), outR = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            defer { inL.deallocate(); inR.deallocate(); outL.deallocate(); outR.deallocate() }
            // Buffer sizes a real device never keeps this uneven: the block collector must not care.
            let sizes = [512, 100, 1024, 333, 480, 7, 2048, 4096, 941]

            /// Feed `seconds` of noise (`same`: one sound in both channels) and return the upmixer's
            /// levels plus the rendered level and peak over the second half.
            func run(same: Bool, seconds: Double) throws -> (levels: [Float], outDB: Float, peak: Float, errors: Int, a: SEAppleStereo) {
                let a = try SEAppleStereo(sampleRate: sr, maxFrames: maxFrames, hrtf: .off)
                let total = Int(seconds * sr)
                var done = 0, k = 0, sumIn = 0.0, sumOut = 0.0, counted = 0
                var peak: Float = 0
                while done < total {
                    let n = min(sizes[k % sizes.count], total - done); k += 1
                    for i in 0..<n { let x = noise(); inL[i] = x; inR[i] = same ? x : noise() }
                    seAppleStereo(a.state, inL, inR, n, outL, outR, meterCoef: Float(1 / (0.3 * sr)))
                    if done >= total / 2 {
                        for i in 0..<n {
                            sumIn += Double(inL[i] * inL[i] + inR[i] * inR[i]); sumOut += Double(outL[i] * outL[i] + outR[i] * outR[i])
                            peak = max(peak, abs(outL[i]), abs(outR[i]))
                        }
                        counted += n
                    }
                    done += n
                }
                let one = Float(sqrt(sumIn / Double(2 * max(counted, 1))))
                let levels = a.levels.map { 20 * log10f(max($0, 1e-9) / max(one, 1e-9)) }
                return (levels, Float(10 * log10(max(sumOut, 1e-20) / max(sumIn, 1e-20))), peak, Int(a.renderErrors), a)
            }
            let same = try run(same: true, seconds: 6)
            let unrelated = try run(same: false, seconds: 6)

            // Delay: a single click after the chain has settled in silence.
            let a = try SEAppleStereo(sampleRate: sr, maxFrames: maxFrames, hrtf: .off)
            for i in 0..<maxFrames { inL[i] = 0; inR[i] = 0 }
            for _ in 0..<8 { seAppleStereo(a.state, inL, inR, 512, outL, outR, meterCoef: 0) }
            var best: Float = 0, at = 0, pos = 0
            for blockIndex in 0..<40 {
                inL[0] = blockIndex == 0 ? 0.5 : 0; inR[0] = inL[0]
                seAppleStereo(a.state, inL, inR, 512, outL, outR, meterCoef: 0)
                for i in 0..<512 { let v = abs(outL[i]) + abs(outR[i]); if v > best { best = v; at = pos + i } }
                pos += 512
            }
            rows.append(.init(sampleRate: sr, sameDB: same.levels, unrelatedDB: unrelated.levels, delay: at, declaredDelay: a.latencyFrames,
                              outputDB: unrelated.outDB, peak: max(same.peak, unrelated.peak), renderErrors: same.errors + unrelated.errors + Int(a.renderErrors),
                              verified: same.a.tuningVerified, differences: same.a.tuningDifferences))
        }
        return AppleStereoSelfTest(rows: rows)
    }
}

// MARK: - Apple earphone EQ presets

public extension EQSettings {
    /// Runs Apple's own EQ unit with each of Apple's earphone files and compares its measured response with our preset.
    static func appleEarphoneSelfTest(sampleRate sr: Double = 48000) -> [(name: String, maxDifferenceDB: Double?, peakDB: Double)] {
        let freqs = (0...150).map { 20 * pow(1000, Double($0) / 150) }
        return applePresets.map { p in
            let ours = preset(p.name).responseDB(at: freqs, sampleRate: sr)
            guard let apple = appleEQResponse(file: "/System/Library/Audio/Tunings/Common/Strips/builtin_headphone_out_\(p.file).austrip", freqs: freqs, sampleRate: sr)
            else { return (p.name, nil, ours.max() ?? 0) }
            return (p.name, zip(ours, apple).map { abs($0 - $1) }.max(), ours.max() ?? 0)
        }
    }

    /// Response in dB of AUNBandEQ loaded with the EQ preset stored in one of Apple's tuning strips.
    private static func appleEQResponse(file: String, freqs: [Double], sampleRate sr: Double) -> [Double]? {
        let nbeq = Int(kAudioUnitSubType_NBandEQ)
        guard let data = FileManager.default.contents(atPath: file),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let effects = (root["strips"] as? [[String: Any]])?.first?["effects"] as? [[String: Any]],
              let state = effects.compactMap({ $0["aupreset"] as? [String: Any] }).first(where: { $0["subtype"] as? Int == nbeq }) else { return nil }
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_NBandEQ,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let comp = AudioComponentFindNext(nil, &desc), AudioComponentInstanceNew(comp, &instance) == noErr, let unit = instance else { return nil }
        defer { AudioComponentInstanceDispose(unit) }
        var format = AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                                                 mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var info = state as CFPropertyList
        // The input is an impulse: the callback writes 1 at sample time 0 and silence after it.
        var callback = AURenderCallbackStruct(inputProc: { _, _, time, _, frames, io in
            for b in UnsafeMutableAudioBufferListPointer(io!) {
                let p = b.mData!.assumingMemoryBound(to: Float.self)
                for i in 0..<Int(frames) { p[i] = time.pointee.mSampleTime == 0 && i == 0 ? 1 : 0 }
            }
            return noErr
        }, inputProcRefCon: nil)
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, formatSize) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, formatSize) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &info, UInt32(MemoryLayout<CFPropertyList>.size)) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(unit) == noErr else { return nil }
        let block = 512, total = 65536
        var out = [Float](), left = [Float](repeating: 0, count: block), right = left
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        while out.count < total {
            let status = left.withUnsafeMutableBytes { l in right.withUnsafeMutableBytes { r -> OSStatus in
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: l.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: r.baseAddress)
                var flags = AudioUnitRenderActionFlags()
                time.mSampleTime = Double(out.count)
                let s = AudioUnitRender(unit, &flags, &time, 0, UInt32(block), list.unsafeMutablePointer)
                if s == noErr { out += UnsafeBufferPointer(start: list[0].mData!.assumingMemoryBound(to: Float.self), count: block) }
                return s
            } }
            guard status == noErr else { return nil }
        }
        return freqs.map { f in
            let w = 2 * Double.pi * f / sr
            var re = 0.0, im = 0.0
            for (i, v) in out.enumerated() where v != 0 { re += Double(v) * cos(w * Double(i)); im -= Double(v) * sin(w * Double(i)) }
            return 10 * log10(max(re * re + im * im, 1e-20))
        }
    }
}
