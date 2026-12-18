import AudioToolbox
import CoreAudio
import Foundation

// Apple's renderer can take a whole 7.1.4 or 9.1.6 bed on one bus and place the speakers itself. That is
// the reference for where the engine puts its own virtual speakers: the two must give the same sound.

private struct SEBedProbe { var channel: Int }

private let seBedProbeCallback: AURenderCallback = { ref, _, ts, _, frames, io in
    guard let io else { return noErr }
    let channel = ref.assumingMemoryBound(to: SEBedProbe.self).pointee.channel
    for (k, b) in UnsafeMutableAudioBufferListPointer(io).enumerated() {
        guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
        for i in 0..<Int(frames) { p[i] = 0 }
        if k == channel, ts.pointee.mSampleTime == 0 { p[0] = 1 }
    }
    return noErr
}

public struct SpeakerPlacementCheck: Sendable {
    public struct Row: Sendable {
        public var layout: String
        public var name: String
        public var azimuth: Float
        public var elevation: Float
        /// Difference between the engine's speaker and Apple's own, relative to the signal (dB; below -100 = the same).
        public var mismatchDB: Float
    }
    public var rows: [Row]
    public var passed: Bool { !rows.isEmpty && rows.allSatisfy { $0.mismatchDB < -100 } }
}

public extension SpatialEngine {
    /// Compare every virtual speaker of the 7.1.4 and 9.1.6 layouts with Apple's own placement of that bed channel.
    static func speakerPlacementCheck(sampleRate: Double = 48000) throws -> SpeakerPlacementCheck {
        var rows: [SpeakerPlacementCheck.Row] = []
        for (title, tag) in [("7.1.4", kAudioChannelLayoutTag_Atmos_7_1_4), ("9.1.6", kAudioChannelLayoutTag_Atmos_9_1_6)] {
            let layout = SESpeakerLayout.forChannels(Int(tag & 0xFFFF))
            for (ch, sp) in layout.speakers.enumerated() where !sp.isLFE {
                let bed = try appleBedImpulse(tag: tag, channel: ch, sampleRate: sampleRate)
                let own = try binauralImpulse(azimuth: sp.azimuth, elevation: sp.elevation, sampleRate: sampleRate)
                var num: Float = 0, den: Float = 0
                for i in 0..<min(bed.0.count, own.0.count) {
                    let dl = bed.0[i] - own.0[i], dr = bed.1[i] - own.1[i]
                    num += dl * dl + dr * dr
                    den += bed.0[i] * bed.0[i] + bed.1[i] * bed.1[i]
                }
                rows.append(.init(layout: title, name: sp.name, azimuth: sp.azimuth, elevation: sp.elevation,
                                  mismatchDB: 10 * log10f(max(num, 1e-20) / max(den, 1e-20))))
            }
        }
        return SpeakerPlacementCheck(rows: rows)
    }

    /// Headphone impulse response (4096 frames) of one channel of a bed that Apple's renderer places itself.
    internal static func appleBedImpulse(tag: AudioChannelLayoutTag, channel: Int, sampleRate: Double) throws -> ([Float], [Float]) {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Mixer, componentSubType: kAudioUnitSubType_SpatialMixer,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw SpatialEngineError.unsupported("AUSpatialMixer component not found") }
        var instance: AudioUnit?
        try auCheck(AudioComponentInstanceNew(comp, &instance), "AudioComponentInstanceNew(AUSpatialMixer)")
        guard let unit = instance else { throw SpatialEngineError.unsupported("AUSpatialMixer instance is nil") }
        defer { AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) }
        let probe = UnsafeMutablePointer<SEBedProbe>.allocate(capacity: 1)
        probe.initialize(to: SEBedProbe(channel: channel))
        defer { probe.deallocate() }

        let input = kAudioUnitScope_Input, global = kAudioUnitScope_Global, block = 512
        try seAUSet(unit, kAudioUnitProperty_MaximumFramesPerSlice, global, 0, UInt32(block), "MaximumFramesPerSlice")
        try seAUSet(unit, kAudioUnitProperty_ElementCount, input, 0, UInt32(1), "ElementCount")
        try seAUSet(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, seFloatFormat(channels: 2, sampleRate: sampleRate), "StreamFormat(output)")
        try seAUSet(unit, SEMixerConst.propOutputType, global, 0, SEMixerConst.outputTypeHeadphones, "SpatialMixerOutputType")
        try seAUSet(unit, kAudioUnitProperty_StreamFormat, input, 0, seFloatFormat(channels: Int(tag & 0xFFFF), sampleRate: sampleRate), "StreamFormat(bed)")
        try seAUSet(unit, SEMixerConst.propSpatializationAlgorithm, input, 0, SEMixerConst.algorithmUseOutputType, "SpatializationAlgorithm")
        try seAUSet(unit, SEMixerConst.propSourceMode, input, 0, SEMixerConst.sourceModeAmbienceBed, "SpatialMixerSourceMode")
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = tag
        try seAUSet(unit, kAudioUnitProperty_AudioChannelLayout, input, 0, layout, "AudioChannelLayout(bed)")
        try seAUSet(unit, kAudioUnitProperty_SetRenderCallback, input, 0,
                    AURenderCallbackStruct(inputProc: seBedProbeCallback, inputProcRefCon: probe), "SetRenderCallback")
        try auCheck(AudioUnitInitialize(unit), "AudioUnitInitialize(AUSpatialMixer bed)")

        let l = UnsafeMutablePointer<Float>.allocate(capacity: block), r = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        defer { l.deallocate(); r.deallocate(); free(abl.unsafeMutablePointer) }
        var left: [Float] = [], right: [Float] = []
        var ts = AudioTimeStamp()
        ts.mFlags = .sampleTimeValid
        for b in 0..<8 {
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: l)
            abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: r)
            ts.mSampleTime = Float64(b * block)
            var flags = AudioUnitRenderActionFlags()
            try auCheck(AudioUnitRender(unit, &flags, &ts, 0, UInt32(block), abl.unsafeMutablePointer), "AudioUnitRender(AUSpatialMixer bed)")
            left.append(contentsOf: UnsafeBufferPointer(start: l, count: block))
            right.append(contentsOf: UnsafeBufferPointer(start: r, count: block))
        }
        return (left, right)
    }
}
