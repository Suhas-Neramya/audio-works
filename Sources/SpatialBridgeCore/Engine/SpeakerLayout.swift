import CoreAudio
import Foundation

/// Channel -> virtual speaker mapping used by the spatial mixer and the passthrough downmix.
struct SESpeakerLayout {
    struct Speaker {
        var name: String
        var azimuth: Float
        var elevation: Float
        var isLFE: Bool
        /// Passthrough (mode .off) downmix gains.
        var downmixL: Float
        var downmixR: Float
    }

    var speakers: [Speaker]
    var channelCount: Int { speakers.count }

    static let minus3dB: Float = 0.70710678

    /// Layout for a device/source with `channels` channels.
    /// 1: mono, 2: stereo, 6: 5.1 (L R C LFE Ls Rs), 8: 7.1 (+ Rls Rrs), 12: 7.1.4 (+ Vhl Vhr Ltr Rtr),
    /// 16: Atmos 9.1.6 (L R C LFE Ls Rs Rls Rrs Lw Rw Vhl Vhr Ltm Rtm Ltr Rtr, kAudioChannelLayoutTag_Atmos_9_1_6).
    /// Other counts: the first channels follow the 7.1.4 order, extras are placed around the listener.
    static func forChannels(_ channels: Int) -> SESpeakerLayout {
        let m = minus3dB
        func s(_ n: String, _ az: Float, _ el: Float, _ l: Float, _ r: Float, lfe: Bool = false) -> Speaker {
            Speaker(name: n, azimuth: az, elevation: el, isLFE: lfe, downmixL: l, downmixR: r)
        }
        switch channels {
        case ..<1:
            return SESpeakerLayout(speakers: [])
        case 1:
            return SESpeakerLayout(speakers: [s("M", 0, 0, m, m)])
        case 2:
            return SESpeakerLayout(speakers: [s("L", -30, 0, 1, 0), s("R", 30, 0, 0, 1)])
        case 16:
            // 9.1.6, at the positions Apple's renderer gives this bed (`speakerPlacementCheck` compares them):
            // side surrounds +/-110, rears +/-150, wides +/-60, six heights at 45 degrees up.
            // Passthrough downmix: wides and heights fold into their side at -3 dB like the surrounds.
            return SESpeakerLayout(speakers: [
                s("L", -30, 0, 1, 0),
                s("R", 30, 0, 0, 1),
                s("C", 0, 0, m, m),
                s("LFE", 0, 0, 0, 0, lfe: true),   // dropped from the passthrough downmix (ITU)
                s("Ls", -110, 0, m, 0),
                s("Rs", 110, 0, 0, m),
                s("Rls", -150, 0, m, 0),
                s("Rrs", 150, 0, 0, m),
                s("Lw", -60, 0, m, 0),
                s("Rw", 60, 0, 0, m),
                s("Vhl", -45, 45, m, 0),
                s("Vhr", 45, 45, 0, m),
                s("Ltm", -90, 45, m, 0),
                s("Rtm", 90, 45, 0, m),
                s("Ltr", -135, 45, m, 0),
                s("Rtr", 135, 45, 0, m),
            ])
        default:
            let lfeGain: Float = 0  // LFE is dropped from the passthrough downmix (ITU)
            let full: [Speaker] = [
                s("L", -30, 0, 1, 0),
                s("R", 30, 0, 0, 1),
                s("C", 0, 0, m, m),
                s("LFE", 0, 0, lfeGain, lfeGain, lfe: true),
                s("Ls", -110, 0, m, 0),
                s("Rs", 110, 0, 0, m),
                s("Rls", -150, 0, m, 0),
                s("Rrs", 150, 0, 0, m),
                s("Vhl", -45, 45, m, 0),
                s("Vhr", 45, 45, 0, m),
                s("Ltr", -135, 45, m, 0),
                s("Rtr", 135, 45, 0, m),
            ]
            var speakers: [Speaker]
            if channels <= full.count {
                if channels == 3 { speakers = Array(full[0..<3]) }
                else if channels == 4 { speakers = [full[0], full[1], full[4], full[5]] }  // quad
                else if channels == 5 { speakers = [full[0], full[1], full[2], full[4], full[5]] } // 5.0
                else { speakers = Array(full[0..<channels]) }
            } else {
                speakers = full
                for i in full.count..<channels {
                    let az = Float((i * 37) % 360) - 180
                    speakers.append(s("Ch\(i + 1)", az, 0, m * 0.5, m * 0.5))
                }
            }
            return SESpeakerLayout(speakers: speakers)
        }
    }

    /// Speaker names of the standard Atmos 9.1.6 layout (count table and label-derived alike).
    static let names916 = ["L", "R", "C", "LFE", "Ls", "Rs", "Rls", "Rrs", "Lw", "Rw", "Vhl", "Vhr", "Ltm", "Rtm", "Ltr", "Rtr"]
    var isAtmos9_1_6: Bool { speakers.map(\.name) == Self.names916 }

    /// Apple's layout tag for this channel order, where there is one (5.1, 7.1, 7.1.4, 9.1.6).
    var bedTag: AudioChannelLayoutTag? {
        switch speakers.map(\.name) {
        case Self.names916: kAudioChannelLayoutTag_Atmos_9_1_6
        case ["L", "R", "C", "LFE", "Ls", "Rs", "Rls", "Rrs", "Vhl", "Vhr", "Ltr", "Rtr"]: kAudioChannelLayoutTag_Atmos_7_1_4
        case ["L", "R", "C", "LFE", "Ls", "Rs", "Rls", "Rrs"]: kAudioChannelLayoutTag_MPEG_7_1_C
        case ["L", "R", "C", "LFE", "Ls", "Rs"]: kAudioChannelLayoutTag_MPEG_5_1_A
        default: nil
        }
    }

    /// Channel roles used by format detection, derived from the speaker name.
    enum Role { case front, bed5_1, rear7_1, extra }
    func role(_ channel: Int) -> Role {
        guard channel < speakers.count else { return .extra }
        switch speakers[channel].name {
        case "L", "R", "M": return .front
        case "C", "LFE", "LFE2", "LFE3", "Ls", "Rs": return .bed5_1
        case "Rls", "Rrs": return .rear7_1
        default: return .extra        // heights, wides, Lc/Rc, Cs, unknown labels, ChN
        }
    }

    /// Layout derived from a device's channel labels (kAudioDevicePropertyPreferredChannelLayout).
    /// Returns nil when no label is recognised (e.g. all Unknown / Unused / Discrete), so the caller can
    /// fall back to `forChannels`. `unknown` lists labels placed as front point sources at 0/0.
    static func forLabels(_ labels: [AudioChannelLabel]) -> (layout: SESpeakerLayout, unknown: [AudioChannelLabel])? {
        guard !labels.isEmpty else { return nil }
        let m = minus3dB
        let half: Float = 0.5
        let panL: Float = 0.92387953, panR: Float = 0.38268343   // constant-power pan for Lc/Rc
        // Side surrounds and rears as in the count-based tables (Apple's own placement, with or without wides).
        let sideAz: Float = 110
        let rearAz: Float = 150
        func s(_ n: String, _ az: Float, _ el: Float, _ l: Float, _ r: Float, lfe: Bool = false) -> Speaker {
            Speaker(name: n, azimuth: az, elevation: el, isLFE: lfe, downmixL: l, downmixR: r)
        }
        var speakers: [Speaker] = []
        var unknown: [AudioChannelLabel] = []
        for label in labels {
            let sp: Speaker
            switch label {
            case kAudioChannelLabel_Left: sp = s("L", -30, 0, 1, 0)
            case kAudioChannelLabel_Right: sp = s("R", 30, 0, 0, 1)
            case kAudioChannelLabel_Center: sp = s("C", 0, 0, m, m)
            case kAudioChannelLabel_Mono: sp = s("M", 0, 0, m, m)
            case kAudioChannelLabel_LFEScreen: sp = s("LFE", 0, 0, 0, 0, lfe: true)
            case kAudioChannelLabel_LFE2: sp = s("LFE2", 0, 0, 0, 0, lfe: true)
            case kAudioChannelLabel_LFE3: sp = s("LFE3", 0, 0, 0, 0, lfe: true)
            case kAudioChannelLabel_LeftCenter: sp = s("Lc", -15, 0, panL, panR)
            case kAudioChannelLabel_RightCenter: sp = s("Rc", 15, 0, panR, panL)
            case kAudioChannelLabel_LeftWide: sp = s("Lw", -60, 0, m, 0)
            case kAudioChannelLabel_RightWide: sp = s("Rw", 60, 0, 0, m)
            case kAudioChannelLabel_LeftSurround: sp = s("Ls", -sideAz, 0, m, 0)
            case kAudioChannelLabel_RightSurround: sp = s("Rs", sideAz, 0, 0, m)
            case kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_LeftSideSurround: sp = s("Lss", -90, 0, m, 0)
            case kAudioChannelLabel_RightSurroundDirect, kAudioChannelLabel_RightSideSurround: sp = s("Rss", 90, 0, 0, m)
            case kAudioChannelLabel_RearSurroundLeft: sp = s("Rls", -rearAz, 0, m, 0)
            case kAudioChannelLabel_RearSurroundRight: sp = s("Rrs", rearAz, 0, 0, m)
            case kAudioChannelLabel_CenterSurround: sp = s("Cs", 180, 0, half, half)
            case kAudioChannelLabel_VerticalHeightLeft: sp = s("Vhl", -45, 45, m, 0)
            case kAudioChannelLabel_VerticalHeightRight: sp = s("Vhr", 45, 45, 0, m)
            case kAudioChannelLabel_VerticalHeightCenter: sp = s("Vhc", 0, 45, half, half)
            case kAudioChannelLabel_LeftTopMiddle: sp = s("Ltm", -90, 45, m, 0)
            case kAudioChannelLabel_RightTopMiddle: sp = s("Rtm", 90, 45, 0, m)
            case kAudioChannelLabel_TopCenterSurround: sp = s("Ts", 0, 90, half, half)
            case kAudioChannelLabel_LeftTopRear, kAudioChannelLabel_TopBackLeft: sp = s("Ltr", -135, 45, m, 0)
            case kAudioChannelLabel_RightTopRear, kAudioChannelLabel_TopBackRight: sp = s("Rtr", 135, 45, 0, m)
            case kAudioChannelLabel_TopBackCenter, kAudioChannelLabel_CenterTopRear: sp = s("Tbc", 180, 45, half, half)
            default:
                unknown.append(label)
                sp = s("#\(label)", 0, 0, m * 0.5, m * 0.5)
            }
            speakers.append(sp)
        }
        if unknown.count == labels.count { return nil }
        return (SESpeakerLayout(speakers: speakers), unknown)
    }
}
