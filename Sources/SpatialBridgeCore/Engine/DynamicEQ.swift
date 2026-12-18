import Foundation

// MARK: - Dynamic EQ
//
// The "Dynamic" preset: an EQ that keeps re-shaping itself to the music that is playing.
//
// 1. Analysis (render thread, OutputChains): the chain's signal *before* its EQ is split into the ten
//    octave bands of the graphic EQ (two cascaded band-passes, Q 1) and each band's mean-square level
//    is smoothed (~250 ms). Measuring before the EQ keeps the loop open: the correction never reacts to
//    itself, so it cannot oscillate.
// 2. Control (engine tick, 10 Hz, main thread): `DynamicEQ.step` compares the music's octave-band
//    balance with a reference balance and computes gentle per-band gains:
//    - Tonal balance: half of the deviation is corrected (bass-heavy tracks are leaned out, dull ones
//      opened up), at most −5…+4 dB per band. Bands the music barely uses (no sub-bass in an acoustic
//      track, nothing above 16 kHz in a lossy file) are never boosted into noise.
//    - Loudness compensation: quiet passages get extra bass and air (the ear loses both at low
//      level; ISO 226 equal-loudness), fading out as the music gets loud.
//    - Smoothing: gains glide with a 1.5 s time constant when rising and 0.6 s when falling (fast to
//      tame a harsh or boomy section, slow to add), so there is no audible pumping.
//    - Silence freezes the gains (nothing to measure).
// 3. The gains go out as an ordinary 10-band EQ (crossfaded by the chain) with automatic headroom.

public enum DynamicEQ {
    public static let presetName = "Dynamic"
    public static let bandCount = EQSettings.graphicFrequencies.count

    /// Reference octave-band balance (dB, relative), roughly the long-term average spectrum of
    /// well-balanced commercial mixes: flat 62–125 Hz, sloping gently down to 8 kHz, steeper above.
    public static let reference: [Float] = [-3, 0, 0, -1, -3, -5, -7, -9, -11.5, -17]

    /// Equal-loudness lift (dB) applied in full at very quiet passages.
    static let loudnessLift: [Float] = [3.5, 3, 2, 0.5, 0, 0, 0, 0.5, 1.5, 2.5]

    public struct State: Sendable, Equatable {
        public var gains: [Float] = Array(repeating: 0, count: DynamicEQ.bandCount)
        /// Music level (dBFS RMS) seen by the analyser.
        public var levelDB: Float = -120
        /// Current share of the loudness lift (0…1).
        public var loudness: Float = 0
        /// False while silent (gains frozen).
        public var active = false
        public init() {}
    }

    /// One control step. `energies` = smoothed mean-square level per octave band (linear).
    public static func step(_ s: State, energies: [Float], dt: Double) -> State {
        var s = s
        guard energies.count == bandCount else { return s }
        let total = energies.reduce(0, +)
        s.levelDB = 10 * log10f(max(total, 1e-12))
        guard s.levelDB > -60 else { s.active = false; return s }
        s.active = true

        let rel = energies.map { 10 * log10f(max($0, 1e-14)) }
        // Align the music to the reference over the core range (250 Hz – 4 kHz) so only the shape counts.
        let core = 3...7
        let offset = core.reduce(Float(0)) { $0 + rel[$1] - reference[$1] } / Float(core.count)
        let q = min(max((-18 - s.levelDB) / 24, 0), 1)
        s.loudness = q
        let a = Float(1 - exp(-dt / 1.5)), aDown = Float(1 - exp(-dt / 0.6))
        for b in 0..<bandCount {
            let dev = rel[b] - reference[b] - offset
            var corr = -0.5 * dev
            if dev < -15 { corr = min(corr, 1) }          // band barely used: don't boost noise
            corr = min(max(corr, -5), 4)
            let goal = min(max(corr + loudnessLift[b] * q, -6), 6)
            s.gains[b] += (goal - s.gains[b]) * (goal < s.gains[b] ? aDown : a)
        }
        return s
    }
}

public extension EQSettings {
    /// True when this EQ is the live, self-adjusting "Dynamic" preset.
    var isDynamic: Bool { presetName == DynamicEQ.presetName }

    /// The Dynamic preset: ten flat octave bands whose gains the engine sets in real time.
    static var dynamic: EQSettings {
        var s = flat
        s.presetName = DynamicEQ.presetName
        s.enabled = true
        return s
    }

    /// These settings with the ten graphic bands set to `gains` (Dynamic preset) and automatic
    /// headroom for the boosts. `autoHeadroom: false` gives the pure tonal curve (for drawing).
    func withDynamicGains(_ gains: [Float], autoHeadroom: Bool = true) -> EQSettings {
        var s = EQSettings.flat
        s.enabled = enabled
        s.presetName = presetName
        for i in s.bands.indices {
            if i < bands.count { s.bands[i].id = bands[i].id }
            s.bands[i].gainDB = i < gains.count ? (gains[i] * 10).rounded() / 10 : 0
        }
        let maxBoost = gains.max() ?? 0
        s.preampDB = autoHeadroom ? -(max(maxBoost, 0) * 0.6 * 10).rounded() / 10 : 0
        return s
    }
}
