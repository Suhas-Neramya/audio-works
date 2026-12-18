import AudioToolbox
import CoreAudio
import Darwin
import Foundation

/// A source -> mixer -> headphones IO arrangement.
protocol SEPath: AnyObject {
    var sampleRate: Double { get }
    var channels: Int { get }
    /// Wire callbacks to the render core (allocates any extra RT state).
    func attach(core: SERenderCore) throws
    func start() throws
    func pause()
    func resume() throws
    func teardown()
    /// Extra counters (capture drops etc.).
    var extraOverruns: Int { get }
    /// Path-specific diagnostic, e.g. TCC hints.
    func diagnostic(core: SERenderCore, runningFor: TimeInterval) -> String?
    /// Informational notes gathered during setup.
    var notes: [String] { get }
    /// Per-channel AudioChannelLabels of the source, if known (decides the speaker positions).
    var channelLabels: [AudioChannelLabel]? { get }
    /// Current non-fatal state worth showing (e.g. "waiting for the app"), polled with the status.
    var liveNotice: String? { get }
}

extension SEPath {
    var extraOverruns: Int { 0 }
    var notes: [String] { [] }
    var channelLabels: [AudioChannelLabel]? { nil }
    var liveNotice: String? { nil }
    func diagnostic(core: SERenderCore, runningFor: TimeInterval) -> String? { nil }
}

/// Where a path plays: a device (a physical output or the private multi-output aggregate) and the
/// number of channels the render callback provides (2 for the legacy stereo output; the device's channel
/// count, or 1 for a mono device, in multi-output mode).
struct SEOutputSpec {
    var deviceID: AudioObjectID
    var channels: Int

    static func device(uid: String, channels: Int = 2) throws -> SEOutputSpec {
        let id = AudioObject.deviceID(forUID: uid)
        guard id != kAudioObjectUnknown else { throw SpatialEngineError.deviceNotFound(uid) }
        return SEOutputSpec(deviceID: id, channels: channels)
    }
}

// MARK: - AUHAL output (headphones)

/// Pull source (test generator or ring), render, write.
let seRenderBlock: SEOutputPull = { refCon, frames, out in
    let s = refCon.assumingMemoryBound(to: SERenderState.self)
    let n = min(frames, s.pointee.maxFrames)
    if let t = s.pointee.test {
        seGenerateTest(s, t, n)
    } else if let r = s.pointee.ring {
        seRingReadIntoInputs(s, r, n)
    } else {
        seZeroInputs(s, n)
    }
    seProcess(s, n)
    seWriteOutput(s, n, UnsafeMutableAudioBufferListPointer(out))
}

/// Output AUHAL render callback, render rate = device rate.
let seHALOutputCallback: AURenderCallback = { refCon, _, ts, _, frames, ioData in
    refCon.assumingMemoryBound(to: SERenderState.self).pointee.outHostTime = ts.pointee.mHostTime
    if let ioData { seRenderBlock(refCon, Int(frames), ioData) }
    return noErr
}

/// Output AUHAL render callback with sample-rate conversion (refCon = SEOutputResamplerState).
let seHALResampledOutputCallback: AURenderCallback = { refCon, _, ts, _, frames, ioData in
    if let ioData {
        refCon.assumingMemoryBound(to: SEOutputResamplerState.self).pointee.ctx
            .assumingMemoryBound(to: SERenderState.self).pointee.outHostTime = ts.pointee.mHostTime
        seResampleOutput(refCon.assumingMemoryBound(to: SEOutputResamplerState.self), Int(frames), UnsafeMutableAudioBufferListPointer(ioData))
    }
    return noErr
}

final class SEHALOutputUnit {
    let unit: AudioUnit
    private var initialized = false
    private var running = false
    private let resampler: SEOutputResampler?

    /// `clientRate`: the rate the engine renders at; `SEOutputResampler` converts to the device rate.
    init(deviceID: AudioObjectID, clientRate: Double, channels: Int = 2, refCon: UnsafeMutableRawPointer) throws {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw SpatialEngineError.unsupported("AUHAL not found") }
        var instance: AudioUnit?
        try auCheck(AudioComponentInstanceNew(comp, &instance), "AudioComponentInstanceNew(AUHAL output)")
        guard let unit = instance else { throw SpatialEngineError.unsupported("AUHAL instance nil") }
        self.unit = unit
        let deviceRate = SEHAL.nominalRate(deviceID)
        resampler = deviceRate > 0 && deviceRate != clientRate
            ? SEOutputResampler(inputRate: clientRate, outputRate: deviceRate, channels: channels, pull: seRenderBlock, ctx: refCon) : nil
        do {
            // If the device changes rate while running, AUHAL bridges the difference until the next restart.
            try seAUSet(unit, kAudioUnitProperty_RenderQuality, kAudioUnitScope_Global, 0, UInt32(127), "RenderQuality")
            try seAUSet(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(0), "EnableIO(input=0)")
            try seAUSet(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(1), "EnableIO(output=1)")
            try seAUSet(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, deviceID, "CurrentDevice(output)")
            try seAUSet(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(4096), "MaximumFramesPerSlice")
            try seAUSet(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                        seFloatFormat(channels: max(channels, 1), sampleRate: resampler == nil ? clientRate : deviceRate), "StreamFormat(output client)")
            let cb = resampler.map { AURenderCallbackStruct(inputProc: seHALResampledOutputCallback, inputProcRefCon: UnsafeMutableRawPointer($0.state)) }
                ?? AURenderCallbackStruct(inputProc: seHALOutputCallback, inputProcRefCon: refCon)
            try seAUSet(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, cb, "SetRenderCallback(output)")
            try auCheck(AudioUnitInitialize(unit), "AudioUnitInitialize(AUHAL output)")
            initialized = true
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    func start() throws {
        guard !running else { return }
        try auCheck(AudioOutputUnitStart(unit), "AudioOutputUnitStart(output)")
        running = true
    }

    func stop() {
        guard running else { return }
        AudioOutputUnitStop(unit)
        running = false
    }

    deinit {
        stop()
        if initialized { AudioUnitUninitialize(unit) }
        AudioComponentInstanceDispose(unit)
    }
}

// MARK: - Test signal path

final class SETestSignalPath: SEPath {
    let channels: Int
    let sampleRate: Double
    let channelLabels: [AudioChannelLabel]?
    private let out: SEOutputSpec
    private var output: SEHALOutputUnit?
    private let stereoLeadSeconds: Double

    init(channels: Int, labels: [AudioChannelLabel]? = nil, stereoLeadSeconds: Double = 0, output: SEOutputSpec) throws {
        self.stereoLeadSeconds = stereoLeadSeconds
        guard (1...32).contains(channels) else { throw SpatialEngineError.unsupported("Test signal channels must be 1...32") }
        if let labels, labels.count != channels { throw SpatialEngineError.unsupported("Test signal: label count != channels") }
        channelLabels = labels
        out = output
        self.channels = channels
        let rate = SEHAL.nominalRate(output.deviceID)
        sampleRate = rate > 0 ? rate : 48000
    }

    func attach(core: SERenderCore) throws {
        core.attachTestSignal(stereoLeadSeconds: stereoLeadSeconds)
        output = try SEHALOutputUnit(deviceID: out.deviceID, clientRate: sampleRate, channels: out.channels,
                                     refCon: UnsafeMutableRawPointer(core.state))
    }

    func start() throws { try output?.start() }
    func pause() { output?.stop() }
    func resume() throws { try output?.start() }
    func teardown() { output?.stop(); output = nil }
}

// MARK: - Loopback / generic input device path

struct SECaptureState {
    var unit: AudioUnit?
    var abl: UnsafeMutablePointer<AudioBufferList>
    var bufs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    var channels: Int
    var maxFrames: Int
    var flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>
    var ring: UnsafeMutablePointer<SERingState>?
    var drops: Int64
    var renderErrors: Int64
    var lastStatus: OSStatus
}

let seHALInputCallback: AURenderCallback = { refCon, _, ts, bus, frames, _ in
    let c = refCon.assumingMemoryBound(to: SECaptureState.self)
    guard let unit = c.pointee.unit else { return noErr }
    let n = Int(frames)
    if n > c.pointee.maxFrames { c.pointee.drops += 1; return noErr }
    let abl = UnsafeMutableAudioBufferListPointer(c.pointee.abl)
    for i in 0..<c.pointee.channels {
        abl[i].mNumberChannels = 1
        abl[i].mDataByteSize = UInt32(n * 4)
        abl[i].mData = UnsafeMutableRawPointer(c.pointee.bufs[i])
    }
    c.pointee.flags.pointee = []
    let st = AudioUnitRender(unit, c.pointee.flags, ts, bus, frames, c.pointee.abl)
    if st != noErr {
        c.pointee.renderErrors += 1
        c.pointee.lastStatus = st
        return noErr
    }
    if let r = c.pointee.ring, !seRingWrite(r, abl, n) { c.pointee.drops += 1 }
    return noErr
}

final class SELoopbackPath: SEPath {
    let channels: Int
    let sampleRate: Double
    private let inputID: AudioObjectID
    private let outputID: AudioObjectID
    private let outputChannels: Int
    private var inputUnit: AudioUnit?
    private var inputInitialized = false
    private var inputRunning = false
    private var output: SEHALOutputUnit?
    private let capture: UnsafeMutablePointer<SECaptureState>
    private let maxFrames = 4096
    private(set) var notes: [String] = []
    private(set) var channelLabels: [AudioChannelLabel]?

    init(inputUID: String, output: SEOutputSpec) throws {
        inputID = AudioObject.deviceID(forUID: inputUID)
        guard inputID != kAudioObjectUnknown else { throw SpatialEngineError.deviceNotFound(inputUID) }
        outputID = output.deviceID
        outputChannels = output.channels
        let ch = SEHAL.channelCount(inputID, input: true)
        guard ch > 0 else { throw SpatialEngineError.unsupported("Device \(inputUID) has no input channels") }
        channels = ch
        if let labels = SEHAL.channelLabels(inputID, input: true), labels.count == ch { channelLabels = labels }

        // Run at whatever rate the Audio Works device is set to (Audio MIDI Setup, Apple Music or the
        // app's Settings): never override the user's choice. If the headphones run at a different
        // rate, SEOutputResampler converts the rendered output.
        let outRate = SEHAL.nominalRate(outputID)
        let inRate = SEHAL.nominalRate(inputID)
        sampleRate = inRate > 0 ? inRate : 48000
        if outRate > 0 && outRate != sampleRate {
            notes.append("Rendered at \(Int(sampleRate)) Hz, converted to the headphones' \(Int(outRate)) Hz.")
        }

        let abl = AudioBufferList.allocate(maximumBuffers: ch)
        let bufs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: ch)
        for i in 0..<ch {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            p.initialize(repeating: 0, count: maxFrames)
            bufs[i] = p
            abl[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4), mData: UnsafeMutableRawPointer(p))
        }
        let flags = UnsafeMutablePointer<AudioUnitRenderActionFlags>.allocate(capacity: 1)
        flags.initialize(to: [])
        capture = UnsafeMutablePointer<SECaptureState>.allocate(capacity: 1)
        capture.initialize(to: SECaptureState(unit: nil, abl: abl.unsafeMutablePointer, bufs: bufs, channels: ch, maxFrames: maxFrames,
                                              flags: flags, ring: nil, drops: 0, renderErrors: 0, lastStatus: noErr))
    }

    var extraOverruns: Int { Int(capture.pointee.drops) }

    func attach(core: SERenderCore) throws {
        // Output callbacks request frames at the *input* rate (the resampler pulls that many), so scale its buffer size.
        let outRate = SEHAL.nominalRate(outputID)
        let outFramesAtInputRate = Int(Double(SEHAL.bufferFrames(outputID)) * (outRate > 0 ? sampleRate / outRate : 1))
        let target = max(2 * max(SEHAL.bufferFrames(inputID), outFramesAtInputRate) + 256, 512)
        core.attachRing(capacityFrames: max(16384, target * 8), targetFill: target)
        capture.pointee.ring = core.state.pointee.ring

        // Input AUHAL
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw SpatialEngineError.unsupported("AUHAL not found") }
        var instance: AudioUnit?
        try auCheck(AudioComponentInstanceNew(comp, &instance), "AudioComponentInstanceNew(AUHAL input)")
        guard let unit = instance else { throw SpatialEngineError.unsupported("AUHAL instance nil") }
        inputUnit = unit
        try seAUSet(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1), "EnableIO(input=1)")
        try seAUSet(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0), "EnableIO(output=0)")
        try seAUSet(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, inputID, "CurrentDevice(input)")
        try seAUSet(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(maxFrames), "MaximumFramesPerSlice(input)")
        // Client side of the input element: N-ch non-interleaved float at the device rate (AUHAL input does no SRC).
        try seAUSet(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                    seFloatFormat(channels: channels, sampleRate: sampleRate), "StreamFormat(input client)")
        let cb = AURenderCallbackStruct(inputProc: seHALInputCallback, inputProcRefCon: UnsafeMutableRawPointer(capture))
        try seAUSet(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, cb, "SetInputCallback")
        try auCheck(AudioUnitInitialize(unit), "AudioUnitInitialize(AUHAL input)")
        inputInitialized = true
        capture.pointee.unit = unit

        output = try SEHALOutputUnit(deviceID: outputID, clientRate: sampleRate, channels: outputChannels,
                                     refCon: UnsafeMutableRawPointer(core.state))
    }

    func start() throws {
        // Output first: it outputs silence until the ring is primed, so start-up never counts as an overrun.
        try output?.start()
        if let u = inputUnit, !inputRunning {
            try auCheck(AudioOutputUnitStart(u), "AudioOutputUnitStart(input)")
            inputRunning = true
        }
    }

    func pause() {
        output?.stop()
        if let u = inputUnit, inputRunning { AudioOutputUnitStop(u); inputRunning = false }
    }

    func resume() throws { try start() }

    func teardown() {
        pause()
        output = nil
        if let u = inputUnit {
            capture.pointee.unit = nil
            if inputInitialized { AudioUnitUninitialize(u) }
            AudioComponentInstanceDispose(u)
        }
        inputUnit = nil
        inputInitialized = false
    }

    func diagnostic(core: SERenderCore, runningFor: TimeInterval) -> String? {
        if capture.pointee.renderErrors > 0 {
            return "Input render failed: \(CoreAudioError.fourCC(capture.pointee.lastStatus)) (\(capture.pointee.renderErrors)x)"
        }
        if runningFor > 3, core.state.pointee.inputNonZero == 0 {
            return "Input device delivers only silence (nothing playing, or microphone permission missing for a physical input)."
        }
        return nil
    }

    deinit {
        teardown()
        let c = capture.pointee
        for i in 0..<c.channels { c.bufs[i].deallocate() }
        c.bufs.deallocate()
        free(c.abl)
        c.flags.deallocate()
        capture.deallocate()
    }
}
