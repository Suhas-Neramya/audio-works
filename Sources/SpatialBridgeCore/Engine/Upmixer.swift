import Darwin
import Foundation

// MARK: - Stereo -> 9.1.6 upmixer (StereoStyle.upmix916)
//
// Time-domain, block-adaptive upmix of a 2-channel source onto the 16 virtual 9.1.6 speakers
// (L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr). This is NOT Dolby Atmos: it only spreads
// stereo content around the listener.
//
//  - Centre: per block, the smoothed centre fraction 2*E[LR] / (E[LL] + E[RR]) (= correlation x balance)
//    decides how much of the mid signal goes to C (power-preserving), the rest stays in L/R.
//  - Front: L/R residual direct, a little of it to Lw/Rw for width.
//  - Ambience: side signal (L-R) plus some residual, through a different delay (5-25 ms) and two short
//    Schroeder allpasses per channel, to Ls/Rs/Rls/Rrs (-6/-7 dB) and, high-passed at 200 Hz, to the
//    six heights (-9/-10.5 dB).
//  - LFE: mono sum low-passed at 100 Hz.
//
// Everything is allocated up front; `seUpmix` does no allocation, locking or ARC.

/// RBJ biquad (transposed direct form II), coefficients normalized by a0.
struct SEBiquad {
    var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    var z1: Float = 0, z2: Float = 0

    static func lowpass(_ f: Double, _ sr: Double, q: Double = 0.70710678) -> SEBiquad { make(f, sr, q, high: false) }
    static func highpass(_ f: Double, _ sr: Double, q: Double = 0.70710678) -> SEBiquad { make(f, sr, q, high: true) }

    private static func make(_ f: Double, _ sr: Double, _ q: Double, high: Bool) -> SEBiquad {
        let w = 2 * Double.pi * f / sr
        let c = cos(w), alpha = sin(w) / (2 * q)
        let a0 = 1 + alpha
        var b = SEBiquad()
        if high {
            b.b0 = Float((1 + c) / 2 / a0); b.b1 = Float(-(1 + c) / a0); b.b2 = b.b0
        } else {
            b.b0 = Float((1 - c) / 2 / a0); b.b1 = Float((1 - c) / a0); b.b2 = b.b0
        }
        b.a1 = Float(-2 * c / a0); b.a2 = Float((1 - alpha) / a0)
        return b
    }

    @inline(__always)
    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }
}

/// Real-time upmixer state (reached through a raw pointer from the IO thread).
/// 10^((-10 - dolbyLFEGainDB) / 20) = 10^(-17/20): the upmix LFE level was tuned with the LFE bus at -10 dB.
/// A literal (not computed) so the real-time thread never runs a lazy global initializer.
let seUpmixLFECompensation: Float = 0.14125375

struct SEUpmixState {
    static let outputs = 16
    static let ambience = 10

    var maxFrames: Int
    var out: UnsafeMutablePointer<UnsafeMutablePointer<Float>>   // 16 x maxFrames
    var ms: UnsafeMutablePointer<Float>                          // 16 meters (mean square)

    // Centre extraction
    var eLL: Float, eRR: Float, eLR: Float                       // smoothed block energies
    var k: Float                                                 // current centre amount (0...kMax)
    var smoothSeconds: Float
    var sampleRate: Float

    // Ambience source delay lines: 4 sources (aL, aR, aL high-passed, aR high-passed), channel-major.
    var dl: UnsafeMutablePointer<Float>
    var dlCap: Int, dlMask: Int, dlPos: Int

    // Per ambience channel (10): output index, source (0...3), tap delay, gain, two allpasses.
    var ambOut: UnsafeMutablePointer<Int>
    var ambSrc: UnsafeMutablePointer<Int>
    var ambDelay: UnsafeMutablePointer<Int>
    var ambGain: UnsafeMutablePointer<Float>
    var apBuf: UnsafeMutablePointer<Float>                       // 20 x apCap
    var apLen: UnsafeMutablePointer<Int>                         // 20
    var apPos: UnsafeMutablePointer<Int>                         // 20
    var apCap: Int

    var hpL: SEBiquad, hpR: SEBiquad, lpLFE: SEBiquad
    /// Ambience low-pass (7 kHz): keeps transients (hi-hats, consonants) in the direct front image
    /// instead of smearing them into ten delayed copies.
    var lpAL: SEBiquad, lpAR: SEBiquad
    var trim: Float                                              // loudness match vs virtualSpeakers
}

/// Owns the upmixer's memory.
final class SEUpmixer {
    let state: UnsafeMutablePointer<SEUpmixState>

    // Ambience routing: (output channel, source, delay ms, allpass 1 ms, allpass 2 ms, gain)
    // Sources: 0 = left ambience, 1 = right ambience, 2 = left high-passed, 3 = right high-passed.
    private static let routing: [(Int, Int, Double, Double, Double, Float)] = [
        (4, 0, 7.3, 1.7, 4.1, 0.50),     // Ls   -6 dB
        (5, 1, 8.9, 2.3, 3.7, 0.50),     // Rs
        (6, 0, 13.1, 1.3, 5.3, 0.45),    // Rls  -7 dB
        (7, 1, 15.7, 2.9, 4.7, 0.45),    // Rrs
        (10, 2, 5.3, 1.1, 3.1, 0.355),   // Vhl  -9 dB, high-passed
        (11, 3, 6.1, 1.9, 2.7, 0.355),   // Vhr
        (12, 2, 11.3, 2.6, 4.4, 0.30),   // Ltm  -10.5 dB
        (13, 3, 12.7, 1.5, 5.9, 0.30),   // Rtm
        (14, 2, 19.1, 2.1, 3.3, 0.30),   // Ltr
        (15, 3, 23.3, 1.4, 6.3, 0.30),   // Rtr
    ]

    init(sampleRate: Double, maxFrames: Int) {
        let sr = sampleRate > 0 ? sampleRate : 48000
        let out = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: SEUpmixState.outputs)
        for c in 0..<SEUpmixState.outputs {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            p.initialize(repeating: 0, count: maxFrames)
            out[c] = p
        }
        let ms = UnsafeMutablePointer<Float>.allocate(capacity: SEUpmixState.outputs)
        ms.initialize(repeating: 0, count: SEUpmixState.outputs)

        // A whole block is written before the taps are read, so the line must hold a block plus the longest tap.
        let maxDelay = Int(ceil(0.030 * sr)) + maxFrames + 2
        var cap = 1
        while cap < maxDelay { cap <<= 1 }
        let dl = UnsafeMutablePointer<Float>.allocate(capacity: 4 * cap)
        dl.initialize(repeating: 0, count: 4 * cap)

        let n = SEUpmixState.ambience
        let ambOut = UnsafeMutablePointer<Int>.allocate(capacity: n)
        let ambSrc = UnsafeMutablePointer<Int>.allocate(capacity: n)
        let ambDelay = UnsafeMutablePointer<Int>.allocate(capacity: n)
        let ambGain = UnsafeMutablePointer<Float>.allocate(capacity: n)
        let apCap = Int(ceil(0.008 * sr)) + 1
        let apBuf = UnsafeMutablePointer<Float>.allocate(capacity: 2 * n * apCap)
        apBuf.initialize(repeating: 0, count: 2 * n * apCap)
        let apLen = UnsafeMutablePointer<Int>.allocate(capacity: 2 * n)
        let apPos = UnsafeMutablePointer<Int>.allocate(capacity: 2 * n)
        for (i, r) in Self.routing.enumerated() {
            ambOut[i] = r.0
            ambSrc[i] = r.1
            ambDelay[i] = min(max(Int(r.2 / 1000 * sr), 1), cap - 1)
            apLen[2 * i] = min(max(Int(r.3 / 1000 * sr), 1), apCap)
            apLen[2 * i + 1] = min(max(Int(r.4 / 1000 * sr), 1), apCap)
            apPos[2 * i] = 0
            apPos[2 * i + 1] = 0
            ambGain[i] = r.5
        }

        state = UnsafeMutablePointer<SEUpmixState>.allocate(capacity: 1)
        state.initialize(to: SEUpmixState(
            maxFrames: maxFrames, out: out, ms: ms, eLL: 0, eRR: 0, eLR: 0, k: 0, smoothSeconds: 0.08,
            sampleRate: Float(sr), dl: dl, dlCap: cap, dlMask: cap - 1, dlPos: 0,
            ambOut: ambOut, ambSrc: ambSrc, ambDelay: ambDelay, ambGain: ambGain,
            apBuf: apBuf, apLen: apLen, apPos: apPos, apCap: apCap,
            hpL: .highpass(200, sr), hpR: .highpass(200, sr), lpLFE: .lowpass(100, sr),
            lpAL: .lowpass(7000, sr), lpAR: .lowpass(7000, sr), trim: 0.75))
    }

    var levels: [Float] { (0..<SEUpmixState.outputs).map { sqrtf(max(state.pointee.ms[$0], 0)) } }

    deinit {
        let s = state.pointee
        for c in 0..<SEUpmixState.outputs { s.out[c].deallocate() }
        s.out.deallocate(); s.ms.deallocate(); s.dl.deallocate()
        s.ambOut.deallocate(); s.ambSrc.deallocate(); s.ambDelay.deallocate(); s.ambGain.deallocate()
        s.apBuf.deallocate(); s.apLen.deallocate(); s.apPos.deallocate()
        state.deallocate()
    }
}

/// Upmix `frames` frames of `inL`/`inR` into the 16 output buffers and update their meters.
@inline(__always)
func seUpmix(_ u: UnsafeMutablePointer<SEUpmixState>, _ inL: UnsafeMutablePointer<Float>, _ inR: UnsafeMutablePointer<Float>,
             _ framesIn: Int, meterCoef: Float) {
    let frames = min(framesIn, u.pointee.maxFrames)
    if frames <= 0 { return }
    let out = u.pointee.out
    let oL = out[0], oR = out[1], oC = out[2], oLFE = out[3], oLw = out[8], oRw = out[9]

    // 1. Block energies -> smoothed centre fraction.
    var bLL: Float = 0, bRR: Float = 0, bLR: Float = 0
    for i in 0..<frames { let l = inL[i], r = inR[i]; bLL += l * l; bRR += r * r; bLR += l * r }
    let a = 1 - expf(-Float(frames) / (u.pointee.smoothSeconds * u.pointee.sampleRate))
    u.pointee.eLL += a * (bLL - u.pointee.eLL)
    u.pointee.eRR += a * (bRR - u.pointee.eRR)
    u.pointee.eLR += a * (bLR - u.pointee.eLR)
    let kMax: Float = 0.5    // keep a phantom centre in L/R so the image does not collapse
    let denom = u.pointee.eLL + u.pointee.eRR
    var frac: Float = denom > 1e-12 ? 2 * u.pointee.eLR / denom : 0
    frac = min(max((frac - 0.1) / 0.9, 0), 1)
    let kTarget = kMax * frac
    let k0 = u.pointee.k
    let kStep = (kTarget - k0) / Float(frames)
    u.pointee.k = kTarget

    // 2. Per sample: centre / front / wides / LFE, and write the ambience sources into the delay lines.
    let trim = u.pointee.trim
    // Wides are a coherent copy of the fronts 30 degrees further out: keep them small, or the two HRTF
    // paths comb-filter the highs.
    let wide: Float = 0.15
    let front: Float = 0.98868599  // sqrt(1 - wide^2)
    // The LFE bus now plays at the Dolby level (+7 dB instead of the earlier -10 dB); scale the
    // synthesized LFE down by the difference so upmixed stereo keeps exactly the bass it had.
    let lfeGain: Float = 0.7 * seUpmixLFECompensation
    let dl = u.pointee.dl, cap = u.pointee.dlCap, mask = u.pointee.dlMask
    var pos = u.pointee.dlPos
    var hpL = u.pointee.hpL, hpR = u.pointee.hpR, lp = u.pointee.lpLFE
    var lpAL = u.pointee.lpAL, lpAR = u.pointee.lpAR
    let start = pos
    var k = k0
    for i in 0..<frames {
        k += kStep
        let l = inL[i], r = inR[i]
        let m = 0.5 * (l + r)
        let side = 0.5 * (l - r)
        // Power-preserving centre: correlated L = R = x gives 2(1-k)^2 x^2 + cg^2 x^2 = 2 x^2.
        let cg = sqrtf(max(2 - 2 * (1 - k) * (1 - k), 0))
        let lr = l - k * m, rr = r - k * m
        oC[i] = cg * m * trim
        oL[i] = front * lr * trim
        oR[i] = front * rr * trim
        oLw[i] = wide * lr * trim
        oRw[i] = wide * rr * trim
        oLFE[i] = lp.process(m) * lfeGain * trim
        // Ambience = the L-R difference only (no direct signal leaked into the delayed copies), -3 dB
        // below the earlier level and low-passed, so detail stays in the direct image.
        let aL = lpAL.process(0.5 * side)
        let aR = lpAR.process(-0.5 * side)
        dl[pos] = aL
        dl[cap + pos] = aR
        dl[2 * cap + pos] = hpL.process(aL)
        dl[3 * cap + pos] = hpR.process(aR)
        pos = (pos + 1) & mask
    }
    u.pointee.dlPos = pos
    u.pointee.hpL = hpL; u.pointee.hpR = hpR; u.pointee.lpLFE = lp
    u.pointee.lpAL = lpAL; u.pointee.lpAR = lpAR

    // 3. Ambience channels: delayed tap -> allpass -> allpass -> gain.
    let g: Float = 0.5
    let apCap = u.pointee.apCap
    for c in 0..<SEUpmixState.ambience {
        let o = out[u.pointee.ambOut[c]]
        let src = dl + u.pointee.ambSrc[c] * cap
        let d = u.pointee.ambDelay[c]
        let gain = u.pointee.ambGain[c] * trim
        let b1 = u.pointee.apBuf + (2 * c) * apCap, b2 = u.pointee.apBuf + (2 * c + 1) * apCap
        let n1 = u.pointee.apLen[2 * c], n2 = u.pointee.apLen[2 * c + 1]
        var p1 = u.pointee.apPos[2 * c], p2 = u.pointee.apPos[2 * c + 1]
        var rp = (start - d) & mask
        for i in 0..<frames {
            let x = src[rp]
            rp = (rp + 1) & mask
            let d1 = b1[p1]; let y1 = d1 - g * x; b1[p1] = x + g * y1
            p1 += 1; if p1 >= n1 { p1 = 0 }
            let d2 = b2[p2]; let y2 = d2 - g * y1; b2[p2] = y1 + g * y2
            p2 += 1; if p2 >= n2 { p2 = 0 }
            o[i] = y2 * gain
        }
        u.pointee.apPos[2 * c] = p1
        u.pointee.apPos[2 * c + 1] = p2
    }

    // 4. Meters.
    let coef = min(Float(frames) * meterCoef, 1)
    for c in 0..<SEUpmixState.outputs {
        let p = out[c]
        var sum: Float = 0
        for i in 0..<frames { sum += p[i] * p[i] }
        u.pointee.ms[c] += coef * (sum / Float(frames) - u.pointee.ms[c])
    }
}
