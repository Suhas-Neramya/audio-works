import CoreAudio
import Darwin
import Foundation

/// Private aggregate of several physical outputs used for multi-output playback. The clock master is the
/// main sub-device; every other sub-device gets drift compensation. Destroyed on `destroy()` / deinit.
final class SEMultiOutputDevice {
    private(set) var id: AudioObjectID
    let uid: String
    /// Per sub-device in aggregate channel order: UID, first output channel, output channel count.
    let layout: [(uid: String, offset: Int, count: Int)]
    let totalChannels: Int
    let sampleRate: Double
    private(set) var notes: [String] = []

    init(targetUIDs: [String], masterUID: String) throws {
        precondition(!targetUIDs.isEmpty)
        let ordered = [masterUID] + targetUIDs.filter { $0 != masterUID }
        uid = SpatialBridgeIDs.multiAggregatePrefix + UUID().uuidString
        let subs: [[String: Any]] = ordered.map { u in
            // Drift-compensating SRC at maximum quality (the default is a cheaper, audibly duller one).
            [kAudioSubDeviceUIDKey: u, kAudioSubDeviceDriftCompensationKey: u == masterUID ? 0 : 1,
             kAudioSubDeviceDriftCompensationQualityKey: kAudioSubDeviceDriftCompensationMaxQuality]
        }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Audio Works Multi-Output",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceMainSubDeviceKey: masterUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: subs,
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        try caCheck(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "AudioHardwareCreateAggregateDevice(multi-output)")
        id = agg

        // The HAL fills in the composition asynchronously: wait for every sub-device's output channels.
        let expected = ordered.reduce(0) { $0 + SEHAL.channelCount(AudioObject.deviceID(forUID: $1), input: false) }
        for _ in 0..<100 where SEHAL.channelCount(agg, input: false) < expected { usleep(10_000) }

        // Run the aggregate at the clock master's rate (all sub-devices follow; drift compensation SRCs).
        let masterRate = SEHAL.nominalRate(AudioObject.deviceID(forUID: masterUID))
        if masterRate > 0, SEHAL.nominalRate(agg) != masterRate {
            _ = try? AudioObject.set(agg, AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate), Float64(masterRate))
            for _ in 0..<50 where SEHAL.nominalRate(agg) != masterRate { usleep(10_000) }
        }
        sampleRate = SEHAL.nominalRate(agg)

        // Channel layout from the active sub-device list (aggregate channels follow its order).
        let active = (try? AudioObject.getArray(agg, AudioObjectPropertyAddress(kAudioAggregateDevicePropertyActiveSubDeviceList),
                                                of: AudioObjectID.self)) ?? []
        var map: [(String, Int, Int)] = []
        var offset = 0
        for dev in active {
            let n = SEHAL.channelCount(dev, input: false)
            map.append((SEHAL.uid(dev), offset, n))
            offset += n
        }
        layout = map
        totalChannels = SEHAL.channelCount(agg, input: false)
        if offset != totalChannels {
            notes.append("Multi-output aggregate reports \(totalChannels) output channels, sub-devices \(offset).")
        }
        for u in ordered where !map.contains(where: { $0.0 == u }) {
            notes.append("Output \(SEHAL.name(AudioObject.deviceID(forUID: u))) could not join the multi-output device.")
        }
        if totalChannels == 0 || map.isEmpty {
            destroy()
            throw SpatialEngineError.unsupported("Multi-output aggregate has no output channels")
        }
    }

    func destroy() {
        if id != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(id) }
        id = AudioObjectID(kAudioObjectUnknown)
    }

    deinit { destroy() }
}
