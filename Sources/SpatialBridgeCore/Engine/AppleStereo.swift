import AudioToolbox
import Foundation

// MARK: - Apple's own stereo spatializer (StereoStyle.appleSpatial)
//
// What macOS runs for "Spatialize Stereo" on headphones (graph `mac_hal_spatial_stereo` in
// /System/Library/Audio/Tunings/Generic/ADM/Spatial-stereo.dspg):
//
//   stereo -> Upmixer (aufx 'scty', Apple's STFT upmixer, 2 -> 5.1) -> Spatializer (AUSpatialMixer, 5.1 bed)
//
// with the presets of Spatial-stereo.propstrip and Spatial-stereo-headphones.propstrip. Both units and
// both presets are Apple's; nothing here re-implements them. The upmixer is not in the public component
// list, but the system audio component exports its factory, so it is registered with the public
// AudioComponentRegister call for this process only.
//
// Not included: the loudness normaliser and limiter that follow the spatializer in Apple's graph
// (this engine has no limiter by the user's choice).
// shortcut: no normaliser/limiter, add them (aufx 'ldnm' / 'cfrk', both load the same way) if the
// level behaviour at high volume should match Apple's too.

enum AppleStereoUnits {
    static let component = "/System/Library/Components/AudioDSP.component/Contents/MacOS/AudioDSP"
    static let upmixPreset = "/System/Library/Audio/Tunings/Generic/AU/aufx-scty-appl-headphone-general-stereo.aupreset"
    static let mixerPreset = "/System/Library/Audio/Tunings/Generic/AU/aumx-3dem-appl-headphone-general-stereo.aupreset"
    /// 'scty'
    static let upmixSubType: OSType = 0x7363_7479
    /// kAudioChannelLayoutTag_AudioUnit_5_1 (L R C LFE Ls Rs): what the upmixer puts out and the
    /// system graph declares on the spatializer's input.
    static let bedTag: AudioChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A
    static let outputs = 6

    /// Apple's stereo upmixer, registered on first use (nil if this macOS no longer ships it).
    static let upmixer: AudioComponent? = {
        var d = AudioComponentDescription(componentType: kAudioUnitType_Effect, componentSubType: upmixSubType,
                                          componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        if let c = AudioComponentFindNext(nil, &d) { return c }
        guard let handle = dlopen(component, RTLD_NOW | RTLD_LOCAL), let f = dlsym(handle, "AUScottyFactory") else { return nil }
        return AudioComponentRegister(&d, "Apple: AUScotty" as CFString, 0x10000, unsafeBitCast(f, to: AudioComponentFactoryFunction.self))
    }()
}

/// Real-time state (reached through a raw pointer from the IO thread and from both units' callbacks).
struct SEAppleStereoState {
    /// The upmixer only renders blocks of exactly this many frames (its MaximumFramesPerSlice).
    var block: Int
    var upmix: AudioUnit
    var mixer: AudioUnit?
    var inL: UnsafeMutablePointer<Float>, inR: UnsafeMutablePointer<Float>     // block being collected
    var inFill: Int
    var up: UnsafeMutablePointer<UnsafeMutablePointer<Float>>                   // 6 x block (L R C LFE Ls Rs)
    var mixL: UnsafeMutablePointer<Float>, mixR: UnsafeMutablePointer<Float>   // rendered block
    var ringL: UnsafeMutablePointer<Float>, ringR: UnsafeMutablePointer<Float> // rendered sound waiting to be read
    var ringMask: Int, ringRead: Int, ringWrite: Int
    var tmpL: UnsafeMutablePointer<Float>, tmpR: UnsafeMutablePointer<Float>   // maxFrames, for the crossfade
    var upABL: UnsafeMutablePointer<AudioBufferList>
    var mixABL: UnsafeMutablePointer<AudioBufferList>
    var stamp: UnsafeMutablePointer<AudioTimeStamp>
    var flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>
    var sampleTime: Float64
    var ms: UnsafeMutablePointer<Float>                                         // 6 meters (mean square)
    var errors: Int64
    var lastStatus: OSStatus
}

/// Upmixer input: the collected stereo block.
let seAppleUpmixInput: AURenderCallback = { refCon, _, _, _, frames, ioData in
    guard let ioData else { return noErr }
    let a = refCon.assumingMemoryBound(to: SEAppleStereoState.self)
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    let n = min(Int(frames), a.pointee.block)
    for b in 0..<min(abl.count, 2) {
        let src = b == 0 ? a.pointee.inL : a.pointee.inR
        if let d = abl[b].mData { d.assumingMemoryBound(to: Float.self).update(from: src, count: n) }
        else { abl[b].mData = UnsafeMutableRawPointer(src) }
    }
    return noErr
}

/// Spatializer input (one 5.1 bed bus): the upmixer's six outputs.
let seAppleMixerInput: AURenderCallback = { refCon, _, _, _, frames, ioData in
    guard let ioData else { return noErr }
    let a = refCon.assumingMemoryBound(to: SEAppleStereoState.self)
    let abl = UnsafeMutableAudioBufferListPointer(ioData)
    let n = min(Int(frames), a.pointee.block)
    for b in 0..<min(abl.count, AppleStereoUnits.outputs) {
        let src = a.pointee.up[b]
        if let d = abl[b].mData { d.assumingMemoryBound(to: Float.self).update(from: src, count: n) }
        else { abl[b].mData = UnsafeMutableRawPointer(src) }
    }
    return noErr
}

/// Owns Apple's upmixer, the spatializer with Apple's stereo preset, and their memory.
final class SEAppleStereo {
    let state: UnsafeMutablePointer<SEAppleStereoState>
    private let upmix: AudioUnit
    private var mixer: SESpatialMixer?
    private let maxFrames: Int
    private let ringCap: Int
    /// The least this chain delays the sound: what the upmixer reports plus one block of collecting.
    /// Measured end to end it is about 47 ms at 48 kHz (the upmixer takes twice what it reports, and the
    /// spatializer adds a little): fine for music, slightly late against video.
    let latencyFrames: Int

    var tuningVerified: Int { mixer?.tuningVerified ?? 0 }
    var tuningDifferences: [String] { mixer?.tuningDifferences ?? [] }
    var levels: [Float] { (0..<AppleStereoUnits.outputs).map { sqrtf(max(state.pointee.ms[$0], 0)) } }
    var renderErrors: Int64 { state.pointee.errors }

    init(sampleRate: Double, maxFrames: Int, hrtf: HRTFMode) throws {
        guard let comp = AppleStereoUnits.upmixer else {
            throw SpatialEngineError.unsupported("Apple's stereo upmixer is not available on this macOS")
        }
        let layout = SESpeakerLayout.forChannels(AppleStereoUnits.outputs)
        guard layout.bedTag == AppleStereoUnits.bedTag else { throw SpatialEngineError.unsupported("5.1 layout mismatch") }
        let sr = sampleRate > 0 ? sampleRate : 48000
        // 128 frames at 48 kHz, the same time span at other rates: collecting a block delays the sound by
        // that much, and the upmixer's result does not depend on the block size (measured 64...4096).
        let block = 128 * max(1, Int((sr / 48000).rounded()))
        self.maxFrames = max(maxFrames, block)

        var instance: AudioUnit?
        try auCheck(AudioComponentInstanceNew(comp, &instance), "AudioComponentInstanceNew(Apple stereo upmixer)")
        guard let unit = instance else { throw SpatialEngineError.unsupported("Apple's stereo upmixer instance is nil") }
        upmix = unit

        func floats(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }
        let n = AppleStereoUnits.outputs
        let up = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: n)
        for c in 0..<n { up[c] = floats(block) }
        // Room for what one render call can add (maxFrames rounded up to whole blocks) plus the start-up block.
        var cap = 1
        while cap < self.maxFrames + 3 * block { cap <<= 1 }
        ringCap = cap
        let stamp = UnsafeMutablePointer<AudioTimeStamp>.allocate(capacity: 1)
        stamp.initialize(to: AudioTimeStamp())
        let flags = UnsafeMutablePointer<AudioUnitRenderActionFlags>.allocate(capacity: 1)
        flags.initialize(to: [])
        state = UnsafeMutablePointer<SEAppleStereoState>.allocate(capacity: 1)
        state.initialize(to: SEAppleStereoState(
            block: block, upmix: unit, mixer: nil, inL: floats(block), inR: floats(block), inFill: 0, up: up,
            mixL: floats(block), mixR: floats(block), ringL: floats(cap), ringR: floats(cap),
            // One block of silence up front: a read always finds enough, whatever the caller's buffer size.
            ringMask: cap - 1, ringRead: 0, ringWrite: block,
            tmpL: floats(self.maxFrames), tmpR: floats(self.maxFrames),
            upABL: AudioBufferList.allocate(maximumBuffers: n).unsafeMutablePointer,
            mixABL: AudioBufferList.allocate(maximumBuffers: 2).unsafeMutablePointer,
            stamp: stamp, flags: flags, sampleTime: 0, ms: floats(n), errors: 0, lastStatus: noErr))

        var unitLatency: Float64 = 0
        do {
            // Same order as Spatial-stereo.dspg / Spatial-stereo.propstrip.
            let input = kAudioUnitScope_Input, output = kAudioUnitScope_Output, global = kAudioUnitScope_Global
            try seAUSet(unit, kAudioUnitProperty_StreamFormat, input, 0, seFloatFormat(channels: 2, sampleRate: sr), "StreamFormat(upmixer in)")
            try seAUSet(unit, kAudioUnitProperty_StreamFormat, output, 0, seFloatFormat(channels: n, sampleRate: sr), "StreamFormat(upmixer out)")
            var stereo = AudioChannelLayout(); stereo.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
            var bed = AudioChannelLayout(); bed.mChannelLayoutTag = AppleStereoUnits.bedTag
            try seAUSet(unit, kAudioUnitProperty_AudioChannelLayout, input, 0, stereo, "AudioChannelLayout(upmixer in)")
            try seAUSet(unit, kAudioUnitProperty_AudioChannelLayout, output, 0, bed, "AudioChannelLayout(upmixer out)")
            guard let preset = NSDictionary(contentsOfFile: AppleStereoUnits.upmixPreset) else {
                throw SpatialEngineError.unsupported("Apple's stereo upmixer preset cannot be read")
            }
            try seAUSet(unit, kAudioUnitProperty_ClassInfo, global, 0, preset as CFPropertyList, "stereo upmixer preset")
            try seAUSet(unit, 3700, global, 0, UInt32(1), "stereo upmixer 3700")
            try seAUSet(unit, kAudioUnitProperty_MaximumFramesPerSlice, global, 0, UInt32(block), "MaximumFramesPerSlice(upmixer)")
            let cb = AURenderCallbackStruct(inputProc: seAppleUpmixInput, inputProcRefCon: UnsafeMutableRawPointer(state))
            try seAUSet(unit, kAudioUnitProperty_SetRenderCallback, input, 0, cb, "SetRenderCallback(upmixer)")
            try auCheck(AudioUnitInitialize(unit), "AudioUnitInitialize(Apple stereo upmixer)")
            unitLatency = seAUGet(unit, kAudioUnitProperty_Latency, global, 0, default: Float64(0)) ?? 0

            let setup = SEMixerSetup(channels: n, sampleRate: sr, stereoStyle: .appleSpatial, hrtf: hrtf, headTracking: false,
                                     distance: 1, lfeGainDB: 0, tuning: .system, presetPath: AppleStereoUnits.mixerPreset)
            let m = try SESpatialMixer(setup: setup, layout: layout, refCon: UnsafeMutableRawPointer(state),
                                       maxFrames: UInt32(block), inputProc: seAppleMixerInput)
            mixer = m
            state.pointee.mixer = m.unit
        } catch {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            Self.free(state, outputs: n)
            throw error
        }
        latencyFrames = Int((unitLatency * sr).rounded()) + block
    }

    private static func free(_ state: UnsafeMutablePointer<SEAppleStereoState>, outputs: Int) {
        let s = state.pointee
        for c in 0..<outputs { s.up[c].deallocate() }
        s.up.deallocate()
        for p in [s.inL, s.inR, s.mixL, s.mixR, s.ringL, s.ringR, s.tmpL, s.tmpR, s.ms] { p.deallocate() }
        Darwin.free(s.upABL); Darwin.free(s.mixABL)
        s.stamp.deallocate(); s.flags.deallocate()
        state.deallocate()
    }

    deinit {
        mixer = nil   // the spatializer goes first: its callback reads this state
        AudioUnitUninitialize(upmix)
        AudioComponentInstanceDispose(upmix)
        Self.free(state, outputs: AppleStereoUnits.outputs)
    }
}

// MARK: Real-time functions (no allocation, no locks, no ARC)

/// One full block: upmix, spatialize, queue the result (silence if a unit fails) and update the meters.
@inline(__always)
func seAppleStereoBlock(_ a: UnsafeMutablePointer<SEAppleStereoState>, meterCoef: Float) {
    let n = a.pointee.block
    let bytes = UInt32(n * 4)
    let up = UnsafeMutableAudioBufferListPointer(a.pointee.upABL)
    for c in 0..<AppleStereoUnits.outputs {
        up[c].mNumberChannels = 1; up[c].mDataByteSize = bytes; up[c].mData = UnsafeMutableRawPointer(a.pointee.up[c])
    }
    a.pointee.stamp.pointee.mSampleTime = a.pointee.sampleTime
    a.pointee.stamp.pointee.mFlags = .sampleTimeValid
    a.pointee.flags.pointee = []
    var status = AudioUnitRender(a.pointee.upmix, a.pointee.flags, a.pointee.stamp, 0, UInt32(n), a.pointee.upABL)
    if status == noErr {
        // A unit may hand back its own buffers.
        for c in 0..<AppleStereoUnits.outputs {
            if let d = up[c].mData, d != UnsafeMutableRawPointer(a.pointee.up[c]) {
                a.pointee.up[c].update(from: d.assumingMemoryBound(to: Float.self), count: n)
            }
        }
        if let mixer = a.pointee.mixer {
            let mix = UnsafeMutableAudioBufferListPointer(a.pointee.mixABL)
            mix[0].mNumberChannels = 1; mix[0].mDataByteSize = bytes; mix[0].mData = UnsafeMutableRawPointer(a.pointee.mixL)
            mix[1].mNumberChannels = 1; mix[1].mDataByteSize = bytes; mix[1].mData = UnsafeMutableRawPointer(a.pointee.mixR)
            a.pointee.flags.pointee = []
            status = AudioUnitRender(mixer, a.pointee.flags, a.pointee.stamp, 0, UInt32(n), a.pointee.mixABL)
            if status == noErr {
                if let d = mix[0].mData, d != UnsafeMutableRawPointer(a.pointee.mixL) { a.pointee.mixL.update(from: d.assumingMemoryBound(to: Float.self), count: n) }
                if let d = mix[1].mData, d != UnsafeMutableRawPointer(a.pointee.mixR) { a.pointee.mixR.update(from: d.assumingMemoryBound(to: Float.self), count: n) }
            }
        } else {
            status = kAudioUnitErr_Uninitialized
        }
    }
    if status != noErr {
        a.pointee.errors += 1
        a.pointee.lastStatus = status
        a.pointee.mixL.update(repeating: 0, count: n)
        a.pointee.mixR.update(repeating: 0, count: n)
    }
    a.pointee.sampleTime += Float64(n)

    let mask = a.pointee.ringMask
    var w = a.pointee.ringWrite
    let rl = a.pointee.ringL, rr = a.pointee.ringR, ml = a.pointee.mixL, mr = a.pointee.mixR
    for i in 0..<n { rl[w] = ml[i]; rr[w] = mr[i]; w = (w + 1) & mask }
    a.pointee.ringWrite = w

    let coef = min(Float(n) * meterCoef, 1)
    for c in 0..<AppleStereoUnits.outputs {
        let p = a.pointee.up[c]
        var sum: Float = 0
        for i in 0..<n { sum += p[i] * p[i] }
        a.pointee.ms[c] += coef * (sum / Float(n) - a.pointee.ms[c])
    }
}

/// Spatialize `frames` frames of stereo with Apple's chain into `outL` / `outR`. The caller's buffer
/// size is free: sound is collected into the upmixer's fixed blocks and read back one block later.
@inline(__always)
func seAppleStereo(_ a: UnsafeMutablePointer<SEAppleStereoState>, _ srcL: UnsafeMutablePointer<Float>, _ srcR: UnsafeMutablePointer<Float>,
                   _ frames: Int, _ outL: UnsafeMutablePointer<Float>, _ outR: UnsafeMutablePointer<Float>, meterCoef: Float) {
    let block = a.pointee.block
    var i = 0
    while i < frames {
        let fill = a.pointee.inFill
        let take = min(block - fill, frames - i)
        (a.pointee.inL + fill).update(from: srcL + i, count: take)
        (a.pointee.inR + fill).update(from: srcR + i, count: take)
        i += take
        if fill + take == block {
            a.pointee.inFill = 0
            seAppleStereoBlock(a, meterCoef: meterCoef)
        } else {
            a.pointee.inFill = fill + take
        }
    }
    let mask = a.pointee.ringMask
    var r = a.pointee.ringRead
    let rl = a.pointee.ringL, rr = a.pointee.ringR
    for k in 0..<frames { outL[k] = rl[r]; outR[k] = rr[r]; r = (r + 1) & mask }
    a.pointee.ringRead = r
}
