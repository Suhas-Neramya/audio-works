import AudioToolbox
import CoreAudio
import Darwin
import Foundation

// MARK: - Per-app process tap
//
// Capture: a private process tap (stereo mixdown of every process whose bundle ID matches, muted while
// tapped) inside a private aggregate whose only sub-device is the clock master output; an IOProc on that
// aggregate writes the tap into the render core's ring buffer.
// Playback: the regular output path (one AUHAL on the output, or the multi-output aggregate) reads the ring
// (varispeed drift compensation, as for the loopback source), so every OutputTarget feature applies.
//
// The tap follows the process list: when matching processes come or go it updates the tap's process list
// in place (kAudioTapPropertyDescription), or rebuilds the tap if that fails. With no matching process the
// engine keeps running silently. All objects are per instance (UUID-named), so several engines coexist.

struct SETapCaptureState {
    var ring: UnsafeMutablePointer<SERingState>?
    var bufs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>   // 2 channels
    var abl: UnsafeMutablePointer<AudioBufferList>                // 2 mono buffers -> bufs
    var maxFrames: Int
    var tapIndex: Int
    var drops: Int64
    var callbacks: Int64
    var nonZero: Int32
}

/// IOProc of the tap aggregate: deinterleave the tap stream, append it to the ring, output silence.
let seTapCaptureIOProc: AudioDeviceIOProc = { _, _, inInput, _, outOutput, _, clientData in
    guard let clientData else { return noErr }
    let c = clientData.assumingMemoryBound(to: SETapCaptureState.self)
    let outABL = UnsafeMutableAudioBufferListPointer(outOutput)
    for b in 0..<outABL.count { if let d = outABL[b].mData { memset(d, 0, Int(outABL[b].mDataByteSize)) } }
    let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
    let idx = c.pointee.tapIndex
    guard idx < inABL.count, let d = inABL[idx].mData else { return noErr }
    c.pointee.callbacks += 1
    let nch = max(1, Int(inABL[idx].mNumberChannels))
    let frames = Int(inABL[idx].mDataByteSize) / (4 * nch)
    if frames <= 0 { return noErr }
    if frames > c.pointee.maxFrames { c.pointee.drops += 1; return noErr }
    let src = d.assumingMemoryBound(to: Float.self)
    let l = c.pointee.bufs[0], r = c.pointee.bufs[1]
    var any = false
    for i in 0..<frames {
        let a = src[i * nch]
        let b = nch > 1 ? src[i * nch + 1] : a
        l[i] = a; r[i] = b
        if a != 0 || b != 0 { any = true }
    }
    if any { c.pointee.nonZero = 1 }
    let abl = UnsafeMutableAudioBufferListPointer(c.pointee.abl)
    for ch in 0..<2 {
        abl[ch].mNumberChannels = 1
        abl[ch].mDataByteSize = UInt32(frames * 4)
        abl[ch].mData = UnsafeMutableRawPointer(c.pointee.bufs[ch])
    }
    if let ring = c.pointee.ring, !seRingWrite(ring, abl, frames) { c.pointee.drops += 1 }
    return noErr
}

@available(macOS 14.2, *)
final class SEProcessTapPath: SEPath {
    let channels = 2
    let sampleRate: Double
    let bundleIDs: [String]
    private let out: SEOutputSpec
    private let clockUID: String
    private var output: SEHALOutputUnit?
    private let capture: UnsafeMutablePointer<SETapCaptureState>
    private let maxFrames = 4096
    private let token = UUID().uuidString
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var tapDescription: CATapDescription?
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var captureRunning = false
    private var outputRunning = false
    private var wantRunning = false
    private var tapped: [AudioObjectID] = []
    private var listener: PropertyListener?
    private(set) var notes: [String] = []
    private var lastError: String?

    init(bundleIDs: [String], output: SEOutputSpec, clockUID: String) throws {
        guard !bundleIDs.isEmpty else { throw SpatialEngineError.unsupported("Process tap: no bundle IDs") }
        self.bundleIDs = bundleIDs
        out = output
        self.clockUID = clockUID
        let rate = SEHAL.nominalRate(AudioObject.deviceID(forUID: clockUID))
        sampleRate = rate > 0 ? rate : 48000
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        let bufs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)
        for i in 0..<2 {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: maxFrames)
            p.initialize(repeating: 0, count: maxFrames)
            bufs[i] = p
            abl[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(maxFrames * 4), mData: UnsafeMutableRawPointer(p))
        }
        capture = UnsafeMutablePointer<SETapCaptureState>.allocate(capacity: 1)
        capture.initialize(to: SETapCaptureState(ring: nil, bufs: bufs, abl: abl.unsafeMutablePointer, maxFrames: maxFrames,
                                                 tapIndex: 0, drops: 0, callbacks: 0, nonZero: 0))
    }

    var extraOverruns: Int { Int(capture.pointee.drops) }

    /// Process objects whose bundle ID equals one of `bundleIDs` or extends it ("com.google.Chrome" also
    /// matches "com.google.Chrome.helper..."). This process is never tapped.
    func matchingProcesses() -> [AudioObjectID] {
        let me = getpid()
        return AudioProcesses.list().filter { p in
            p.pid != me && bundleIDs.contains { p.bundleID == $0 || p.bundleID.hasPrefix($0 + ".") }
        }.map(\.objectID).sorted()
    }

    func attach(core: SERenderCore) throws {
        let clockID = AudioObject.deviceID(forUID: clockUID)
        let outRate = SEHAL.nominalRate(out.deviceID)
        let outFrames = Int(Double(SEHAL.bufferFrames(out.deviceID)) * (outRate > 0 ? sampleRate / outRate : 1))
        let target = max(2 * max(SEHAL.bufferFrames(clockID), outFrames) + 256, 512)
        core.attachRing(capacityFrames: max(16384, target * 8), targetFill: target)
        capture.pointee.ring = core.state.pointee.ring
        output = try SEHALOutputUnit(deviceID: out.deviceID, clientRate: sampleRate, channels: out.channels,
                                     refCon: UnsafeMutableRawPointer(core.state))
        listener = try? PropertyListener(object: AudioObject.system,
                                         address: AudioObjectPropertyAddress(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
            self?.processesChanged()
        }
        let procs = matchingProcesses()
        if !procs.isEmpty { try buildTap(procs) }
    }

    private func buildTap(_ procs: [AudioObjectID]) throws {
        let desc = CATapDescription(stereoMixdownOfProcesses: procs)
        desc.name = SpatialBridgeIDs.tapAggregatePrefix + "App." + token
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        try caCheck(AudioHardwareCreateProcessTap(desc, &tap), "AudioHardwareCreateProcessTap(app)")
        var agg = AudioObjectID(kAudioObjectUnknown)
        do {
            let tapUID = try AudioObject.getString(tap, AudioObjectPropertyAddress(kAudioTapPropertyUID))
            let format = try AudioObject.get(tap, AudioObjectPropertyAddress(kAudioTapPropertyFormat), default: AudioStreamBasicDescription())
            if format.mFormatID != kAudioFormatLinearPCM || (format.mFormatFlags & kAudioFormatFlagIsFloat) == 0 || format.mBitsPerChannel != 32 {
                throw SpatialEngineError.unsupported("Unexpected app tap format (expect Float32): \(format)")
            }
            let dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Audio Works App Tap",
                kAudioAggregateDeviceUIDKey: SpatialBridgeIDs.tapAggregatePrefix + "App.Aggregate." + token + "." + UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: clockUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: clockUID]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true,
                                                  kAudioSubTapDriftCompensationQualityKey: kAudioSubDeviceDriftCompensationMaxQuality]],
            ]
            try caCheck(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice(app tap)")
            // Input streams: the clock device's own (if any) first, then the tap.
            let clockID = AudioObject.deviceID(forUID: clockUID)
            capture.pointee.tapIndex = SEHAL.streamCount(clockID, input: true)
            var proc: AudioDeviceIOProcID?
            try caCheck(AudioDeviceCreateIOProcID(agg, seTapCaptureIOProc, UnsafeMutableRawPointer(capture), &proc),
                        "AudioDeviceCreateIOProcID(app tap)")
            procID = proc
            aggregateID = agg
            tapID = tap
            tapDescription = desc
            tapped = procs
            limitStreamUsage()
            let aggRate = SEHAL.nominalRate(agg)
            if aggRate > 0 && aggRate != sampleRate {
                notes.append("App tap runs at \(Int(aggRate)) Hz, render at \(Int(sampleRate)) Hz.")
            }
        } catch {
            if agg != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(agg) }
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
        if wantRunning { try startCapture() }
    }

    /// Our IOProc needs only the tap stream: disable the clock device's own input and output streams.
    private func limitStreamUsage() {
        guard let procID else { return }
        func set(_ scope: AudioObjectPropertyScope, enabledIndex: Int?) {
            let n = SEHAL.streamCount(aggregateID, input: scope == kAudioObjectPropertyScopeInput)
            guard n > 0 else { return }
            let size = MemoryLayout<UnsafeMutableRawPointer>.size + 4 + 4 * n
            let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
            defer { raw.deallocate() }
            raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
            raw.storeBytes(of: UInt32(n), toByteOffset: 8, as: UInt32.self)
            for i in 0..<n { raw.storeBytes(of: UInt32(i == enabledIndex ? 1 : 0), toByteOffset: 12 + 4 * i, as: UInt32.self) }
            var addr = AudioObjectPropertyAddress(kAudioDevicePropertyIOProcStreamUsage, scope)
            _ = AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, UInt32(size), raw)
        }
        set(kAudioObjectPropertyScopeInput, enabledIndex: capture.pointee.tapIndex)
        set(kAudioObjectPropertyScopeOutput, enabledIndex: nil)
    }

    private func startCapture() throws {
        guard let procID, !captureRunning else { return }
        try caCheck(AudioDeviceStart(aggregateID, procID), "AudioDeviceStart(app tap)")
        captureRunning = true
    }

    private func stopCapture() {
        guard let procID, captureRunning else { return }
        AudioDeviceStop(aggregateID, procID)
        captureRunning = false
    }

    private func destroyTap() {
        stopCapture()
        if let procID, aggregateID != kAudioObjectUnknown { AudioDeviceDestroyIOProcID(aggregateID, procID) }
        procID = nil
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
        tapDescription = nil
        tapped = []
    }

    /// Matching processes changed (app launched / quit, helper spawned): follow them.
    private func processesChanged() {
        guard output != nil else { return }
        let procs = matchingProcesses()
        if procs == tapped { return }
        if procs.isEmpty { debugLog("no matching process; tap removed"); destroyTap(); return }
        if tapID != kAudioObjectUnknown, let desc = tapDescription {
            desc.processes = procs
            var addr = AudioObjectPropertyAddress(kAudioTapPropertyDescription)
            var ref = Unmanaged.passUnretained(desc)
            let st = AudioObjectSetPropertyData(tapID, &addr, 0, nil, UInt32(MemoryLayout<Unmanaged<CATapDescription>>.size), &ref)
            if st == noErr { tapped = procs; debugLog("tap process list updated in place: \(procs)"); return }
            debugLog("tap description update failed (\(CoreAudioError.fourCC(st))); rebuilding")
        }
        debugLog("rebuilding tap for \(procs)")
        destroyTap()
        do { try buildTap(procs) } catch { lastError = "App tap rebuild failed: \(error)" }
    }

    func start() throws {
        wantRunning = true
        if !outputRunning { try output?.start(); outputRunning = true }
        try startCapture()
    }

    func pause() {
        wantRunning = false
        output?.stop()
        outputRunning = false
        stopCapture()
    }

    func resume() throws { try start() }

    func teardown() {
        pause()
        listener?.cancel()
        listener = nil
        destroyTap()
        output = nil
    }

    private func debugLog(_ s: String) {
        guard ProcessInfo.processInfo.environment["SB_ENGINE_DEBUG"] != nil else { return }
        FileHandle.standardError.write(("[engine] app tap: " + s + "\n").data(using: .utf8)!)
    }

    /// Status: what is being tapped right now.
    var liveNotice: String? {
        tapped.isEmpty ? "Waiting for \(bundleIDs.joined(separator: ", ")) to play audio (not running)." : nil
    }

    func diagnostic(core: SERenderCore, runningFor: TimeInterval) -> String? {
        if let lastError { return lastError }
        if runningFor > 3, !tapped.isEmpty, capture.pointee.callbacks > 0, capture.pointee.nonZero == 0 {
            let playing = AudioProcesses.list().contains { tapped.contains($0.objectID) && $0.isRunningOutput }
            if playing {
                return "App tap delivers only digital silence while the app is playing: \"System Audio Recording\" permission is "
                    + "probably missing for this app/terminal (System Settings > Privacy & Security > Screen & System Audio Recording)."
            }
        }
        return nil
    }

    deinit {
        teardown()
        let c = capture.pointee
        for i in 0..<2 { c.bufs[i].deallocate() }
        c.bufs.deallocate()
        free(c.abl)
        capture.deallocate()
    }
}
