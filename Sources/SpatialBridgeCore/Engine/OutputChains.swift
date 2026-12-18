import Darwin
import Foundation

// MARK: - Per-output DSP (multi-output playback)
//
// One chain per physical output:
//   source (binaural render or stereo downmix, 20 ms crossfade on style changes)
//   -> delay (whole-output + per-channel trim; fade out -> jump -> fade in, 10 ms each)
//   -> preamp + EQ biquads (Double state, 15 ms crossfade between old / new filters on any change)
//   -> gain / mute (linear ramp, 15 ms) and the global output gain
// The delay comes first: it can be 10 s long, and volume, mute and EQ must still act at once.
//
// Parameters are published by the main thread through a per-chain sequence lock: the writer makes `seq`
// odd, writes, makes it even again; the render thread copies the block only when `seq` is even and
// unchanged across the copy, otherwise it keeps its current parameters and retries on the next block.
// Neither side ever waits. Everything is preallocated; the render functions do not allocate or lock.

let seMaxEQBands = EQSettings.maxBands
/// Octave-band analyser (Dynamic EQ + live spectrum): one constant-Q band-pass per graphic EQ band.
let seAnaBands = EQSettings.graphicFrequencies.count

/// One cascade of up to `seMaxEQBands` biquads for two channels (transposed direct form II, Double).
struct SEEQBank {
    var count: Int
    var preamp: Double
    var coef: UnsafeMutablePointer<Double>   // seMaxEQBands x (b0 b1 b2 a1 a2)
    var z: UnsafeMutablePointer<Double>      // 2 channels x seMaxEQBands x (z1 z2)
    var isNeutral: Bool { count == 0 && preamp == 1 }
}

/// Parameter block written by the main thread (sequence lock), read by the render thread.
struct SEOutParams {
    var seq: Int
    var gen: Int
    var eqGen: Int
    var gain: Float          // linear, 0 when muted
    var delayL: Int          // samples
    var delayR: Int
    var style: Int32         // 0 binaural, 1 stereo
    var eqCount: Int
    var preamp: Double
    var coef: UnsafeMutablePointer<Double>   // seMaxEQBands x 5
}

struct SEOutChain {
    var params: UnsafeMutablePointer<SEOutParams>
    var seenGen: Int
    var seenEqGen: Int
    var initialized: Bool
    var bufL: UnsafeMutablePointer<Float>
    var bufR: UnsafeMutablePointer<Float>
    var tmpL: UnsafeMutablePointer<Float>
    var tmpR: UnsafeMutablePointer<Float>
    // Source selection: 0 = binaural, 1 = downmix
    var style: Int32
    var srcMix: Float
    var srcStep: Float
    // EQ: two banks, crossfade from banks[eqCur] to the other one while eqXfOn
    var banks: UnsafeMutablePointer<SEEQBank>
    var eqCur: Int
    var eqXfOn: Bool
    var eqXf: Float
    var eqXfStep: Float
    // Gain
    var gainTarget: Float
    var gainCur: Float
    var gainStep: Float
    var gainRampFrames: Float
    // Delay ring (L at ring, R at ring + cap)
    var ring: UnsafeMutablePointer<Float>
    var cap: Int
    var mask: Int
    var w: Int
    var maxDelay: Int
    var dCurL: Int, dCurR: Int, dTgtL: Int, dTgtR: Int
    var dFade: Float
    var dDir: Int32          // 0 idle, -1 fading out, +1 fading in
    var dStep: Float
    // Meters
    var msL: Float
    var msR: Float
    // Octave-band analyser of the pre-EQ signal (mono): band-pass coefficients (b0 b1 b2 a1 a2),
    // state of the two cascaded stages (z1 z2 z1' z2') and smoothed mean-square per band;
    // anaSmooth = per-frame smoothing coefficient.
    var anaCoef: UnsafeMutablePointer<Double>
    var anaZ: UnsafeMutablePointer<Double>
    var anaE: UnsafeMutablePointer<Float>
    var anaSmooth: Float
}

struct SEMultiState {
    var count: Int
    var chains: UnsafeMutablePointer<SEOutChain>
    /// Per output channel of the device (aggregate): chain index (-1 = silent) and what to write
    /// (0 = L, 1 = R, 2 = (L+R)/2 for mono devices).
    var chanChain: UnsafeMutablePointer<Int32>
    var chanKind: UnsafeMutablePointer<Int32>
    var chanCount: Int
    var dmL: UnsafeMutablePointer<Float>
    var dmR: UnsafeMutablePointer<Float>
    /// 1 when the binaural render ran in the last block.
    var binauralRendered: Int32
    // Output alignment: the programme's gain before / after the delay line (1 = audible), and the test
    // sounds being played. Targets and the probe pointer are written by the main thread.
    var hushPre: Float = 1, hushPreTarget: Float = 1
    var hushPost: Float = 1, hushPostTarget: Float = 1
    var hushStep: Float = 1.0 / 960
    var probe: UnsafeMutablePointer<SEProbeState>? = nil
}

/// Owns the multi-output real-time state. Create on the main thread, attach to the render core before IO
/// starts, then call `publish` any time (also while running).
final class SEMultiOutput {
    let state: UnsafeMutablePointer<SEMultiState>
    let uids: [String]
    let sampleRate: Double
    let maxFrames: Int
    private var lastPublished: [PublishedValues?]

    private struct PublishedValues: Equatable {
        var gain: Float, delayL: Int, delayR: Int, style: Int32
        var eqCount: Int, preamp: Double, coef: [Double]
    }

    /// `channelMap[k]` = (first output channel, channel count) of target `uids[k]` on the device;
    /// `totalChannels` = device (client) channel count.
    init(uids: [String], channelMap: [(offset: Int, count: Int)], totalChannels: Int, sampleRate: Double, maxFrames: Int) {
        self.uids = uids
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        lastPublished = Array(repeating: nil, count: uids.count)
        let n = uids.count
        let sr = sampleRate > 0 ? sampleRate : 48000
        func buffer(_ count: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: count)
            p.initialize(repeating: 0, count: count)
            return p
        }
        func dbuffer(_ count: Int) -> UnsafeMutablePointer<Double> {
            let p = UnsafeMutablePointer<Double>.allocate(capacity: count)
            p.initialize(repeating: 0, count: count)
            return p
        }
        // Delay: up to 10 000 + 50 ms at max(rate, 96 kHz), plus one block.
        let maxDelay = Int((Double(OutputTarget.maxDelayMS + OutputTarget.maxTrimMS) / 1000 * max(sr, 96000)).rounded(.up))
        var cap = 1
        while cap < maxDelay + maxFrames + 1 { cap <<= 1 }

        let chains = UnsafeMutablePointer<SEOutChain>.allocate(capacity: max(n, 1))
        for k in 0..<n {
            let params = UnsafeMutablePointer<SEOutParams>.allocate(capacity: 1)
            params.initialize(to: SEOutParams(seq: 0, gen: 0, eqGen: 0, gain: 1, delayL: 0, delayR: 0, style: 0,
                                              eqCount: 0, preamp: 1, coef: dbuffer(seMaxEQBands * 5)))
            let banks = UnsafeMutablePointer<SEEQBank>.allocate(capacity: 2)
            for b in 0..<2 {
                (banks + b).initialize(to: SEEQBank(count: 0, preamp: 1, coef: dbuffer(seMaxEQBands * 5), z: dbuffer(2 * seMaxEQBands * 2)))
            }
            // RBJ band-pass (0 dB peak), Q 1, run twice in cascade: a one-octave band (−3 dB at ±½ octave,
            // ≈ −10 dB at the neighbouring band's centre) at each graphic EQ centre.
            let anaCoef = dbuffer(seAnaBands * 5)
            for (b, f) in EQSettings.graphicFrequencies.enumerated() {
                let w0 = 2 * Double.pi * min(Double(f), sr * 0.45) / sr
                let alpha = sin(w0) / (2 * 1.0), a0 = 1 + alpha
                anaCoef[b * 5 + 0] = alpha / a0
                anaCoef[b * 5 + 1] = 0
                anaCoef[b * 5 + 2] = -alpha / a0
                anaCoef[b * 5 + 3] = -2 * cos(w0) / a0
                anaCoef[b * 5 + 4] = (1 - alpha) / a0
            }
            (chains + k).initialize(to: SEOutChain(
                params: params, seenGen: 0, seenEqGen: 0, initialized: false,
                bufL: buffer(maxFrames), bufR: buffer(maxFrames), tmpL: buffer(maxFrames), tmpR: buffer(maxFrames),
                style: 0, srcMix: 0, srcStep: Float(1 / (0.020 * sr)),
                banks: banks, eqCur: 0, eqXfOn: false, eqXf: 0, eqXfStep: Float(1 / (0.015 * sr)),
                gainTarget: 1, gainCur: 1, gainStep: 0, gainRampFrames: Float(0.015 * sr),
                ring: calloc(2 * cap, MemoryLayout<Float>.stride)!.assumingMemoryBound(to: Float.self), cap: cap, mask: cap - 1, w: 0, maxDelay: maxDelay,
                dCurL: 0, dCurR: 0, dTgtL: 0, dTgtR: 0, dFade: 1, dDir: 0, dStep: Float(1 / (0.010 * sr)),
                msL: 0, msR: 0,
                anaCoef: anaCoef, anaZ: dbuffer(seAnaBands * 4), anaE: buffer(seAnaBands), anaSmooth: Float(1 / (0.25 * sr))))
        }
        let total = max(totalChannels, 1)
        let chanChain = UnsafeMutablePointer<Int32>.allocate(capacity: total)
        chanChain.initialize(repeating: -1, count: total)
        let chanKind = UnsafeMutablePointer<Int32>.allocate(capacity: total)
        chanKind.initialize(repeating: 0, count: total)
        for (k, m) in channelMap.enumerated() where k < n && m.count > 0 {
            if m.count == 1 {
                if m.offset < total { chanChain[m.offset] = Int32(k); chanKind[m.offset] = 2 }
            } else {
                for c in 0..<2 where m.offset + c < total { chanChain[m.offset + c] = Int32(k); chanKind[m.offset + c] = Int32(c) }
            }
        }
        state = UnsafeMutablePointer<SEMultiState>.allocate(capacity: 1)
        state.initialize(to: SEMultiState(count: n, chains: chains, chanChain: chanChain, chanKind: chanKind, chanCount: total,
                                          dmL: buffer(maxFrames), dmR: buffer(maxFrames), binauralRendered: 0,
                                          hushStep: Float(1 / (0.020 * sr))))
    }

    /// Publish the parameters of every target (matched by device UID; unknown UIDs are ignored).
    func publish(_ targets: [OutputTarget]) {
        for t in targets {
            guard let k = uids.firstIndex(of: t.deviceUID) else { continue }
            publish(t, at: k)
        }
    }

    private func publish(_ t: OutputTarget, at k: Int) {
        let sr = sampleRate > 0 ? sampleRate : 48000
        let chain = state.pointee.chains + k
        let maxDelay = chain.pointee.maxDelay
        func samples(_ ms: Float) -> Int { min(max(Int((Double(ms) * sr / 1000).rounded()), 0), maxDelay) }
        let delay = min(max(t.delayMS, 0), OutputTarget.maxDelayMS)
        let gainDB = min(max(t.gainDB, -60), 12)
        var v = PublishedValues(gain: t.muted ? 0 : powf(10, gainDB / 20),
                                delayL: samples(delay + min(max(t.leftTrimMS, 0), OutputTarget.maxTrimMS)),
                                delayR: samples(delay + min(max(t.rightTrimMS, 0), OutputTarget.maxTrimMS)),
                                style: t.style == .stereo ? 1 : 0, eqCount: 0, preamp: 1, coef: [])
        if !t.eq.isNeutral {
            v.preamp = pow(10, Double(t.eq.preampDB) / 20)
            for band in t.eq.bands.prefix(seMaxEQBands) where !band.isNeutral {
                let c = band.coefficients(sampleRate: sr)
                v.coef += [c.b0, c.b1, c.b2, c.a1, c.a2]
                v.eqCount += 1
            }
        }
        let last = lastPublished[k]
        if last == v { return }
        let eqChanged = last == nil || last!.eqCount != v.eqCount || last!.preamp != v.preamp || last!.coef != v.coef
        lastPublished[k] = v

        let p = chain.pointee.params
        p.pointee.seq += 1                 // odd: writing
        OSMemoryBarrier()
        p.pointee.gain = v.gain
        p.pointee.delayL = v.delayL
        p.pointee.delayR = v.delayR
        p.pointee.style = v.style
        if eqChanged {
            p.pointee.eqCount = v.eqCount
            p.pointee.preamp = v.preamp
            for i in 0..<v.coef.count { p.pointee.coef[i] = v.coef[i] }
            p.pointee.eqGen += 1
        }
        p.pointee.gen += 1
        OSMemoryBarrier()
        p.pointee.seq += 1                 // even: stable
    }

    /// L/R RMS (linear) of output `k`.
    func levels(_ k: Int) -> [Float] {
        let c = state.pointee.chains[k]
        return [sqrtf(max(c.msL, 0)), sqrtf(max(c.msR, 0))]
    }

    /// Smoothed mean-square level (linear) per octave band of output `k`, measured before its EQ.
    func bandEnergies(_ k: Int) -> [Float] {
        let e = state.pointee.chains[k].anaE
        return (0..<seAnaBands).map { max(e[$0], 0) }
    }

    // MARK: Alignment sounds

    private var probes: [UnsafeMutablePointer<SEProbeState>] = []

    /// Fade the programme out / in before and after the delay lines.
    func setHush(pre: Bool, post: Bool) {
        state.pointee.hushPreTarget = pre ? 0 : 1
        state.pointee.hushPostTarget = post ? 0 : 1
    }

    /// Play `plan` from the next block on (replaces a running one).
    func startProbe(_ plan: SEProbePlan) {
        stopProbe()
        // The render thread may still be inside the previous block with the newest old probe: free only older ones.
        while probes.count > 1 { seFreeProbe(probes.removeFirst()) }
        let p = seMakeProbe(plan)
        probes.append(p)
        OSMemoryBarrier()
        state.pointee.probe = p
    }

    func stopProbe() {
        state.pointee.probe = nil
        OSMemoryBarrier()
    }

    /// Host time at which frame 0 of the running probe is due at the device (0 = not started yet).
    var probeStartHostTime: UInt64 { state.pointee.probe?.pointee.startHost ?? 0 }

    deinit {
        probes.forEach(seFreeProbe)
        let s = state.pointee
        for k in 0..<s.count {
            let c = s.chains[k]
            c.params.pointee.coef.deallocate(); c.params.deallocate()
            for b in 0..<2 { c.banks[b].coef.deallocate(); c.banks[b].z.deallocate() }
            c.banks.deallocate()
            c.bufL.deallocate(); c.bufR.deallocate(); c.tmpL.deallocate(); c.tmpR.deallocate()
            free(c.ring)
            c.anaCoef.deallocate(); c.anaZ.deallocate(); c.anaE.deallocate()
        }
        s.chains.deallocate()
        s.chanChain.deallocate(); s.chanKind.deallocate()
        s.dmL.deallocate(); s.dmR.deallocate()
        state.deallocate()
    }
}

// MARK: - Real-time functions

/// Take a newly published parameter block if one is available (never waits).
@inline(__always)
func seChainPull(_ c: UnsafeMutablePointer<SEOutChain>) {
    let p = c.pointee.params
    let s1 = p.pointee.seq
    OSMemoryBarrier()
    if s1 & 1 != 0 || p.pointee.gen == c.pointee.seenGen { return }
    let eqGen = p.pointee.eqGen
    let eqChanged = eqGen != c.pointee.seenEqGen
    // An EQ change waits until the running crossfade has finished.
    if eqChanged && c.pointee.eqXfOn { return }
    let gain = p.pointee.gain, dl = p.pointee.delayL, dr = p.pointee.delayR, style = p.pointee.style, gen = p.pointee.gen
    let first = !c.pointee.initialized
    let cur = c.pointee.eqCur
    // Load new EQ coefficients into the idle bank (or the current bank on the very first block).
    let target = first ? cur : 1 - cur
    let nb = c.pointee.banks + target
    var eqCount = 0, preamp = 1.0
    if eqChanged {
        eqCount = min(max(p.pointee.eqCount, 0), seMaxEQBands)
        preamp = p.pointee.preamp
        let src = p.pointee.coef, dst = nb.pointee.coef
        for i in 0..<(eqCount * 5) { dst[i] = src[i] }
    }
    OSMemoryBarrier()
    if p.pointee.seq != s1 { return }      // torn read: keep the old parameters, retry next block
    c.pointee.seenGen = gen
    c.pointee.style = style
    if first {
        c.pointee.initialized = true
        c.pointee.gainCur = gain
        c.pointee.gainTarget = gain
        c.pointee.gainStep = 0
        c.pointee.dCurL = dl; c.pointee.dCurR = dr
        c.pointee.dTgtL = dl; c.pointee.dTgtR = dr
        c.pointee.dFade = 1; c.pointee.dDir = 0
        c.pointee.srcMix = style == 1 ? 1 : 0
        if eqChanged {
            nb.pointee.count = eqCount
            nb.pointee.preamp = preamp
            nb.pointee.z.update(repeating: 0, count: 2 * seMaxEQBands * 2)
            c.pointee.seenEqGen = eqGen
        }
        return
    }
    if gain != c.pointee.gainTarget {
        c.pointee.gainTarget = gain
        c.pointee.gainStep = abs(gain - c.pointee.gainCur) / max(c.pointee.gainRampFrames, 1)
    }
    c.pointee.dTgtL = dl
    c.pointee.dTgtR = dr
    if eqChanged {
        let ob = c.pointee.banks + cur
        nb.pointee.count = eqCount
        nb.pointee.preamp = preamp
        // Start the new filters from the old ones' state (bands correspond in a graphic EQ), so the
        // crossfade hides only a small transient; a fresh (or previously bypassed) cascade starts at zero.
        let z = nb.pointee.z
        z.update(repeating: 0, count: 2 * seMaxEQBands * 2)
        if !ob.pointee.isNeutral {
            let n = min(ob.pointee.count, eqCount)
            for ch in 0..<2 {
                for b in 0..<n {
                    z[(ch * seMaxEQBands + b) * 2] = ob.pointee.z[(ch * seMaxEQBands + b) * 2]
                    z[(ch * seMaxEQBands + b) * 2 + 1] = ob.pointee.z[(ch * seMaxEQBands + b) * 2 + 1]
                }
            }
        }
        c.pointee.eqXfOn = true
        c.pointee.eqXf = 0
        c.pointee.seenEqGen = eqGen
    }
}

@inline(__always)
func seEQProcess(_ bank: UnsafeMutablePointer<SEEQBank>, _ ch: Int, _ x: UnsafeMutablePointer<Float>, _ frames: Int) {
    let n = bank.pointee.count
    let pre = bank.pointee.preamp
    let coef = bank.pointee.coef
    let z = bank.pointee.z + ch * seMaxEQBands * 2
    if n == 0 {
        if pre != 1 { let g = Float(pre); for i in 0..<frames { x[i] *= g } }
        return
    }
    for i in 0..<frames {
        var v = Double(x[i]) * pre
        for b in 0..<n {
            let cb = coef + b * 5
            let zb = z + b * 2
            let y = cb[0] * v + zb[0]
            zb[0] = cb[1] * v - cb[3] * y + zb[1]
            zb[1] = cb[2] * v - cb[4] * y
            v = y
        }
        x[i] = Float(v)
    }
    // Flush denormals / decay to exact zero in silence.
    for k in 0..<(n * 2) where abs(z[k]) < 1e-30 { z[k] = 0 }
}

@inline(__always)
func seAnalyze(_ c: UnsafeMutablePointer<SEOutChain>, _ L: UnsafeMutablePointer<Float>, _ R: UnsafeMutablePointer<Float>, _ frames: Int) {
    guard frames > 0 else { return }
    let ac = c.pointee.anaCoef, az = c.pointee.anaZ, ae = c.pointee.anaE
    let k = min(Float(frames) * c.pointee.anaSmooth, 1)
    for b in 0..<seAnaBands {
        let cb = ac + b * 5, zb = az + b * 4
        let b0 = cb[0], b2 = cb[2], a1 = cb[3], a2 = cb[4]
        var z1 = zb[0], z2 = zb[1], w1 = zb[2], w2 = zb[3], acc = 0.0
        for i in 0..<frames {
            let x = Double(L[i] + R[i]) * 0.5
            let y = b0 * x + z1          // stage 1 (b1 = 0)
            z1 = -a1 * y + z2
            z2 = b2 * x - a2 * y
            let v = b0 * y + w1          // stage 2
            w1 = -a1 * v + w2
            w2 = b2 * y - a2 * v
            acc += v * v
        }
        zb[0] = abs(z1) < 1e-30 ? 0 : z1
        zb[1] = abs(z2) < 1e-30 ? 0 : z2
        zb[2] = abs(w1) < 1e-30 ? 0 : w1
        zb[3] = abs(w2) < 1e-30 ? 0 : w2
        ae[b] += k * (Float(acc / Double(frames)) - ae[b])
    }
}

/// Run one output chain for `frames` frames. `binL/binR` = binaural render, `dmL/dmR` = downmix
/// (only the ones the chain needs this block are valid); `binAvailable` = spatial rendering is on.
/// `g0`/`dg` = global output gain at the block start and its increment per frame.
@inline(__always)
func seChainProcess(_ m: UnsafeMutablePointer<SEMultiState>, _ index: Int, _ frames: Int, binL: UnsafeMutablePointer<Float>, binR: UnsafeMutablePointer<Float>,
                    dmL: UnsafeMutablePointer<Float>, dmR: UnsafeMutablePointer<Float>, binAvailable: Bool, g0: Float, dg: Float, meterCoef: Float) {
    let c = m.pointee.chains + index
    let L = c.pointee.bufL, R = c.pointee.bufR

    // 1. Source
    let tgt: Float = (c.pointee.style == 1 || !binAvailable) ? 1 : 0
    var mix = c.pointee.srcMix
    if mix == tgt {
        if tgt == 0 { L.update(from: binL, count: frames); R.update(from: binR, count: frames) }
        else { L.update(from: dmL, count: frames); R.update(from: dmR, count: frames) }
    } else {
        let step = c.pointee.srcStep
        for i in 0..<frames {
            if mix < tgt { mix = min(mix + step, tgt) } else if mix > tgt { mix = max(mix - step, tgt) }
            L[i] = binL[i] + (dmL[i] - binL[i]) * mix
            R[i] = binR[i] + (dmR[i] - binR[i]) * mix
        }
        c.pointee.srcMix = mix
    }

    // 1b. Alignment: fade the programme out and play the test sound through the delay
    seRamp(L, R, frames, from: m.pointee.hushPre, to: m.pointee.hushPreTarget, step: m.pointee.hushStep)
    if let p = m.pointee.probe, p.pointee.throughDelay { seProbeMix(p, index, L, R, frames, gain: 1) }

    // 2. Delay (the ring is always written so a later delay change reads real history)
    let ring = c.pointee.ring, cap = c.pointee.cap, mask = c.pointee.mask
    var w = c.pointee.w
    if c.pointee.dDir == 0 && (c.pointee.dTgtL != c.pointee.dCurL || c.pointee.dTgtR != c.pointee.dCurR) { c.pointee.dDir = -1 }
    if c.pointee.dDir == 1 && (c.pointee.dTgtL != c.pointee.dCurL || c.pointee.dTgtR != c.pointee.dCurR) { c.pointee.dDir = -1 }
    if c.pointee.dDir == 0 && c.pointee.dCurL == 0 && c.pointee.dCurR == 0 {
        for i in 0..<frames {
            ring[(w + i) & mask] = L[i]
            ring[cap + ((w + i) & mask)] = R[i]
        }
        w += frames
    } else {
        var dl = c.pointee.dCurL, dr = c.pointee.dCurR
        var fade = c.pointee.dFade, dir = c.pointee.dDir
        let step = c.pointee.dStep
        for i in 0..<frames {
            let wi = w & mask
            ring[wi] = L[i]
            ring[cap + wi] = R[i]
            if dir < 0 {
                fade -= step
                if fade <= 0 {
                    fade = 0; dir = 1
                    dl = c.pointee.dTgtL; dr = c.pointee.dTgtR
                }
            } else if dir > 0 {
                fade += step
                if fade >= 1 { fade = 1; dir = 0 }
            }
            let yl = ring[(w - dl) & mask], yr = ring[cap + ((w - dr) & mask)]
            L[i] = fade == 1 ? yl : yl * fade
            R[i] = fade == 1 ? yr : yr * fade
            w += 1
        }
        c.pointee.dCurL = dl; c.pointee.dCurR = dr
        c.pointee.dFade = fade; c.pointee.dDir = dir
    }
    c.pointee.w = w & mask

    // 3. Octave-band analysis of the pre-EQ signal (feeds the Dynamic EQ and the live spectrum)
    seAnalyze(c, L, R, frames)

    // 4. Preamp + EQ
    let cur = c.pointee.banks + c.pointee.eqCur
    if c.pointee.eqXfOn {
        let nb = c.pointee.banks + (1 - c.pointee.eqCur)
        let TL = c.pointee.tmpL, TR = c.pointee.tmpR
        TL.update(from: L, count: frames); TR.update(from: R, count: frames)
        if !cur.pointee.isNeutral { seEQProcess(cur, 0, L, frames); seEQProcess(cur, 1, R, frames) }
        if !nb.pointee.isNeutral { seEQProcess(nb, 0, TL, frames); seEQProcess(nb, 1, TR, frames) }
        var x = c.pointee.eqXf
        let step = c.pointee.eqXfStep
        for i in 0..<frames {
            x = min(x + step, 1)
            L[i] += (TL[i] - L[i]) * x
            R[i] += (TR[i] - R[i]) * x
        }
        c.pointee.eqXf = x
        if x >= 1 {
            c.pointee.eqCur = 1 - c.pointee.eqCur
            c.pointee.eqXfOn = false
        }
    } else if !cur.pointee.isNeutral {
        seEQProcess(cur, 0, L, frames)
        seEQProcess(cur, 1, R, frames)
    }

    // 5. Gain / mute, then the global output gain
    var g = c.pointee.gainCur
    let gt = c.pointee.gainTarget
    if g == gt {
        if g != 1 { for i in 0..<frames { L[i] *= g; R[i] *= g } }
    } else {
        let step = max(c.pointee.gainStep, 1e-6)
        for i in 0..<frames {
            if g < gt { g = min(g + step, gt) } else if g > gt { g = max(g - step, gt) }
            L[i] *= g; R[i] *= g
        }
        c.pointee.gainCur = g
    }
    if g0 != 1 || dg != 0 {
        var gg = g0
        for i in 0..<frames { gg += dg; L[i] *= gg; R[i] *= gg }
    }
    seRamp(L, R, frames, from: m.pointee.hushPost, to: m.pointee.hushPostTarget, step: m.pointee.hushStep)
    if let p = m.pointee.probe, !p.pointee.throughDelay {
        // Follows the output's volume down to -20 dB, so a turned-down output isn't suddenly loud.
        seProbeMix(p, index, L, R, frames, gain: max(min(gt * g0, 1), 0.1))
    }


    // 6. Meters
    var sl: Float = 0, sr: Float = 0
    for i in 0..<frames { sl += L[i] * L[i]; sr += R[i] * R[i] }
    let coef = min(Float(frames) * meterCoef, 1)
    c.pointee.msL += coef * (sl / Float(frames) - c.pointee.msL)
    c.pointee.msR += coef * (sr / Float(frames) - c.pointee.msR)
}

/// Linear fade of a stereo block from gain `g0` towards `target` (no-op at unity).
@inline(__always)
func seRamp(_ L: UnsafeMutablePointer<Float>, _ R: UnsafeMutablePointer<Float>, _ frames: Int, from g0: Float, to target: Float, step: Float) {
    if g0 == 1 && target == 1 { return }
    var g = g0
    for i in 0..<frames {
        if g < target { g = min(g + step, target) } else if g > target { g = max(g - step, target) }
        L[i] *= g; R[i] *= g
    }
}

/// Once per block, after every chain ran: advance the alignment fades and the probe clock.
@inline(__always)
func seAdvanceAlignment(_ m: UnsafeMutablePointer<SEMultiState>, _ probe: UnsafeMutablePointer<SEProbeState>?, _ frames: Int) {
    let d = m.pointee.hushStep * Float(frames)
    func next(_ g: Float, _ t: Float) -> Float { g < t ? min(g + d, t) : max(g - d, t) }
    m.pointee.hushPre = next(m.pointee.hushPre, m.pointee.hushPreTarget)
    m.pointee.hushPost = next(m.pointee.hushPost, m.pointee.hushPostTarget)
    if let probe { probe.pointee.frame += frames }
}
