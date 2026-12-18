import AudioToolbox
import CoreAudio
import Darwin
import Foundation

/// IOProc of the private tap+headphones aggregate: input = tapped mix, output = headphones.
let seTapIOProc: AudioDeviceIOProc = { _, _, inInput, _, outOutput, _, clientData in
    guard let clientData else { return noErr }
    let s = clientData.assumingMemoryBound(to: SERenderState.self)
    let inABL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInput))
    let outABL = UnsafeMutableAudioBufferListPointer(outOutput)
    var frames = 0
    if outABL.count > 0 {
        frames = Int(outABL[0].mDataByteSize) / (4 * max(1, Int(outABL[0].mNumberChannels)))
    }
    let idx = s.pointee.tapBufferIndex
    let channels = s.pointee.channels
    if idx < inABL.count, let d = inABL[idx].mData {
        let nch = max(1, Int(inABL[idx].mNumberChannels))
        let inFrames = Int(inABL[idx].mDataByteSize) / (4 * nch)
        if frames == 0 { frames = inFrames }
        frames = min(frames, s.pointee.maxFrames)
        let src = d.assumingMemoryBound(to: Float.self)
        let n = min(inFrames, frames)
        for c in 0..<channels {
            let dst = s.pointee.inBuf[c]
            if c < nch {
                for i in 0..<n { dst[i] = src[i * nch + c] }
            } else {
                for i in 0..<n { dst[i] = 0 }
            }
            if n < frames { (dst + n).update(repeating: 0, count: frames - n) }
        }
        if n < frames { s.pointee.underruns += 1 }
    } else {
        frames = min(frames, s.pointee.maxFrames)
        seZeroInputs(s, frames)
        s.pointee.underruns += 1
    }
    if frames == 0 { return noErr }
    seProcess(s, frames)
    seWriteOutput(s, frames, outABL)
    return noErr
}

enum SETapCleanup {
    static let prefix = "SpatialBridge.Tap."

    /// Runs `destroyLeftovers` once per process (later engines must not destroy a running engine's objects).
    @available(macOS 14.2, *)
    static let once: Void = { destroyLeftovers() }()

    /// Destroy taps / aggregates left over from an earlier run of this process family.
    @available(macOS 14.2, *)
    static func destroyLeftovers() {
        let taps = (try? AudioObject.getArray(AudioObject.system, AudioObjectPropertyAddress(kAudioHardwarePropertyTapList),
                                              of: AudioObjectID.self)) ?? []
        for tap in taps {
            var addr = AudioObjectPropertyAddress(kAudioTapPropertyDescription)
            var size = UInt32(MemoryLayout<Unmanaged<CATapDescription>?>.size)
            var value: Unmanaged<CATapDescription>?
            guard AudioObjectGetPropertyData(tap, &addr, 0, nil, &size, &value) == noErr, let desc = value?.takeRetainedValue() else { continue }
            if desc.name.hasPrefix(prefix) { AudioHardwareDestroyProcessTap(tap) }
        }
        for dev in SEHAL.allDeviceIDs() where SEHAL.uid(dev).hasPrefix(prefix) {
            AudioHardwareDestroyAggregateDevice(dev)
        }
    }
}

/// Source A: process tap of everything playing to the headphones, rendered back to the headphones
/// through one private aggregate device (tap as input, headphones as output) and one IOProc.
@available(macOS 14.2, *)
final class SESystemTapPath: SEPath {
    let channels: Int
    let sampleRate: Double
    private(set) var notes: [String] = []
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var running = false
    private let tapBufferIndex: Int
    private let debug = ProcessInfo.processInfo.environment["SB_ENGINE_DEBUG"] != nil

    init(outputUID: String) throws {
        let outputID = AudioObject.deviceID(forUID: outputUID)
        guard outputID != kAudioObjectUnknown else { throw SpatialEngineError.deviceNotFound(outputUID) }
        _ = SETapCleanup.once

        let token = UUID().uuidString
        let description = CATapDescription(excludingProcesses: SESystemTapPath.ownProcessObjects(),
                                           deviceUID: outputUID, stream: 0)
        description.name = SETapCleanup.prefix + token
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        var tap = AudioObjectID(kAudioObjectUnknown)
        try caCheck(AudioHardwareCreateProcessTap(description, &tap), "AudioHardwareCreateProcessTap")
        tapID = tap
        var createdAggregate = AudioObjectID(kAudioObjectUnknown)

        do {
            let tapUID = try AudioObject.getString(tap, AudioObjectPropertyAddress(kAudioTapPropertyUID))
            let format = try AudioObject.get(tap, AudioObjectPropertyAddress(kAudioTapPropertyFormat),
                                             default: AudioStreamBasicDescription())
            guard format.mChannelsPerFrame > 0 else { throw SpatialEngineError.unsupported("Tap reports 0 channels") }
            if format.mFormatID != kAudioFormatLinearPCM || (format.mFormatFlags & kAudioFormatFlagIsFloat) == 0
                || format.mBitsPerChannel != 32 {
                throw SpatialEngineError.unsupported("Unexpected tap format (expect Float32): \(format)")
            }
            channels = Int(format.mChannelsPerFrame)

            let aggUID = SETapCleanup.prefix + "Aggregate." + token
            let dict: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Audio Works Tap",
                kAudioAggregateDeviceUIDKey: aggUID,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]],
            ]
            var agg = AudioObjectID(kAudioObjectUnknown)
            try caCheck(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice")
            aggregateID = agg
            createdAggregate = agg

            // Input streams of the aggregate: those of the sub-device first, then the tap.
            tapBufferIndex = SEHAL.streamCount(outputID, input: true)
            let rate = SEHAL.nominalRate(agg)
            sampleRate = rate > 0 ? rate : format.mSampleRate
            if format.mSampleRate != sampleRate {
                notes.append("Tap rate \(format.mSampleRate) differs from device rate \(sampleRate)")
            }
            if debug {
                FileHandle.standardError.write(("[engine] tap \(tap) uid \(tapUID) fmt \(format.mSampleRate)Hz x\(format.mChannelsPerFrame) "
                    + "agg \(agg) rate \(sampleRate) inStreams \(SEHAL.streamCount(agg, input: true)) "
                    + "outStreams \(SEHAL.streamCount(agg, input: false)) tapIndex \(tapBufferIndex)\n").data(using: .utf8)!)
            }
        } catch {
            if createdAggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(createdAggregate) }
            AudioHardwareDestroyProcessTap(tap)
            throw error
        }
    }

    static func ownProcessObjects() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let st = AudioObjectGetPropertyData(AudioObject.system, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
        return (st == noErr && obj != kAudioObjectUnknown) ? [obj] : []
    }

    func attach(core: SERenderCore) throws {
        core.state.pointee.tapBufferIndex = tapBufferIndex
        var proc: AudioDeviceIOProcID?
        try caCheck(AudioDeviceCreateIOProcID(aggregateID, seTapIOProc, UnsafeMutableRawPointer(core.state), &proc),
                    "AudioDeviceCreateIOProcID(aggregate)")
        procID = proc
        disableNonTapInputStreams()
    }

    /// If the headphones also have input streams (headset mic), turn them off for our IOProc so we
    /// neither waste cycles nor trigger microphone access.
    private func disableNonTapInputStreams() {
        guard let procID, tapBufferIndex > 0 else { return }
        let n = SEHAL.streamCount(aggregateID, input: true)
        guard n > tapBufferIndex else { return }
        let size = MemoryLayout<UnsafeMutableRawPointer>.size + 4 + 4 * n
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(procID, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(n), toByteOffset: 8, as: UInt32.self)
        for i in 0..<n { raw.storeBytes(of: UInt32(i == tapBufferIndex ? 1 : 0), toByteOffset: 12 + 4 * i, as: UInt32.self) }
        var addr = AudioObjectPropertyAddress(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let st = AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, UInt32(size), raw)
        if st != noErr { notes.append("IOProcStreamUsage failed: \(CoreAudioError.fourCC(st))") }
    }

    func start() throws {
        guard let procID, !running else { return }
        try caCheck(AudioDeviceStart(aggregateID, procID), "AudioDeviceStart(aggregate)")
        running = true
    }

    func pause() {
        guard let procID, running else { return }
        AudioDeviceStop(aggregateID, procID)
        running = false
    }

    func resume() throws { try start() }

    func teardown() {
        pause()
        if let procID { AudioDeviceDestroyIOProcID(aggregateID, procID) }
        procID = nil
        destroyObjects()
    }

    private func destroyObjects() {
        if aggregateID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregateID) }
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    func diagnostic(core: SERenderCore, runningFor: TimeInterval) -> String? {
        if runningFor > 3, core.state.pointee.inputNonZero == 0 {
            return "System audio tap delivers only digital silence: either nothing is playing, or \"System Audio Recording\" "
                + "permission is missing for this app/terminal (System Settings > Privacy & Security > Screen & System Audio Recording)."
        }
        return nil
    }

    deinit { teardown() }
}
