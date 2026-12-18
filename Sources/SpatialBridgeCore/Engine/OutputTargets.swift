import Foundation

// Shared model for multi-output playback and the per-output equalizer.
// The engine consumes these values; the app persists them (Codable) and draws the EQ curve
// from `EQSettings.responseDB`, which uses the exact same biquad coefficients as the DSP.

// MARK: - Equalizer

public struct EQBand: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case peak, lowShelf, highShelf, lowPass, highPass

        public var title: String {
            switch self {
            case .peak: "Peak"
            case .lowShelf: "Low shelf"
            case .highShelf: "High shelf"
            case .lowPass: "Low pass"
            case .highPass: "High pass"
            }
        }
        /// Pass filters ignore gain.
        public var usesGain: Bool { self == .peak || self == .lowShelf || self == .highShelf }
    }

    public var id: UUID
    public var kind: Kind
    /// Centre / corner frequency in Hz (20…20000).
    public var frequency: Float
    /// Gain in dB (−24…+24); ignored by pass filters.
    public var gainDB: Float
    /// Quality factor (0.1…18). For shelves this is the shelf slope Q.
    public var q: Float
    public var enabled: Bool

    public init(id: UUID = UUID(), kind: Kind = .peak, frequency: Float, gainDB: Float = 0, q: Float = 1.0, enabled: Bool = true) {
        self.id = id
        self.kind = kind
        self.frequency = frequency
        self.gainDB = gainDB
        self.q = q
        self.enabled = enabled
    }

    /// True when the band changes nothing (lets the DSP skip it).
    public var isNeutral: Bool { !enabled || (kind.usesGain && abs(gainDB) < 0.01) }

    /// Normalized biquad coefficients (a0 = 1), RBJ Audio EQ Cookbook.
    public struct Coefficients: Sendable, Equatable {
        public var b0, b1, b2, a1, a2: Double
        public static let identity = Coefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)
    }

    public func coefficients(sampleRate: Double) -> Coefficients {
        guard !isNeutral, sampleRate > 0 else { return .identity }
        let f = min(max(Double(frequency), 10), sampleRate * 0.49)
        let Q = min(max(Double(q), 0.05), 30)
        let A = pow(10, Double(gainDB) / 40)
        let w0 = 2 * Double.pi * f / sampleRate
        let cw = cos(w0), sw = sin(w0)
        let alpha = sw / (2 * Q)
        var b0 = 1.0, b1 = 0.0, b2 = 0.0, a0 = 1.0, a1 = 0.0, a2 = 0.0
        switch kind {
        case .peak:
            b0 = 1 + alpha * A; b1 = -2 * cw; b2 = 1 - alpha * A
            a0 = 1 + alpha / A; a1 = -2 * cw; a2 = 1 - alpha / A
        case .lowShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) - (A - 1) * cw + s)
            b1 = 2 * A * ((A - 1) - (A + 1) * cw)
            b2 = A * ((A + 1) - (A - 1) * cw - s)
            a0 = (A + 1) + (A - 1) * cw + s
            a1 = -2 * ((A - 1) + (A + 1) * cw)
            a2 = (A + 1) + (A - 1) * cw - s
        case .highShelf:
            let s = 2 * sqrt(A) * alpha
            b0 = A * ((A + 1) + (A - 1) * cw + s)
            b1 = -2 * A * ((A - 1) + (A + 1) * cw)
            b2 = A * ((A + 1) + (A - 1) * cw - s)
            a0 = (A + 1) - (A - 1) * cw + s
            a1 = 2 * ((A - 1) - (A + 1) * cw)
            a2 = (A + 1) - (A - 1) * cw - s
        case .lowPass:
            b0 = (1 - cw) / 2; b1 = 1 - cw; b2 = (1 - cw) / 2
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        case .highPass:
            b0 = (1 + cw) / 2; b1 = -(1 + cw); b2 = (1 + cw) / 2
            a0 = 1 + alpha; a1 = -2 * cw; a2 = 1 - alpha
        }
        return Coefficients(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }
}

public struct EQSettings: Codable, Hashable, Sendable {
    public var enabled: Bool
    /// Applied before the bands, dB (−24…+12). Use negative preamp to make room for boosts.
    public var preampDB: Float
    public var bands: [EQBand]
    /// Name of the preset this came from (UI only; "Custom" once edited).
    public var presetName: String

    public static let maxBands = 10
    public static let graphicFrequencies: [Float] = [31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]

    public init(enabled: Bool = false, preampDB: Float = 0, bands: [EQBand], presetName: String = "Flat") {
        self.enabled = enabled
        self.preampDB = preampDB
        self.bands = Array(bands.prefix(Self.maxBands))
        self.presetName = presetName
    }

    /// Ten peaking bands at octave centres, all at 0 dB (shelves at the ends).
    public static var flat: EQSettings {
        EQSettings(bands: graphicFrequencies.enumerated().map { i, f in
            EQBand(kind: i == 0 ? .lowShelf : (i == graphicFrequencies.count - 1 ? .highShelf : .peak), frequency: f, gainDB: 0, q: i == 0 || i == graphicFrequencies.count - 1 ? 0.71 : 1.41)
        }, presetName: "Flat")
    }

    /// Ten-band presets: gains per `graphicFrequencies` band.
    public static let presetGains: [(name: String, gains: [Float])] = [
        ("Flat",            [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        ("Bass Boost",      [6, 5, 3.5, 1.5, 0, 0, 0, 0, 0, 0]),
        ("Bass Reducer",    [-6, -5, -3.5, -1.5, 0, 0, 0, 0, 0, 0]),
        ("Treble Boost",    [0, 0, 0, 0, 0, 0.5, 1.5, 3, 4.5, 5.5]),
        ("Vocal",           [-2, -2, -1, 0.5, 2, 3, 3, 2, 0.5, 0]),
        ("Loudness",        [5, 4, 2, 0, -1, -1, 0, 1, 3, 4]),
        ("Cinema",          [4, 3, 1.5, 0, -1, 0, 1, 2, 2.5, 2]),
        ("Late Night",      [-4, -3, -1.5, 0, 1, 2, 2, 1, 0, -1]),
        ("Headphone Warmth",[2, 2, 1.5, 0.5, 0, -0.5, -1, -1.5, -1, 0]),
        ("Small Speakers",  [-8, -4, 2, 2, 1, 0, 0, 0.5, 1, 1]),
    ]

    public static func preset(_ name: String) -> EQSettings {
        if name.caseInsensitiveCompare(DynamicEQ.presetName) == .orderedSame { return dynamic }
        var s = flat
        if let p = presetGains.first(where: { $0.name == name }) {
            for i in s.bands.indices where i < p.gains.count { s.bands[i].gainDB = p.gains[i] }
            let maxBoost = p.gains.max() ?? 0
            s.preampDB = maxBoost > 0 ? -maxBoost * 0.75 : 0   // headroom so boosts don't clip
            s.presetName = name
            s.enabled = name != "Flat"
        }
        return s
    }

    /// True when processing would change nothing.
    public var isNeutral: Bool { !enabled || (abs(preampDB) < 0.01 && bands.allSatisfy(\.isNeutral)) }

    /// Magnitude response in dB at the given frequencies (preamp included), for drawing.
    public func responseDB(at frequencies: [Double], sampleRate: Double = 48000) -> [Double] {
        let coeffs = enabled ? bands.map { $0.coefficients(sampleRate: sampleRate) } : []
        let pre = enabled ? Double(preampDB) : 0
        return frequencies.map { f in
            let w = 2 * Double.pi * f / sampleRate
            var db = pre
            for c in coeffs {
                // |H(e^jw)|^2 for a normalized biquad
                let cw = cos(w), c2w = cos(2 * w)
                let num = c.b0 * c.b0 + c.b1 * c.b1 + c.b2 * c.b2 + 2 * (c.b0 * c.b1 + c.b1 * c.b2) * cw + 2 * c.b0 * c.b2 * c2w
                let den = 1 + c.a1 * c.a1 + c.a2 * c.a2 + 2 * (c.a1 + c.a1 * c.a2) * cw + 2 * c.a2 * c2w
                db += 10 * log10(max(num, 1e-20) / max(den, 1e-20))
            }
            return db
        }
    }
}

// MARK: - Outputs

public enum OutputRenderStyle: String, Codable, CaseIterable, Sendable {
    /// Binaural (HRTF) render for headphones.
    case binaural
    /// Plain stereo downmix of the same content for loudspeakers (no HRTF).
    case stereo

    public var title: String {
        switch self {
        case .binaural: "Headphones (3D)"
        case .stereo: "Speakers (stereo)"
        }
    }
}

/// One physical output the engine plays to, with its own alignment and tone.
public struct OutputTarget: Codable, Hashable, Sendable, Identifiable {
    public var id: String { deviceUID }
    public var deviceUID: String
    public var enabled: Bool
    public var muted: Bool
    /// Per-output gain in dB (−60…+12), applied after EQ.
    public var gainDB: Float
    /// Whole-output delay in milliseconds (0…10 000).
    public var delayMS: Float
    /// Extra per-speaker delay on top of `delayMS` (0…50 ms), for off-centre listening positions.
    public var leftTrimMS: Float
    public var rightTrimMS: Float
    public var style: OutputRenderStyle
    public var eq: EQSettings

    public init(deviceUID: String, enabled: Bool = true, muted: Bool = false, gainDB: Float = 0,
                delayMS: Float = 0, leftTrimMS: Float = 0, rightTrimMS: Float = 0,
                style: OutputRenderStyle = .binaural, eq: EQSettings = .flat) {
        self.deviceUID = deviceUID
        self.enabled = enabled
        self.muted = muted
        self.gainDB = gainDB
        self.delayMS = delayMS
        self.leftTrimMS = leftTrimMS
        self.rightTrimMS = rightTrimMS
        self.style = style
        self.eq = eq
    }

    public static let maxDelayMS: Float = 10_000
    public static let maxTrimMS: Float = 50
}
