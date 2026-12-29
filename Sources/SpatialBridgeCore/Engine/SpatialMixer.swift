import AudioToolbox
import CoreAudio
import Foundation

// Numeric values from AudioUnitProperties.h / AudioUnitParameters.h, so we do not depend on the
// availability annotations of the Swift-imported symbols.
enum SEMixerConst {
    static let propSpatializationAlgorithm: AudioUnitPropertyID = 3000
    static let propRenderingFlags: AudioUnitPropertyID = 3003
    static let propSourceMode: AudioUnitPropertyID = 3005
    static let propOutputType: AudioUnitPropertyID = 3100
    static let propPointSourceInHeadMode: AudioUnitPropertyID = 3103
    static let propEnableHeadTracking: AudioUnitPropertyID = 3111
    static let propPersonalizedHRTFMode: AudioUnitPropertyID = 3113
    static let propAnyInputUsingPersonalizedHRTF: AudioUnitPropertyID = 3116

    static let algorithmUseOutputType: UInt32 = 7
    static let sourceModeBypass: UInt32 = 1
    static let sourceModePointSource: UInt32 = 2
    static let sourceModeAmbienceBed: UInt32 = 3
    static let outputTypeHeadphones: UInt32 = 1
    static let renderingFlagInterAuralDelay: UInt32 = 1 << 0

    static let paramAzimuth: AudioUnitParameterID = 0
    static let paramElevation: AudioUnitParameterID = 1
    static let paramDistance: AudioUnitParameterID = 2
    static let paramGain: AudioUnitParameterID = 3

    static let hrtfOff: UInt32 = 0
    static let hrtfOn: UInt32 = 1
    static let hrtfAuto: UInt32 = 2
}

/// Mono/stereo, non-interleaved Float32 PCM.
func seFloatFormat(channels: Int, sampleRate: Double) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 32, mReserved: 0)
}

func seAUSet<T>(_ unit: AudioUnit, _ prop: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement,
                _ value: T, _ name: String) throws {
    var v = value
    let st = withUnsafeMutablePointer(to: &v) { AudioUnitSetProperty(unit, prop, scope, element, $0, UInt32(MemoryLayout<T>.size)) }
    try auCheck(st, "AudioUnitSetProperty(\(name), scope \(scope), element \(element))")
}

func seAUGet<T>(_ unit: AudioUnit, _ prop: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement,
                default value: T) -> T? {
    var v = value
    var size = UInt32(MemoryLayout<T>.size)
    let st = withUnsafeMutablePointer(to: &v) { AudioUnitGetProperty(unit, prop, scope, element, $0, &size) }
    return st == noErr ? v : nil
}

func seAUParam(_ unit: AudioUnit, _ param: AudioUnitParameterID, _ scope: AudioUnitScope, _ element: AudioUnitElement,
               _ value: Float, _ name: String) throws {
    try auCheck(AudioUnitSetParameter(unit, param, scope, element, value, 0),
                "AudioUnitSetParameter(\(name), element \(element))")
}

/// Mixer input callback: bus N, buffer b <- render input channel N + b.
/// (Point-source buses are mono: bus i = channel i. The ambience-bed bus 0 is stereo: channels 0, 1.
/// With the stereo upmix on, bus i = upmixer output i, 0...15 in 9.1.6 order.)
let seMixerInputCallback: AURenderCallback = { refCon, _, _, bus, frames, ioData in
    guard let ioData else { return noErr }
    let s = refCon.assumingMemoryBound(to: SERenderState.self)
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    let n = min(Int(frames), s.pointee.maxFrames)
    var src = s.pointee.inBuf
    var count = s.pointee.channels
    if s.pointee.upmixOn == 1, let u = s.pointee.upmix {
        src = u.pointee.out
        count = SEUpmixState.outputs
    }
    // Adaptive upmix (multichannel source): crossfade raw channel <-> mapped upmixer output.
    let x0 = s.pointee.xfFrom, x1 = s.pointee.xf
    let adaptive = s.pointee.upmixOn == 2 && (x0 > 0 || x1 > 0)
    for b in 0..<abl.count {
        guard let d = abl[b].mData else { continue }
        let p = d.assumingMemoryBound(to: Float.self)
        let ch = Int(bus) + b
        guard ch < count else { p.update(repeating: 0, count: n); continue }
        guard adaptive, let u = s.pointee.upmix, let map = s.pointee.upMap else {
            p.update(from: src[ch], count: n)
            if ch == s.pointee.lfeBus { seLFELowpass(s, p, n) }
            seApplySolo(s, s.pointee.busGain, ch, p, n)
            continue
        }
        let raw = src[ch]
        let m = map[ch]
        let up: UnsafeMutablePointer<Float>? = m >= 0 ? u.pointee.out[m] : nil
        if x0 >= 1 && x1 >= 1 {
            if let up { p.update(from: up, count: n) } else { p.update(repeating: 0, count: n) }
        } else {
            let dx = (x1 - x0) / Float(max(n, 1))
            var x = x0
            for i in 0..<n {
                x += dx
                let r = raw[i]
                let v = up?[i] ?? 0
                p[i] = r + (v - r) * x
            }
        }
        if ch == s.pointee.lfeBus { seLFELowpass(s, p, n) }
        seApplySolo(s, s.pointee.busGain, ch, p, n)
    }
    return noErr
}

@inline(__always)
func seLFELowpass(_ s: UnsafeMutablePointer<SERenderState>, _ p: UnsafeMutablePointer<Float>, _ n: Int) {
    var a = s.pointee.lfeLP1, b = s.pointee.lfeLP2
    for i in 0..<n { p[i] = b.process(a.process(p[i])) }
    s.pointee.lfeLP1 = a; s.pointee.lfeLP2 = b
}

/// Description of how the AUSpatialMixer should be set up.
struct SEMixerSetup: Equatable {
    var channels: Int
    var sampleRate: Double
    var stereoStyle: StereoStyle
    var hrtf: HRTFMode
    var headTracking: Bool
    var distance: Float
    var lfeGainDB: Float
    var tuning: RenderTuning = .dry
    /// Another of the macOS headphone presets to load in place of the multichannel one (the stereo
    /// spatializer uses Apple's stereo preset on a 5.1 bed).
    var presetPath: String? = nil
}

/// What macOS loads into its own spatializer for multichannel sound on headphones
/// (/System/Library/Audio/Tunings/Generic/ADM: graph `mac_hal_spatial_multichannel` with Spatial.propstrip,
/// Spatial-headphones.propstrip, Spatial-multichannel-headphones.propstrip, Spatial-headtracking-*.propstrip).
/// The property numbers are the ones in those files; most are not in the public headers.
enum SystemTuning {
    static let irFolder = "/System/Library/Components/AudioDSP.component/Contents/Resources/Tunings/Generic/IRs/"
    static let preset = "/System/Library/Audio/Tunings/Generic/AU/aumx-3dem-appl-headphone-general-multichannel.aupreset"
    /// Impulse responses: head, room, reverb tail.
    static let impulseResponses: [(property: AudioUnitPropertyID, file: String)] =
        [(3200, "HRIR_General.ir"), (3206, "BRIR_General_2026.ir"), (3208, "Reverb_General_2026.ir")]
    /// Channel label of each speaker name in the bed layouts.
    static let labels: [String: UInt32] = ["L": 1, "R": 2, "C": 3, "LFE": 4, "Ls": 5, "Rs": 6, "Vhl": 13, "Vhr": 15, "Rls": 33, "Rrs": 34,
                                           "Lw": 35, "Rw": 36, "Ltm": 49, "Rtm": 51, "Ltr": 52, "Rtr": 54]
    /// (property, input scope?, value) of the .propstrip files, with head tracking off.
    static let strips: [(AudioUnitPropertyID, Bool, UInt32)] =
        [(3005, true, 3), (3214, true, 1), (3106, false, 1), (3000, true, 7), (3243, false, 1), (1005, false, 1), (3100, false, 1)]

    /// Saved parameter values of an Audio Unit state blob: (scope, element, parameter) -> value.
    static func parameters(_ data: Data) -> [[UInt32]: Float] {
        var out: [[UInt32]: Float] = [:], o = 0
        func u32(_ at: Int) -> UInt32 { data.subdata(in: at..<at + 4).reduce(0) { $0 << 8 | UInt32($1) } }
        while o + 12 <= data.count {
            let scope = u32(o), element = u32(o + 4), n = Int(u32(o + 8))
            o += 12
            guard n <= 4096, o + 8 * n <= data.count else { break }
            for i in 0..<n { out[[scope, element, u32(o + 8 * i)]] = Float(bitPattern: u32(o + 8 * i + 4)) }
            o += 8 * n
        }
        return out
    }
    static var available: Bool {
        ([preset] + impulseResponses.map { irFolder + $0.file }).allSatisfy { FileManager.default.isReadableFile(atPath: $0) }
    }
}

/// Wraps one configured, initialized AUSpatialMixer instance.
final class SESpatialMixer {
    let unit: AudioUnit
    let setup: SEMixerSetup
    let busCount: Int
    /// One multichannel bus that Apple's renderer places and tunes itself (`SystemTuning`).
    let systemBed: Bool
    /// System tuning: settings read back from the unit that equal the macOS files / that differ.
    private(set) var tuningVerified = 0
    private(set) var tuningDifferences: [String] = []
    private(set) var notes: [String] = []
    private let inputProc: AURenderCallback

    init(setup: SEMixerSetup, layout: SESpeakerLayout, refCon: UnsafeMutableRawPointer, maxFrames: UInt32 = 4096,
         inputProc: @escaping AURenderCallback = seMixerInputCallback) throws {
        self.setup = setup
        self.inputProc = inputProc
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Mixer,
                                             componentSubType: kAudioUnitSubType_SpatialMixer,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw SpatialEngineError.unsupported("AUSpatialMixer component not found")
        }
        var instance: AudioUnit?
        try auCheck(AudioComponentInstanceNew(comp, &instance), "AudioComponentInstanceNew(AUSpatialMixer)")
        guard let unit = instance else { throw SpatialEngineError.unsupported("AUSpatialMixer instance is nil") }
        self.unit = unit

        let ambience = setup.channels == 2 && setup.stereoStyle == .ambienceBed
        let bedTag = setup.tuning == .system && setup.channels > 2 ? layout.bedTag : nil
        systemBed = bedTag != nil
        busCount = ambience || systemBed ? 1 : max(setup.channels, 1)
        do {
            if let bedTag {
                try configureSystemBed(tag: bedTag, layout: layout, refCon: refCon, maxFrames: maxFrames)
            } else {
                try configure(layout: layout, refCon: refCon, maxFrames: maxFrames, ambience: ambience)
            }
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private func configure(layout: SESpeakerLayout, refCon: UnsafeMutableRawPointer, maxFrames: UInt32, ambience: Bool) throws {
        let input = kAudioUnitScope_Input, output = kAudioUnitScope_Output, global = kAudioUnitScope_Global
        try seAUSet(unit, kAudioUnitProperty_MaximumFramesPerSlice, global, 0, maxFrames, "MaximumFramesPerSlice")
        try seAUSet(unit, kAudioUnitProperty_ElementCount, input, 0, UInt32(busCount), "ElementCount")
        try seAUSet(unit, kAudioUnitProperty_StreamFormat, output, 0,
                    seFloatFormat(channels: 2, sampleRate: setup.sampleRate), "StreamFormat(output)")
        try seAUSet(unit, SEMixerConst.propOutputType, global, 0, SEMixerConst.outputTypeHeadphones, "SpatialMixerOutputType")

        let hrtfValue: UInt32
        switch setup.hrtf {
        case .auto: hrtfValue = SEMixerConst.hrtfAuto
        case .on: hrtfValue = SEMixerConst.hrtfOn
        case .off: hrtfValue = SEMixerConst.hrtfOff
        }
        do { try seAUSet(unit, SEMixerConst.propPersonalizedHRTFMode, global, 0, hrtfValue, "PersonalizedHRTFMode") }
        catch { notes.append("\(error)") }
        do { try seAUSet(unit, SEMixerConst.propEnableHeadTracking, global, 0, UInt32(setup.headTracking ? 1 : 0), "EnableHeadTracking") }
        catch { if setup.headTracking { notes.append("\(error)") } }

        for bus in 0..<busCount {
            let el = AudioUnitElement(bus)
            let chans = ambience ? 2 : 1
            try seAUSet(unit, kAudioUnitProperty_StreamFormat, input, el,
                        seFloatFormat(channels: chans, sampleRate: setup.sampleRate), "StreamFormat(input)")
            try seAUSet(unit, SEMixerConst.propSpatializationAlgorithm, input, el, SEMixerConst.algorithmUseOutputType,
                        "SpatializationAlgorithm")
            let isLFE = !ambience && bus < layout.channelCount && layout.speakers[bus].isLFE
            let mode = ambience ? SEMixerConst.sourceModeAmbienceBed
                : (isLFE ? SEMixerConst.sourceModeBypass : SEMixerConst.sourceModePointSource)
            try seAUSet(unit, SEMixerConst.propSourceMode, input, el, mode, "SpatialMixerSourceMode")
            if ambience {
                var layoutValue = AudioChannelLayout()
                layoutValue.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
                try seAUSet(unit, kAudioUnitProperty_AudioChannelLayout, input, el, layoutValue, "AudioChannelLayout(stereo)")
            }
            do {
                try seAUSet(unit, SEMixerConst.propRenderingFlags, input, el, SEMixerConst.renderingFlagInterAuralDelay,
                            "SpatialMixerRenderingFlags")
            } catch { if bus == 0 { notes.append("\(error)") } }
            let cb = AURenderCallbackStruct(inputProc: inputProc, inputProcRefCon: refCon)
            try seAUSet(unit, kAudioUnitProperty_SetRenderCallback, input, el, cb, "SetRenderCallback")
        }

        try auCheck(AudioUnitInitialize(unit), "AudioUnitInitialize(AUSpatialMixer)")

        let distance = max(setup.distance, 0.35)
        for bus in 0..<busCount {
            let el = AudioUnitElement(bus)
            if ambience {
                try seAUParam(unit, SEMixerConst.paramAzimuth, input, el, 0, "Azimuth")
                try seAUParam(unit, SEMixerConst.paramElevation, input, el, 0, "Elevation")
                continue
            }
            let sp = bus < layout.channelCount ? layout.speakers[bus]
                : SESpeakerLayout.Speaker(name: "?", azimuth: 0, elevation: 0, isLFE: false, downmixL: 0, downmixR: 0)
            if sp.isLFE {
                try seAUParam(unit, SEMixerConst.paramGain, input, el, setup.lfeGainDB, "Gain(LFE)")
                continue
            }
            try seAUParam(unit, SEMixerConst.paramAzimuth, input, el, sp.azimuth, "Azimuth")
            try seAUParam(unit, SEMixerConst.paramElevation, input, el, sp.elevation, "Elevation")
            try seAUParam(unit, SEMixerConst.paramDistance, input, el, distance, "Distance")
        }
    }

    /// The same steps, in the same order, as the system's own graph for multichannel sound on headphones.
    private func configureSystemBed(tag: AudioChannelLayoutTag, layout: SESpeakerLayout, refCon: UnsafeMutableRawPointer, maxFrames: UInt32) throws {
        let presetPath = setup.presetPath ?? SystemTuning.preset
        guard SystemTuning.available, FileManager.default.isReadableFile(atPath: presetPath) else {
            throw SpatialEngineError.unsupported("The macOS headphone tuning files are missing")
        }
        let input = kAudioUnitScope_Input, global = kAudioUnitScope_Global
        try seAUSet(unit, kAudioUnitProperty_MaximumFramesPerSlice, global, 0, maxFrames, "MaximumFramesPerSlice")
        try seAUSet(unit, kAudioUnitProperty_ElementCount, input, 0, UInt32(1), "ElementCount")
        try seAUSet(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                    seFloatFormat(channels: 2, sampleRate: setup.sampleRate), "StreamFormat(output)")
        try seAUSet(unit, kAudioUnitProperty_StreamFormat, input, 0,
                    seFloatFormat(channels: setup.channels, sampleRate: setup.sampleRate), "StreamFormat(bed)")
        var layoutValue = AudioChannelLayout()
        layoutValue.mChannelLayoutTag = tag
        try seAUSet(unit, kAudioUnitProperty_AudioChannelLayout, input, 0, layoutValue, "AudioChannelLayout(bed)")
        // Spatial.propstrip
        try seAUSet(unit, SEMixerConst.propSourceMode, input, 0, SEMixerConst.sourceModeAmbienceBed, "SpatialMixerSourceMode")
        try seAUSet(unit, 3214, input, 0, UInt32(1), "system tuning 3214")
        try seAUSet(unit, 3106, global, 0, UInt32(1), "system tuning 3106")
        try seAUSet(unit, SEMixerConst.propSpatializationAlgorithm, input, 0, SEMixerConst.algorithmUseOutputType, "SpatializationAlgorithm")
        try seAUSet(unit, 3243, global, 0, UInt32(1), "system tuning 3243")
        // Spatial-headphones.propstrip
        try seAUSet(unit, kAudioUnitProperty_UsesInternalReverb, global, 0, UInt32(1), "UsesInternalReverb")
        try seAUSet(unit, SEMixerConst.propOutputType, global, 0, SEMixerConst.outputTypeHeadphones, "SpatialMixerOutputType")
        for ir in SystemTuning.impulseResponses {
            try seAUSet(unit, ir.property, global, 0, URL(fileURLWithPath: SystemTuning.irFolder + ir.file) as CFURL, ir.file)
        }
        // Spatial-multichannel-headphones.propstrip: speaker positions, bass level, room settings
        guard let preset = NSDictionary(contentsOfFile: presetPath) else {
            throw SpatialEngineError.unsupported("The macOS headphone tuning preset cannot be read")
        }
        try seAUSet(unit, kAudioUnitProperty_ClassInfo, global, 0, preset as CFPropertyList, "headphone tuning preset")
        // Spatial-headtracking-*.propstrip, then this engine's own choices
        do { try seAUSet(unit, SEMixerConst.propEnableHeadTracking, global, 0, UInt32(setup.headTracking ? 1 : 0), "EnableHeadTracking") }
        catch { if setup.headTracking { notes.append("\(error)") } }
        _ = try? seAUSet(unit, 3233, global, 0, UInt32(setup.headTracking ? 2 : 0), "system tuning 3233")
        // Leave the head profile setting as the tuning has it unless another one is asked for.
        let hrtfValue: UInt32 = setup.hrtf == .auto ? SEMixerConst.hrtfAuto : (setup.hrtf == .on ? SEMixerConst.hrtfOn : SEMixerConst.hrtfOff)
        if seAUGet(unit, SEMixerConst.propPersonalizedHRTFMode, global, 0, default: UInt32.max) != hrtfValue {
            do { try seAUSet(unit, SEMixerConst.propPersonalizedHRTFMode, global, 0, hrtfValue, "PersonalizedHRTFMode") }
            catch { notes.append("\(error)") }
        }
        let cb = AURenderCallbackStruct(inputProc: inputProc, inputProcRefCon: refCon)
        try seAUSet(unit, kAudioUnitProperty_SetRenderCallback, input, 0, cb, "SetRenderCallback")
        try auCheck(AudioUnitInitialize(unit), "AudioUnitInitialize(AUSpatialMixer, system tuning)")
        verifySystemTuning(preset, layout: layout)
    }

    /// Read the unit's state back and compare it with the macOS files, value by value.
    private func verifySystemTuning(_ file: NSDictionary, layout: SESpeakerLayout) {
        let input = kAudioUnitScope_Input, global = kAudioUnitScope_Global
        var ok = 0, bad: [String] = []
        func same(_ a: Any?, _ b: Any?) -> Bool {
            if let x = a as? NSNumber, let y = b as? NSNumber { return abs(x.doubleValue - y.doubleValue) <= 1e-4 * max(1, abs(x.doubleValue)) }
            if let x = a as? NSObject, let y = b as? NSObject { return x.isEqual(y) }
            return false
        }
        func tally(_ name: String, _ equal: Bool) { if equal { ok += 1 } else { bad.append(name) } }
        /// A numeric property straight from the unit (the files hold integers and floats alike).
        func live(_ id: AudioUnitPropertyID, _ scope: AudioUnitScope, _ want: NSNumber) -> Bool? {
            var raw: UInt32 = 0, size: UInt32 = 4
            guard AudioUnitGetProperty(unit, id, scope, 0, &raw, &size) == noErr, size == 4 else { return nil }
            return raw == want.uint32Value || abs(Float(bitPattern: raw) - want.floatValue) <= 1e-4 * max(1, abs(want.floatValue))
        }
        for (id, onInput, value) in SystemTuning.strips {
            if let r = live(id, onInput ? input : global, NSNumber(value: value)) { tally("setting \(id)", r) }
        }
        if let r = live(SEMixerConst.propEnableHeadTracking, global, NSNumber(value: setup.headTracking ? 1 : 0)) { tally("head tracking", r) }
        for ir in SystemTuning.impulseResponses {
            var ref: Unmanaged<CFTypeRef>?
            var size = UInt32(MemoryLayout<Unmanaged<CFTypeRef>?>.size)
            guard AudioUnitGetProperty(unit, ir.property, global, 0, &ref, &size) == noErr, let value = ref?.takeRetainedValue() else { continue }
            tally(ir.file, (value as? URL)?.path == SystemTuning.irFolder + ir.file)
        }
        var ref: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_ClassInfo, global, 0, &ref, &size) == noErr,
              let state = ref?.takeRetainedValue() as? NSDictionary else {
            tuningVerified = ok
            tuningDifferences = bad + ["the renderer's state cannot be read"]
            return
        }
        // Speaker positions, distance, level and room share per channel
        let mine = Set(layout.speakers.compactMap { SystemTuning.labels[$0.name] })
        let liveOverrides = state["AUSMChannelOverrides"] as? [NSDictionary] ?? []
        for o in file["AUSMChannelOverrides"] as? [NSDictionary] ?? [] {
            guard let label = (o["ChannelLabel"] as? NSNumber)?.uint32Value, mine.contains(label) else { continue }
            let name = SystemTuning.labels.first { $0.value == label }?.key ?? "\(label)"
            guard let l = liveOverrides.first(where: { ($0["ChannelLabel"] as? NSNumber)?.uint32Value == label }) else { bad.append("speaker \(name)"); continue }
            for key in o.allKeys.compactMap({ $0 as? String }) where key != "ChannelLabel" { tally("speaker \(name) \(key)", same(o[key], l[key])) }
        }
        // Global and per-input settings (empty strings and feature tables in the file are not settings to compare)
        for (key, scope) in [("GlobalProperties", global), ("InputProperties", input)] {
            let want = (file[key] as? [NSDictionary])?.first, have = (state[key] as? [NSDictionary])?.first
            for k in want?.allKeys.compactMap({ $0 as? String }) ?? [] {
                guard let id = UInt32(k), let w = want?[k] else { continue }
                if let n = w as? NSNumber {
                    if let h = have?[k] { tally("setting \(k)", same(n, h)) } else if let r = live(id, scope, n) { tally("setting \(k)", r) }
                } else if w is NSData, let h = have?[k] { tally("setting \(k)", same(w, h)) }
            }
        }
        // Parameters (reverb blend and the like)
        if let a = file["data"] as? Data, let b = state["data"] as? Data {
            let want = SystemTuning.parameters(a), have = SystemTuning.parameters(b)
            for (k, v) in want where k[1] == 0 { if let h = have[k] { tally("parameter \(k[0])/\(k[2])", abs(h - v) <= 1e-4 * max(1, abs(v))) } }
        }
        tuningVerified = ok
        tuningDifferences = bad.sorted()
    }

    /// kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF (3116).
    var personalizedHRTFActive: Bool {
        (seAUGet(unit, SEMixerConst.propAnyInputUsingPersonalizedHRTF, kAudioUnitScope_Global, 0, default: UInt32(0)) ?? 0) != 0
    }

    /// Try to change the HRTF mode on the live unit.
    func setHRTFLive(_ mode: HRTFMode) -> Bool {
        let v: UInt32 = mode == .auto ? SEMixerConst.hrtfAuto : (mode == .on ? SEMixerConst.hrtfOn : SEMixerConst.hrtfOff)
        return (try? seAUSet(unit, SEMixerConst.propPersonalizedHRTFMode, kAudioUnitScope_Global, 0, v, "HRTF")) != nil
    }

    func setHeadTrackingLive(_ on: Bool) -> Bool {
        (try? seAUSet(unit, SEMixerConst.propEnableHeadTracking, kAudioUnitScope_Global, 0, UInt32(on ? 1 : 0), "HT")) != nil
    }

    func setDistanceLive(_ distance: Float, layout: SESpeakerLayout) {
        guard !systemBed, !(setup.channels == 2 && setup.stereoStyle == .ambienceBed) else { return }
        for bus in 0..<min(busCount, layout.channelCount) where !layout.speakers[bus].isLFE {
            _ = try? seAUParam(unit, SEMixerConst.paramDistance, kAudioUnitScope_Input, AudioUnitElement(bus),
                               max(distance, 0.35), "Distance")
        }
    }

    func setLFEGainLive(_ db: Float, layout: SESpeakerLayout) {
        guard !systemBed else { return }
        for bus in 0..<min(busCount, layout.channelCount) where layout.speakers[bus].isLFE {
            _ = try? seAUParam(unit, SEMixerConst.paramGain, kAudioUnitScope_Input, AudioUnitElement(bus), db, "Gain(LFE)")
        }
    }

    deinit {
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }
}
