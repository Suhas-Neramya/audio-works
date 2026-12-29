import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// MARK: - Real-time state
//
// Everything touched from an IO thread lives in plain structs reached through raw pointers, so the
// callbacks never touch Swift reference counting, locks, the allocator or Objective-C.

/// Single-producer / single-consumer multichannel ring buffer (non-interleaved, channel-major).
struct SERingState {
    var channels: Int
    var capacity: Int          // power of two
    var mask: Int
    var data: UnsafeMutablePointer<Float>
    var writeIndex: Int        // written by producer only (monotonic)
    var readIndex: Int         // written by consumer only (monotonic)
    var targetFill: Int        // frames the consumer tries to keep buffered
    var primed: Bool           // consumer-only
    var readPos: Double        // consumer-only fractional read position (varispeed drift compensation)
    var fillAvg: Double        // consumer-only smoothed fill level
    var ratio: Double          // consumer-only current read ratio (1 = nominal)
    // Windowed-sinc fractional resampler (replaces linear interpolation, which rolled off the top
    // octave by up to ~1.5 dB at 48 kHz and made the treble level wobble as the read phase drifted).
    var taps: Int = 0          // multiple of 8
    var phases: Int = 0
    var fir: UnsafeMutablePointer<Float>? = nil     // (phases + 1) x taps, each row sums to 1
    var coef: UnsafeMutablePointer<Float>? = nil    // taps (scratch, consumer-only)
}

/// Kaiser-windowed sinc kernel table for fractional-delay interpolation. Row `j` holds the taps for
/// a fractional position of j / phases; tap k sits at offset k - (taps/2 - 1) samples. The cutoff is
/// at Nyquist, so phase 0 is an exact unit impulse (bit-transparent when the clocks agree);
/// `cutoff` < 1 lowers it to that fraction of Nyquist (decimation).
func seMakeSincTable(taps: Int, phases: Int, beta: Double, cutoff: Double = 1) -> UnsafeMutablePointer<Float> {
    func i0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0, k = 1.0
        while term > 1e-12 * sum { term *= (x / (2 * k)) * (x / (2 * k)); sum += term; k += 1 }
        return sum
    }
    let t = UnsafeMutablePointer<Float>.allocate(capacity: (phases + 1) * taps)
    let half = Double(taps) / 2
    let i0b = i0(beta)
    for j in 0...phases {
        let frac = Double(j) / Double(phases)
        var row = [Double](repeating: 0, count: taps)
        var sum = 0.0
        for k in 0..<taps {
            let x = Double(k) - (half - 1) - frac
            let sinc = abs(x) < 1e-9 ? 1.0 : sin(Double.pi * cutoff * x) / (Double.pi * cutoff * x)
            let r = x / half
            let w = abs(r) >= 1 ? 0 : i0(beta * (1 - r * r).squareRoot()) / i0b
            row[k] = sinc * w
            sum += row[k]
        }
        for k in 0..<taps { t[j * taps + k] = Float(row[k] / sum) }
    }
    return t
}

/// Built-in test signal generator state.
struct SETestSignalState {
    var channels: Int
    var counter: Int64
    var periodFrames: Int64
    var burstFrames: Int64
    var rampFrames: Int64
    var rng: UInt32
    var b0: Float, b1: Float, b2: Float, b3: Float, b4: Float, b5: Float, b6: Float
    var phase: Float
    var phaseInc: Float
    var level: Float
    var lfeChannel: Int
    /// > 0: first play the stereo pattern (L, R, centre) on ch0/ch1 only for this many frames, then all
    /// channels at once (a "9.1.6 burst"). Tests the adaptive upmix on multichannel sources.
    var stereoLeadFrames: Int64 = 0
}

struct SERenderState {
    var mixer: AudioUnit?
    var channels: Int
    var maxFrames: Int
    var inBuf: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    var outL: UnsafeMutablePointer<Float>
    var outR: UnsafeMutablePointer<Float>
    var outABL: UnsafeMutablePointer<AudioBufferList>
    var downL: UnsafeMutablePointer<Float>
    var downR: UnsafeMutablePointer<Float>
    var renderFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>
    var timeStamp: UnsafeMutablePointer<AudioTimeStamp>
    var sampleTime: Float64
    var spatial: Int32         // 1 = render through AUSpatialMixer, 0 = passthrough downmix
    var gain: Float            // linear output gain (current; ramps towards gainTarget)
    var inMS: UnsafeMutablePointer<Float>
    var outMS: UnsafeMutablePointer<Float>
    var meterCoef: Float       // 1 / (tau * sampleRate)
    var renderedFrames: Int64
    var underruns: Int64
    var overruns: Int64
    var renderErrors: Int64
    var lastRenderStatus: OSStatus
    var inputNonZero: Int32
    var ring: UnsafeMutablePointer<SERingState>?
    var test: UnsafeMutablePointer<SETestSignalState>?
    var tapBufferIndex: Int
    var upmix: UnsafeMutablePointer<SEUpmixState>?   // stereo -> 9.1.6 upmixer
    /// 0 = off; 1 = 2-ch source, the mixer's 16 buses always read the upmixer outputs;
    /// 2 = adaptive (multichannel source): while only L/R carry signal, crossfade the buses to the upmix;
    /// 3 = 2-ch source through Apple's stereo spatializer (it replaces the mixer's output);
    /// 4 = adaptive with Apple's stereo spatializer: while only L/R carry signal, crossfade the mixer's
    ///     output to it.
    var upmixOn: Int32
    var apple: UnsafeMutablePointer<SEAppleStereoState>? = nil   // Apple's stereo spatializer (modes 3, 4)
    // Adaptive upmix (mode 2)
    var upMap: UnsafeMutablePointer<Int>? = nil       // per source channel: upmixer output index or -1
    var upL: Int = 0, upR: Int = 1                    // source channels feeding the upmixer
    var upTarget: Int32 = 0                           // 1 = stereo-only long enough -> upmix engaged
    var upStereoFrames: Int = 0                       // consecutive stereo-only frames (with signal)
    var upHoldFrames: Int = 48000                     // 1.0 s
    // Latch: once a real multichannel programme (any non-L/R channel) has played, a stereo-only passage
    // (e.g. a sparse Atmos intro) must not be upmixed. Released by >= 1 s of full silence (track change)
    // or a long stereo-only stretch (`upLatchHoldFrames`, a stereo track played gaplessly after Atmos).
    var upMultiSeen: Int32 = 0
    var upSilentFrames: Int = 0
    var upLatchHoldFrames: Int = 8 * 48000
    var xf: Float = 0                                 // crossfade raw (0) -> upmix (1), at block end
    var xfFrom: Float = 0                             // crossfade at block start (for the mixer callback)
    var xfStep: Float = 0                             // per frame (1 / ~75 ms)
    // Multi-output: per-output chains (style / EQ / gain / delay) and the channel map
    var multi: UnsafeMutablePointer<SEMultiState>? = nil
    /// Host time at which the buffer being rendered is due at the output device.
    var outHostTime: UInt64 = 0
    // Channel solo ("isolate"): -1 = off, else only this bus / channel is heard. Per-channel gains ramp
    // towards their target over ~15 ms so engaging or releasing a solo never clicks.
    // LFE bus: 4th-order (Linkwitz-Riley) 120 Hz low-pass, as a real subwoofer channel is band-limited.
    // Without it, anything above ~120 Hz on the LFE track (encoder leakage, dither) reaches the ears
    // un-spatialised and muddies the bass / low-mid detail.
    var gainTarget: Float = 1
    var gainStep: Float = 1.0 / 960   // full-scale change per frame (~20 ms)
    var lfeBus: Int = -1
    var lfeLP1 = SEBiquad(), lfeLP2 = SEBiquad()
    var solo: Int32 = -1
    var soloStep: Float = 0.0015
    var busGain: UnsafeMutablePointer<Float>? = nil   // mixer buses (speaker positions)
    var dmGain: UnsafeMutablePointer<Float>? = nil    // passthrough / downmix channels
    // Diagnostics: capture of the final stereo output (interleaved), single-output mode only.
    var rec: UnsafeMutablePointer<Float>? = nil
    var recCap: Int = 0
    var recPos: Int = 0
}

let seSoloSlots = 32

/// Apply the solo gain for channel `ch` to `p[0..<n]`, ramping `gains[ch]` toward its target.
@inline(__always)
func seApplySolo(_ s: UnsafeMutablePointer<SERenderState>, _ gains: UnsafeMutablePointer<Float>?, _ ch: Int,
                 _ p: UnsafeMutablePointer<Float>, _ n: Int) {
    guard let gains, ch < seSoloSlots else { return }
    let solo = Int(s.pointee.solo)
    let target: Float = (solo < 0 || solo == ch) ? 1 : 0
    var g = gains[ch]
    if g == target {
        if g == 0 { p.update(repeating: 0, count: n) }
        return
    }
    let step = s.pointee.soloStep
    for i in 0..<n {
        g = target > g ? min(g + step, target) : max(g - step, target)
        p[i] *= g
    }
    gains[ch] = g
}

/// Owns the pre-allocated real-time state. Callbacks receive `state` as their refCon.
final class SERenderCore {
    let state: UnsafeMutablePointer<SERenderState>
    let channels: Int
    let sampleRate: Double
    let maxFrames: Int
    private var ownedRing: UnsafeMutablePointer<SERingState>?
    private var ownedTest: UnsafeMutablePointer<SETestSignalState>?

    init(channels: Int, sampleRate: Double, maxFrames: Int = 4096, layout: SESpeakerLayout) {
        self.channels = channels
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        let inBuf = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: max(channels, 1))
        for c in 0..<max(channels, 1) {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            p.initialize(repeating: 0, count: maxFrames)
            inBuf[c] = p
        }
        let outL = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        outL.initialize(repeating: 0, count: maxFrames)
        let outR = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
        outR.initialize(repeating: 0, count: maxFrames)
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4), mData: UnsafeMutableRawPointer(outL))
        abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4), mData: UnsafeMutableRawPointer(outR))
        let downL = UnsafeMutablePointer<Float>.allocate(capacity: max(channels, 1))
        let downR = UnsafeMutablePointer<Float>.allocate(capacity: max(channels, 1))
        for c in 0..<max(channels, 1) {
            downL[c] = c < layout.channelCount ? layout.speakers[c].downmixL : 0
            downR[c] = c < layout.channelCount ? layout.speakers[c].downmixR : 0
        }
        let flags = UnsafeMutablePointer<AudioUnitRenderActionFlags>.allocate(capacity: 1)
        flags.initialize(to: [])
        let ts = UnsafeMutablePointer<AudioTimeStamp>.allocate(capacity: 1)
        ts.initialize(to: AudioTimeStamp())
        let inMS = UnsafeMutablePointer<Float>.allocate(capacity: max(channels, 1))
        inMS.initialize(repeating: 0, count: max(channels, 1))
        let outMS = UnsafeMutablePointer<Float>.allocate(capacity: 2)
        outMS.initialize(repeating: 0, count: 2)

        state = UnsafeMutablePointer<SERenderState>.allocate(capacity: 1)
        state.initialize(to: SERenderState(
            mixer: nil, channels: channels, maxFrames: maxFrames, inBuf: inBuf, outL: outL, outR: outR,
            outABL: abl.unsafeMutablePointer, downL: downL, downR: downR, renderFlags: flags, timeStamp: ts,
            sampleTime: 0, spatial: 1, gain: 1, inMS: inMS, outMS: outMS,
            meterCoef: Float(1.0 / (0.3 * sampleRate)), renderedFrames: 0, underruns: 0, overruns: 0,
            renderErrors: 0, lastRenderStatus: noErr, inputNonZero: 0, ring: nil, test: nil, tapBufferIndex: 0,
            upmix: nil, upmixOn: 0))
        let upMap = UnsafeMutablePointer<Int>.allocate(capacity: max(channels, 1))
        upMap.initialize(repeating: -1, count: max(channels, 1))
        self.upMap = upMap
        state.pointee.upMap = upMap
        state.pointee.upHoldFrames = Int(sampleRate)                  // 1.0 s
        state.pointee.upLatchHoldFrames = Int(8 * sampleRate)         // 8 s
        state.pointee.gainStep = Float(1 / (0.02 * sampleRate))
        state.pointee.lfeBus = channels >= 6 ? 3 : -1                 // L R C LFE ... (WAVE / Atmos order)
        state.pointee.lfeLP1 = .lowpass(120, sampleRate)
        state.pointee.lfeLP2 = .lowpass(120, sampleRate)
        state.pointee.xfStep = Float(1.0 / (0.075 * sampleRate))      // 75 ms crossfade
        let bg = UnsafeMutablePointer<Float>.allocate(capacity: seSoloSlots)
        bg.initialize(repeating: 1, count: seSoloSlots)
        let dg = UnsafeMutablePointer<Float>.allocate(capacity: seSoloSlots)
        dg.initialize(repeating: 1, count: seSoloSlots)
        busGain = bg; dmGain = dg
        state.pointee.busGain = bg
        state.pointee.dmGain = dg
        state.pointee.soloStep = Float(1.0 / (0.015 * sampleRate))    // 15 ms fade
    }

    private var busGain: UnsafeMutablePointer<Float>!
    private var dmGain: UnsafeMutablePointer<Float>!

    private var recBuffer: UnsafeMutablePointer<Float>?
    /// Diagnostics: start capturing the rendered stereo output (up to `frames` frames).
    func startRecording(frames: Int) {
        guard recBuffer == nil else { return }
        let b = UnsafeMutablePointer<Float>.allocate(capacity: frames * 2)
        b.initialize(repeating: 0, count: frames * 2)
        recBuffer = b
        state.pointee.recPos = 0
        state.pointee.recCap = frames
        OSMemoryBarrier()
        state.pointee.rec = b
    }
    /// Stop capturing; returns interleaved stereo samples. Call after IO has stopped.
    func takeRecording() -> [Float] {
        guard let b = recBuffer else { return [] }
        state.pointee.rec = nil
        OSMemoryBarrier()
        usleep(50_000)   // let an in-flight IO cycle finish writing before the buffer is freed
        let n = min(state.pointee.recPos, state.pointee.recCap)
        let out = Array(UnsafeBufferPointer(start: b, count: n * 2))
        b.deallocate()
        recBuffer = nil
        return out
    }

    /// Isolate one channel (bus index in the mixer's layout; 9.1.6 order while upmixing), or nil for all.
    func setSolo(_ channel: Int?) { state.pointee.solo = Int32(channel ?? -1) }

    private var ownedUpmix: SEUpmixer?
    private let upMap: UnsafeMutablePointer<Int>

    /// Allocate the stereo -> 9.1.6 upmixer (once, for sources with >= 2 channels).
    /// Call only while IO is stopped (before start, or with the path paused).
    func attachUpmix() {
        guard ownedUpmix == nil, channels >= 2 else { return }
        let u = SEUpmixer(sampleRate: sampleRate, maxFrames: maxFrames)
        ownedUpmix = u
        state.pointee.upmix = u.state
    }

    /// 2-channel sources: route the mixer's 16 buses from the upmixer (true) or the source (false).
    /// Call only while IO is stopped or no mixer is attached.
    func setUpmix(_ on: Bool) {
        state.pointee.upmixOn = (on && state.pointee.upmix != nil) ? 1 : 0
        resetAdaptive()
    }

    /// Multichannel sources: enable the adaptive upmix. `map[c]` = upmixer output (9.1.6 index) for
    /// source channel c, or -1; `left`/`right` = source channels fed to the upmixer.
    /// Call only while IO is stopped or no mixer is attached.
    func setAdaptiveUpmix(map: [Int], left: Int, right: Int) {
        guard state.pointee.upmix != nil, channels > 2, map.count == channels else { setUpmix(false); return }
        for c in 0..<channels { upMap[c] = map[c] }
        state.pointee.upL = left
        state.pointee.upR = right
        resetAdaptive()
        state.pointee.upmixOn = 2
    }

    private var ownedApple: SEAppleStereo?
    var appleStereo: SEAppleStereo? { ownedApple }

    /// Build Apple's stereo spatializer for this source. Call only while IO is stopped.
    func attachAppleStereo(hrtf: HRTFMode) throws {
        detachAppleStereo()
        guard channels >= 2 else { return }
        let a = try SEAppleStereo(sampleRate: sampleRate, maxFrames: maxFrames, hrtf: hrtf)
        ownedApple = a
        state.pointee.apple = a.state
    }

    /// Call only while IO is stopped.
    func detachAppleStereo() {
        if state.pointee.upmixOn >= 3 { state.pointee.upmixOn = 0 }
        state.pointee.apple = nil
        ownedApple = nil
    }

    /// Route stereo through Apple's spatializer: always (2-channel source), or for a multichannel source
    /// only while `left` / `right` alone carry signal. Call only while IO is stopped.
    func setAppleStereo(adaptive: Bool, left: Int = 0, right: Int = 1) {
        guard state.pointee.apple != nil, channels > max(left, right) else { return }
        state.pointee.upL = left
        state.pointee.upR = right
        resetAdaptive()
        state.pointee.upmixOn = adaptive ? 4 : 3
    }

    private func resetAdaptive() {
        state.pointee.upMultiSeen = 0
        state.pointee.upSilentFrames = 0
        state.pointee.upTarget = 0
        state.pointee.upStereoFrames = 0
        state.pointee.xf = 0
        state.pointee.xfFrom = 0
    }

    var upmixLevels: [Float] { state.pointee.upmixOn >= 3 ? (ownedApple?.levels ?? []) : (ownedUpmix?.levels ?? []) }
    /// True while the upmix actually feeds the output (always for the 2-ch modes 1 and 3; modes 2 and 4
    /// while engaged).
    var upmixEngaged: Bool {
        switch state.pointee.upmixOn {
        case 1, 3: return true
        case 2, 4: return state.pointee.upTarget != 0
        default: return false
        }
    }
    var appleStereoOn: Bool { state.pointee.upmixOn >= 3 }

    private(set) var multiOutput: SEMultiOutput?
    /// Attach the per-output chains. Call only while IO is stopped (before start).
    /// The engine's own 120 Hz low-pass on the LFE channel. Off when the mixer filters that channel itself.
    /// Call only while no render is running.
    func setLFEFilter(_ on: Bool) {
        state.pointee.lfeBus = on && channels >= 6 ? 3 : -1
    }

    func attachMulti(_ m: SEMultiOutput?) {
        multiOutput = m
        state.pointee.multi = m?.state
    }
    /// Multi-output: the binaural render ran in the last block (some output needed it).
    var binauralRendered: Bool { state.pointee.multi.map { $0.pointee.binauralRendered != 0 } ?? true }

    /// Attach a ring buffer (loopback path). `capacity` is rounded up to a power of two.
    func attachRing(capacityFrames: Int, targetFill: Int) {
        var cap = 1
        while cap < capacityFrames { cap <<= 1 }
        let data = UnsafeMutablePointer<Float>.allocate(capacity: cap * max(channels, 1))
        data.initialize(repeating: 0, count: cap * max(channels, 1))
        let ring = UnsafeMutablePointer<SERingState>.allocate(capacity: 1)
        ring.initialize(to: SERingState(channels: channels, capacity: cap, mask: cap - 1, data: data,
                                        writeIndex: 0, readIndex: 0, targetFill: min(targetFill, cap / 2), primed: false,
                                        readPos: 0, fillAvg: 0, ratio: 1))
        // Taps by rate: the pass band only has to reach 20 kHz, so higher rates need fewer taps.
        let taps = sampleRate <= 50_000 ? 48 : (sampleRate <= 100_000 ? 32 : 16)
        let phases = 512
        ring.pointee.taps = taps
        ring.pointee.phases = phases
        ring.pointee.fir = seMakeSincTable(taps: taps, phases: phases, beta: 10)
        let coef = UnsafeMutablePointer<Float>.allocate(capacity: taps)
        coef.initialize(repeating: 0, count: taps)
        ring.pointee.coef = coef
        ownedRing = ring
        state.pointee.ring = ring
    }

    /// Attach the built-in test generator.
    func attachTestSignal(stereoLeadSeconds: Double = 0) {
        let t = UnsafeMutablePointer<SETestSignalState>.allocate(capacity: 1)
        let sr = sampleRate
        // 0.6 s per channel (0.45 s burst) up to 8 channels; with more channels the slot shrinks so a
        // full cycle stays at ~4.8 s (12 ch: 0.4 s, 16 ch: 0.3 s) and every channel is reached quickly.
        let slot = channels > 8 ? 0.6 * 8 / Double(channels) : 0.6
        t.initialize(to: SETestSignalState(
            channels: channels, counter: 0, periodFrames: Int64(slot * sr), burstFrames: Int64(slot * 0.75 * sr),
            rampFrames: Int64(0.005 * sr), rng: 0x1234_5678, b0: 0, b1: 0, b2: 0, b3: 0, b4: 0, b5: 0, b6: 0,
            phase: 0, phaseInc: Float(2 * Double.pi * 60 / sr), level: 0.1, lfeChannel: channels >= 6 ? 3 : -1,
            stereoLeadFrames: Int64(max(stereoLeadSeconds, 0) * sr)))
        ownedTest = t
        state.pointee.test = t
    }

    func setMixer(_ unit: AudioUnit?) { state.pointee.mixer = unit }
    func setSpatial(_ on: Bool) { state.pointee.spatial = on ? 1 : 0 }
    func setGainDB(_ db: Float) { setGain(powf(10, db / 20)) }
    /// Target output gain (linear). The render thread glides to it over ~20 ms (no zipper noise).
    func setGain(_ g: Float) { state.pointee.gainTarget = g }

    var inputLevels: [Float] { (0..<channels).map { sqrtf(max(state.pointee.inMS[$0], 0)) } }
    var outputLevels: [Float] { [sqrtf(max(state.pointee.outMS[0], 0)), sqrtf(max(state.pointee.outMS[1], 0))] }

    deinit {
        let s = state.pointee
        for c in 0..<max(channels, 1) { s.inBuf[c].deallocate() }
        s.inBuf.deallocate()
        s.outL.deallocate(); s.outR.deallocate()
        free(s.outABL)
        s.downL.deallocate(); s.downR.deallocate()
        s.renderFlags.deallocate(); s.timeStamp.deallocate()
        s.inMS.deallocate(); s.outMS.deallocate()
        if let r = ownedRing {
            r.pointee.data.deallocate(); r.pointee.fir?.deallocate(); r.pointee.coef?.deallocate(); r.deallocate()
        }
        if let t = ownedTest { t.deallocate() }
        upMap.deallocate()
        busGain.deallocate(); dmGain.deallocate()
        state.deallocate()
    }
}

// MARK: - Real-time functions (no allocation, no locks, no ARC)

/// Render `frames` frames from `inBuf` into `outL`/`outR` (spatial mixer or passthrough downmix),
/// apply gain and update the meters.
@inline(__always)
func seProcess(_ s: UnsafeMutablePointer<SERenderState>, _ framesIn: Int) {
    let frames = min(framesIn, s.pointee.maxFrames)
    if frames <= 0 { return }
    let channels = s.pointee.channels
    let inBuf = s.pointee.inBuf
    let coef = min(Float(frames) * s.pointee.meterCoef, 1)

    // Input meters (+ the loudest non-L/R channel and the L/R level for the adaptive upmix)
    var nonZero = false
    let upL = s.pointee.upL, upR = s.pointee.upR
    var otherMS: Float = 0, lrMS: Float = 0
    for c in 0..<channels {
        let p = inBuf[c]
        var sum: Float = 0
        for i in 0..<frames { let v = p[i]; sum += v * v }
        if sum > 0 { nonZero = true }
        let ms = sum / Float(frames)
        s.pointee.inMS[c] += coef * (ms - s.pointee.inMS[c])
        if c == upL || c == upR { lrMS = max(lrMS, ms) } else { otherMS = max(otherMS, ms) }
    }
    if nonZero { s.pointee.inputNonZero = 1 }

    // Multi-output: render the binaural mix only if an output needs it (style .binaural with spatial
    // rendering on, or a style crossfade in progress), and the downmix only if an output needs that.
    let spatialMode = s.pointee.spatial != 0 && s.pointee.mixer != nil
    let multi = s.pointee.multi
    var needBin = true, needDown = false
    if let m = multi {
        needBin = false
        for k in 0..<m.pointee.count {
            let c = m.pointee.chains + k
            seChainPull(c)
            let tgt: Float = (c.pointee.style == 1 || !spatialMode) ? 1 : 0
            if tgt == 0 || c.pointee.srcMix < 1 { needBin = true }
            if tgt == 1 || c.pointee.srcMix > 0 { needDown = true }
        }
        m.pointee.binauralRendered = (spatialMode && needBin) ? 1 : 0
    }
    let spatialOn = spatialMode && needBin
    var appleWarm = false   // mode 4: Apple's stereo spatializer runs this block
    switch s.pointee.upmixOn {
    case 1:
        // 2-channel source: the upmix always feeds the mixer's 16 buses (spatial rendering only).
        if spatialOn, channels >= 2, let u = s.pointee.upmix {
            seUpmix(u, inBuf[0], inBuf[1], frames, meterCoef: s.pointee.meterCoef)
        }
    case 2, 4:
        // Multichannel source: engage only after >= 1 s with signal on L/R alone; any other channel carrying
        // signal in a block (anything but digital silence) disengages at once, so real 5.1 / 7.1 / Atmos is
        // never upmixed, however quiet the passage. macOS writes exact zeros to the channels a stereo source
        // does not use, and the loopback is bit-transparent (volume is applied after rendering).
        s.pointee.xfFrom = s.pointee.xf
        let own = s.pointee.upmixOn == 2 ? s.pointee.upmix : nil
        if spatialOn, own != nil || (s.pointee.upmixOn == 4 && s.pointee.apple != nil) {
            let othersActive = otherMS > 1e-14         // -140 dBFS RMS: not digital silence
            if othersActive {
                s.pointee.upStereoFrames = 0
                s.pointee.upTarget = 0
                s.pointee.upMultiSeen = 1
                s.pointee.upSilentFrames = 0
            } else if lrMS > 1e-12 {                   // -120 dBFS RMS: stereo programme present
                s.pointee.upSilentFrames = 0
                s.pointee.upStereoFrames += frames
                let hold = s.pointee.upMultiSeen != 0 ? s.pointee.upLatchHoldFrames : s.pointee.upHoldFrames
                if s.pointee.upStereoFrames >= hold { s.pointee.upTarget = 1; s.pointee.upMultiSeen = 0 }
            } else if lrMS < 1e-14 {                   // digital silence (track change / pause)
                s.pointee.upSilentFrames += frames
                if s.pointee.upSilentFrames >= s.pointee.upHoldFrames { s.pointee.upMultiSeen = 0 }
            }
            let step = s.pointee.xfStep * Float(frames)
            if s.pointee.upTarget != 0 { s.pointee.xf = min(s.pointee.xf + step, 1) }
            else { s.pointee.xf = max(s.pointee.xf - step, 0) }
            // Keep the upmixer warm while the input is stereo-only so it is primed when it engages.
            appleWarm = own == nil && (!othersActive || s.pointee.xf > 0 || s.pointee.xfFrom > 0)
            if let u = own, !othersActive || s.pointee.xf > 0 || s.pointee.xfFrom > 0 {
                seUpmix(u, inBuf[upL], inBuf[upR], frames, meterCoef: s.pointee.meterCoef)
            }
        } else {
            s.pointee.upTarget = 0
            s.pointee.upStereoFrames = 0
            s.pointee.xf = 0
            s.pointee.xfFrom = 0
        }
    default:
        break
    }

    let outL = s.pointee.outL
    let outR = s.pointee.outR
    var rendered = false
    if spatialOn, s.pointee.upmixOn == 3, channels >= 2, let a = s.pointee.apple {
        // 2-channel source: Apple's stereo spatializer is the whole render.
        seAppleStereo(a, inBuf[0], inBuf[1], frames, outL, outR, meterCoef: s.pointee.meterCoef)
        rendered = true
    } else if spatialOn, let mixer = s.pointee.mixer {
        let abl = UnsafeMutableAudioBufferListPointer(s.pointee.outABL)
        abl[0].mNumberChannels = 1
        abl[0].mDataByteSize = UInt32(frames * 4)
        abl[0].mData = UnsafeMutableRawPointer(outL)
        abl[1].mNumberChannels = 1
        abl[1].mDataByteSize = UInt32(frames * 4)
        abl[1].mData = UnsafeMutableRawPointer(outR)
        s.pointee.renderFlags.pointee = []
        s.pointee.timeStamp.pointee.mSampleTime = s.pointee.sampleTime
        s.pointee.timeStamp.pointee.mFlags = .sampleTimeValid
        let status = AudioUnitRender(mixer, s.pointee.renderFlags, s.pointee.timeStamp, 0, UInt32(frames), s.pointee.outABL)
        if status == noErr {
            // The AU may have substituted its own buffers.
            if let d = abl[0].mData, d != UnsafeMutableRawPointer(outL) { outL.update(from: d.assumingMemoryBound(to: Float.self), count: frames) }
            if let d = abl[1].mData, d != UnsafeMutableRawPointer(outR) { outR.update(from: d.assumingMemoryBound(to: Float.self), count: frames) }
            rendered = true
        } else {
            s.pointee.renderErrors += 1
            s.pointee.lastRenderStatus = status
        }
        if appleWarm, let a = s.pointee.apple {
            // Stereo on a multichannel source: fade from the mixer's render to Apple's stereo spatializer.
            // shortcut: the mixer still renders while fully faded over, skip it if CPU ever matters.
            seAppleStereo(a, inBuf[upL], inBuf[upR], frames, a.pointee.tmpL, a.pointee.tmpR, meterCoef: s.pointee.meterCoef)
            let x0 = s.pointee.xfFrom, x1 = s.pointee.xf
            if rendered, x0 > 0 || x1 > 0 {
                let tl = a.pointee.tmpL, tr = a.pointee.tmpR
                let dx = (x1 - x0) / Float(frames)
                var x = x0
                for i in 0..<frames {
                    x += dx
                    outL[i] += (tl[i] - outL[i]) * x
                    outR[i] += (tr[i] - outR[i]) * x
                }
            }
        }
    }
    if let m = multi {
        if !rendered && needBin {
            outL.update(repeating: 0, count: frames)
            outR.update(repeating: 0, count: frames)
        }
        if needDown { seDownmix(s, m.pointee.dmL, m.pointee.dmR, frames) }
    } else if !rendered {
        if s.pointee.spatial != 0 && s.pointee.mixer != nil {
            outL.update(repeating: 0, count: frames)
            outR.update(repeating: 0, count: frames)
        } else {
            // Passthrough downmix
            let dl = s.pointee.downL, dr = s.pointee.downR
            outL.update(repeating: 0, count: frames)
            outR.update(repeating: 0, count: frames)
            for c in 0..<channels {
                let gl = dl[c], gr = dr[c]
                let p = inBuf[c]
                seApplySolo(s, s.pointee.dmGain, c, p, frames)
                if gl != 0 { for i in 0..<frames { outL[i] += gl * p[i] } }
                if gr != 0 { for i in 0..<frames { outR[i] += gr * p[i] } }
            }
        }
    }
    s.pointee.sampleTime += Float64(frames)

    if let m = multi {
        // Every output's own chain (style, delay, EQ, gain, global output gain, meters).
        let (g0, dg) = seNextGain(s, frames)
        let dmL = m.pointee.dmL, dmR = m.pointee.dmR
        // One probe and one set of fade targets for the whole block: the main thread may change them any time.
        var block = m.pointee
        if let p = block.probe, p.pointee.startHost == 0 { p.pointee.startHost = max(s.pointee.outHostTime, 1) }
        for k in 0..<block.count {
            seChainProcess(&block, k, frames, binL: outL, binR: outR, dmL: dmL, dmR: dmR,
                           binAvailable: spatialMode, g0: g0, dg: dg, meterCoef: s.pointee.meterCoef)
        }
        seAdvanceAlignment(m, block.probe, frames)
        s.pointee.renderedFrames += Int64(frames)
        return
    }

    // Gain, then the output meters
    let (g0, dg) = seNextGain(s, frames)
    var g = g0
    for i in 0..<frames { g += dg; outL[i] *= g; outR[i] *= g }
    var sl: Float = 0, sr: Float = 0
    for i in 0..<frames {
        let l = outL[i], r = outR[i]
        sl += l * l; sr += r * r
    }
    if let rec = s.pointee.rec {
        let pos = s.pointee.recPos
        let n = min(frames, s.pointee.recCap - pos)
        if n > 0 {
            for i in 0..<n { rec[(pos + i) * 2] = outL[i]; rec[(pos + i) * 2 + 1] = outR[i] }
            s.pointee.recPos = pos + n
        }
    }
    s.pointee.outMS[0] += coef * (sl / Float(frames) - s.pointee.outMS[0])
    s.pointee.outMS[1] += coef * (sr / Float(frames) - s.pointee.outMS[1])
    s.pointee.renderedFrames += Int64(frames)
}

/// Output gain for this block: glide from the current gain towards `gainTarget` (at most `gainStep`
/// per frame). Returns the start gain and the per-frame increment.
@inline(__always)
func seNextGain(_ s: UnsafeMutablePointer<SERenderState>, _ frames: Int) -> (Float, Float) {
    let g0 = s.pointee.gain, t = s.pointee.gainTarget
    let maxDelta = s.pointee.gainStep * Float(frames)
    let g1 = abs(t - g0) <= maxDelta ? t : g0 + (t > g0 ? maxDelta : -maxDelta)
    s.pointee.gain = g1
    return (g0, frames > 0 ? (g1 - g0) / Float(frames) : 0)
}

/// Passthrough (mode .off) stereo downmix of the render inputs. For a stereo-only source the L/R gains are
/// exactly 1 / 0, so L and R come out bit-identical.
@inline(__always)
func seDownmix(_ s: UnsafeMutablePointer<SERenderState>, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>, _ frames: Int) {
    let dl = s.pointee.downL, dr = s.pointee.downR
    let inBuf = s.pointee.inBuf
    outL.update(repeating: 0, count: frames)
    outR.update(repeating: 0, count: frames)
    for c in 0..<s.pointee.channels {
        let gl = dl[c], gr = dr[c]
        let p = inBuf[c]
        seApplySolo(s, s.pointee.dmGain, c, p, frames)
        if gl != 0 { for i in 0..<frames { outL[i] += gl * p[i] } }
        if gr != 0 { for i in 0..<frames { outR[i] += gr * p[i] } }
    }
}

/// Multi-output: write every output's L/R into its channels of the device (aggregate) buffer list.
@inline(__always)
func seWriteMultiOutput(_ m: UnsafeMutablePointer<SEMultiState>, _ n: Int, _ out: UnsafeMutableAudioBufferListPointer) {
    let chains = m.pointee.chains, chanChain = m.pointee.chanChain, chanKind = m.pointee.chanKind
    let chanCount = m.pointee.chanCount
    var channelBase = 0
    for b in 0..<out.count {
        guard let data = out[b].mData else { continue }
        let nch = max(Int(out[b].mNumberChannels), 1)
        let bufFrames = Int(out[b].mDataByteSize) / (4 * nch)
        let f = min(n, bufFrames)
        let p = data.assumingMemoryBound(to: Float.self)
        for c in 0..<nch {
            let ch = channelBase + c
            let k = ch < chanCount ? Int(chanChain[ch]) : -1
            if k < 0 {
                if nch == 1 { p.update(repeating: 0, count: bufFrames) } else { for i in 0..<bufFrames { p[i * nch + c] = 0 } }
                continue
            }
            let L = chains[k].bufL, R = chains[k].bufR
            let kind = chanKind[ch]
            if nch == 1 {
                switch kind {
                case 0: p.update(from: L, count: f)
                case 1: p.update(from: R, count: f)
                default: for i in 0..<f { p[i] = 0.5 * (L[i] + R[i]) }
                }
                if f < bufFrames { (p + f).update(repeating: 0, count: bufFrames - f) }
            } else {
                for i in 0..<bufFrames {
                    var v: Float = 0
                    if i < f { v = kind == 0 ? L[i] : (kind == 1 ? R[i] : 0.5 * (L[i] + R[i])) }
                    p[i * nch + c] = v
                }
            }
        }
        channelBase += nch
    }
}

/// Copy the rendered stereo signal into an output buffer list (interleaved or not).
@inline(__always)
func seWriteOutput(_ s: UnsafeMutablePointer<SERenderState>, _ frames: Int, _ out: UnsafeMutableAudioBufferListPointer) {
    let n = min(frames, s.pointee.maxFrames)
    if let m = s.pointee.multi { seWriteMultiOutput(m, n, out); return }
    let outL = s.pointee.outL, outR = s.pointee.outR
    var channelBase = 0
    for b in 0..<out.count {
        guard let data = out[b].mData else { continue }
        let nch = max(Int(out[b].mNumberChannels), 1)
        let bufFrames = Int(out[b].mDataByteSize) / (4 * nch)
        let f = min(n, bufFrames)
        let p = data.assumingMemoryBound(to: Float.self)
        if nch == 1 {
            let src: UnsafeMutablePointer<Float>? = channelBase == 0 ? outL : (channelBase == 1 ? outR : nil)
            if let src { p.update(from: src, count: f) } else { p.update(repeating: 0, count: bufFrames) }
            if out.count == 1 { for i in 0..<f { p[i] = 0.5 * (outL[i] + outR[i]) } }
        } else {
            for i in 0..<bufFrames {
                let base = i * nch
                for c in 0..<nch {
                    let ch = channelBase + c
                    var v: Float = 0
                    if i < f { v = ch == 0 ? outL[i] : (ch == 1 ? outR[i] : 0) }
                    p[base + c] = v
                }
            }
        }
        channelBase += nch
    }
}

@inline(__always)
func seZeroInputs(_ s: UnsafeMutablePointer<SERenderState>, _ frames: Int) {
    for c in 0..<s.pointee.channels { s.pointee.inBuf[c].update(repeating: 0, count: frames) }
}

/// Producer side: append `frames` frames from `src` (non-interleaved channel pointers).
@inline(__always)
func seRingWrite(_ r: UnsafeMutablePointer<SERingState>, _ src: UnsafeMutableAudioBufferListPointer, _ frames: Int) -> Bool {
    let w = r.pointee.writeIndex
    OSMemoryBarrier()
    let rd = r.pointee.readIndex
    let cap = r.pointee.capacity
    if w - rd + frames > cap { return false }
    let mask = r.pointee.mask
    let chans = r.pointee.channels
    let data = r.pointee.data
    for c in 0..<chans {
        let dst = data + c * cap
        if c < src.count, let m = src[c].mData {
            let p = m.assumingMemoryBound(to: Float.self)
            for i in 0..<frames { dst[(w + i) & mask] = p[i] }
        } else {
            for i in 0..<frames { dst[(w + i) & mask] = 0 }
        }
    }
    OSMemoryBarrier()
    r.pointee.writeIndex = w + frames
    return true
}

/// Consumer side: fill `frames` frames of the render inputs from the ring.
/// The capture and playback devices run on independent clocks, so the reader varispeeds slightly
/// (max +/-0.2 %, Kaiser-windowed sinc interpolation) to hold the fill level at `targetFill`; larger excursions
/// are handled by skipping (overrun) or re-priming (underrun).
@inline(__always)
func seRingReadIntoInputs(_ s: UnsafeMutablePointer<SERenderState>, _ r: UnsafeMutablePointer<SERingState>, _ frames: Int) {
    let w = r.pointee.writeIndex
    OSMemoryBarrier()
    let target = r.pointee.targetFill
    var pos = r.pointee.readPos
    var avail = w - Int(pos)
    if !r.pointee.primed {
        if avail >= target + frames {
            r.pointee.primed = true
            pos = Double(w - target - frames)
            r.pointee.fillAvg = Double(target)
            r.pointee.ratio = 1
            avail = target + frames
        } else {
            seZeroInputs(s, frames)
            return
        }
    }
    if avail > target * 4 + frames {
        // Producer ran far ahead (stall / start-up): drop to the target fill.
        pos = Double(w - target - frames)
        avail = target + frames
        r.pointee.fillAvg = Double(target)
        s.pointee.overruns += 1
    }
    // Drift control: P controller on the smoothed fill level that remains after this read.
    var fill = r.pointee.fillAvg
    fill += 0.02 * (Double(avail - frames) - fill)
    r.pointee.fillAvg = fill
    var ratio = 1 + (fill - Double(target)) / Double(max(target, 1)) * 0.002
    if ratio > 1.002 { ratio = 1.002 } else if ratio < 0.998 { ratio = 0.998 }
    r.pointee.ratio = ratio
    let taps = r.pointee.taps
    let needed = Int(Double(frames) * ratio) + max(taps, 2) + 1
    if avail < needed {
        seZeroInputs(s, frames)
        s.pointee.underruns += 1
        r.pointee.primed = false
        r.pointee.readPos = pos
        OSMemoryBarrier()
        r.pointee.readIndex = Int(pos)
        return
    }
    let mask = r.pointee.mask, cap = r.pointee.capacity, data = r.pointee.data
    let chans = min(r.pointee.channels, s.pointee.channels)
    let base = Int(pos)
    let frac0 = pos - Double(base)
    if let fir = r.pointee.fir, let coef = r.pointee.coef, taps >= 8 {
        // Output i sits at fractional position base + p (+ a constant taps/2 - 1 frame delay).
        let phases = r.pointee.phases
        let groups = taps / 8
        let cv = UnsafeMutableRawPointer(coef)
        var p = frac0
        for i in 0..<frames {
            let ip = Int(p)
            let fp = (p - Double(ip)) * Double(phases)
            var row = Int(fp)
            if row >= phases { row = phases - 1 }
            let t = Float(fp - Double(row))
            let r0 = fir + row * taps, r1 = r0 + taps
            for k in 0..<taps { coef[k] = r0[k] + (r1[k] - r0[k]) * t }
            let start = (base + ip) & mask
            if start + taps <= cap {
                for c in 0..<chans {
                    let sp = UnsafeRawPointer(data + c * cap + start)
                    var acc = SIMD8<Float>()
                    for g in 0..<groups {
                        acc += sp.loadUnaligned(fromByteOffset: g * 32, as: SIMD8<Float>.self)
                            * cv.loadUnaligned(fromByteOffset: g * 32, as: SIMD8<Float>.self)
                    }
                    s.pointee.inBuf[c][i] = acc.sum()
                }
            } else {
                for c in 0..<chans {
                    let src = data + c * cap
                    var acc: Float = 0
                    for k in 0..<taps { acc += src[(start + k) & mask] * coef[k] }
                    s.pointee.inBuf[c][i] = acc
                }
            }
            p += ratio
        }
    } else {
        for c in 0..<chans {
            let src = data + c * cap
            let dst = s.pointee.inBuf[c]
            var p = frac0
            for i in 0..<frames {
                let ip = Int(p)
                let f = Float(p - Double(ip))
                let a = src[(base + ip) & mask], b = src[(base + ip + 1) & mask]
                dst[i] = a + (b - a) * f
                p += ratio
            }
        }
    }
    pos += Double(frames) * ratio
    r.pointee.readPos = pos
    OSMemoryBarrier()
    r.pointee.readIndex = Int(pos)
}

/// Fill the render inputs with the test signal: pink-noise bursts cycling channel by channel
/// (~-20 dBFS RMS), 60 Hz tone on the LFE channel. Stereo adds a third, centred (L = R) burst.
@inline(__always)
func seGenerateTest(_ s: UnsafeMutablePointer<SERenderState>, _ t: UnsafeMutablePointer<SETestSignalState>, _ frames: Int) {
    seZeroInputs(s, frames)
    let chans = t.pointee.channels
    if chans <= 0 { return }
    let period = t.pointee.periodFrames, burst = t.pointee.burstFrames, ramp = max(t.pointee.rampFrames, 1)
    var b0 = t.pointee.b0, b1 = t.pointee.b1, b2 = t.pointee.b2, b3 = t.pointee.b3
    var b4 = t.pointee.b4, b5 = t.pointee.b5, b6 = t.pointee.b6
    var rng = t.pointee.rng
    var phase = t.pointee.phase
    let inc = t.pointee.phaseInc
    let level = t.pointee.level
    var counter = t.pointee.counter
    // Stereo: L, R, then the same noise on both channels at -3 dB each (a phantom centre).
    let lead = t.pointee.stereoLeadFrames
    let allLevel = 1 / Float(chans)   // identical noise on every channel adds up coherently in the mix
    for i in 0..<frames {
        let leadPhase = lead > 0 && counter < lead
        let burstAll = lead > 0 && counter >= lead
        let slots = (chans == 2 || leadPhase) ? 3 : chans
        let slot = counter / period
        let pos = counter - slot * period
        let ch = Int(slot % Int64(slots))
        // white noise (xorshift32) -> pink (Paul Kellet)
        rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5
        let white = Float(Int32(bitPattern: rng)) * (1.0 / 2147483648.0)
        b0 = 0.99886 * b0 + white * 0.0555179
        b1 = 0.99332 * b1 + white * 0.0750759
        b2 = 0.96900 * b2 + white * 0.1538520
        b3 = 0.86650 * b3 + white * 0.3104856
        b4 = 0.55000 * b4 + white * 0.5329522
        b5 = -0.7616 * b5 - white * 0.0168980
        let pink = (b0 + b1 + b2 + b3 + b4 + b5 + b6 + white * 0.5362) * 0.11
        b6 = white * 0.115926
        phase += inc
        if phase > 6.2831853 { phase -= 6.2831853 }
        if pos < burst {
            var env: Float = 1
            if pos < ramp { env = Float(pos) / Float(ramp) } else if burst - pos < ramp { env = Float(burst - pos) / Float(ramp) }
            // pink * 0.11 scaling has ~0.3 RMS -> scale to `level` RMS
            if burstAll {
                // All channels at once (pink on all, 60 Hz on LFE), at about the level of one channel.
                let pv = pink * (level / 0.3) * env * allLevel
                for c in 0..<chans {
                    s.pointee.inBuf[c][i] = c == t.pointee.lfeChannel ? sinf(phase) * level * 1.414 * env * allLevel : pv
                }
            } else {
                let v: Float = (!leadPhase && ch == t.pointee.lfeChannel) ? sinf(phase) * level * 1.414 : pink * (level / 0.3)
                if ch < 2 || (!leadPhase && ch < chans) {
                    s.pointee.inBuf[ch][i] = v * env
                } else {
                    s.pointee.inBuf[0][i] = v * env * 0.70710678
                    s.pointee.inBuf[1][i] = v * env * 0.70710678
                }
            }
        }
        counter += 1
    }
    t.pointee.b0 = b0; t.pointee.b1 = b1; t.pointee.b2 = b2; t.pointee.b3 = b3
    t.pointee.b4 = b4; t.pointee.b5 = b5; t.pointee.b6 = b6
    t.pointee.rng = rng; t.pointee.phase = phase; t.pointee.counter = counter
}
