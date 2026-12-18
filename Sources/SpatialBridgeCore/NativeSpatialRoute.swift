import CoreAudio
import Foundation

/// The "native" route: a public aggregate device whose main/clock sub-device is the Mac's built-in
/// speakers (a device macOS considers Spatial Audio capable) with the headphones as a second
/// sub-device, and the stereo pair mapped onto the headphones' channels.
///
/// macOS then lists it in the original Sound menu / Control Centre. Players that use the system
/// spatial pipeline (AVFoundation-based players such as IINA/mpv with the AVFoundation output)
/// render with Apple's own Spatial Audio renderer, and the output lands on the headphones.
///
/// Limitations (by design of macOS, not of this code): the system renderer believes it is driving the
/// built-in speakers, so it uses its speaker virtualizer rather than a headphone HRTF; and which apps
/// engage it is decided by macOS. Use the Spatial Engine route for a headphone HRTF in every app.
public enum NativeSpatialRoute {
    public struct Route: Sendable, Equatable {
        public var aggregateUID: String
        public var aggregateID: AudioObjectID
        public var headphoneUID: String
        public var speakerUID: String
        public var name: String
    }

    public enum RouteError: Error, CustomStringConvertible {
        case noBuiltInSpeakers
        case headphonesNotFound(String)
        case aggregateNotFound

        public var description: String {
            switch self {
            case .noBuiltInSpeakers: "This Mac has no built-in speakers to anchor the native Spatial Audio route (Mac mini/Studio/Pro). Use the Spatial Engine route instead."
            case .headphonesNotFound(let uid): "Headphones \(uid) are not connected."
            case .aggregateNotFound: "The aggregate device did not appear after creation."
            }
        }
    }

    public static func aggregateUID(forHeadphoneUID uid: String) -> String {
        let safe = uid.map { $0.isLetter || $0.isNumber ? $0 : "_" }
        return SpatialBridgeIDs.nativeAggregatePrefix + String(safe)
    }

    public static func displayName(for headphones: AudioDeviceInfo) -> String {
        "\(headphones.name) – Spatial Audio"
    }

    /// Existing native-route aggregates (left over from a previous run or currently active).
    public static func existingRoutes(in devices: [AudioDeviceInfo] = AudioDevices.all()) -> [AudioDeviceInfo] {
        devices.filter { $0.uid.hasPrefix(SpatialBridgeIDs.nativeAggregatePrefix) }
    }

    /// Create (or reuse) the native route for the given headphones.
    @discardableResult
    public static func create(for headphones: AudioDeviceInfo, devices: [AudioDeviceInfo] = AudioDevices.all()) throws -> Route {
        guard let speakers = AudioDevices.builtInSpeakers(in: devices) else { throw RouteError.noBuiltInSpeakers }
        guard devices.contains(where: { $0.uid == headphones.uid }) else { throw RouteError.headphonesNotFound(headphones.uid) }

        let uid = aggregateUID(forHeadphoneUID: headphones.uid)
        let name = displayName(for: headphones)

        // Reuse an existing healthy aggregate.
        let existing = AudioObject.deviceID(forUID: uid)
        if existing != kAudioObjectUnknown {
            try configure(aggregate: existing, speakers: speakers, headphones: headphones)
            return Route(aggregateUID: uid, aggregateID: existing, headphoneUID: headphones.uid, speakerUID: speakers.uid, name: name)
        }

        // Order matters: the built-in speakers must be the first (main) sub-device and the clock source.
        let description: [String: Any] = [
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceIsPrivateKey: 0,
            kAudioAggregateDeviceIsStackedKey: 0,
            kAudioAggregateDeviceMainSubDeviceKey: speakers.uid,
            kAudioAggregateDeviceClockDeviceKey: speakers.uid,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: speakers.uid, kAudioSubDeviceDriftCompensationKey: 0],
                [kAudioSubDeviceUIDKey: headphones.uid, kAudioSubDeviceDriftCompensationKey: 1,
                 kAudioSubDeviceDriftCompensationQualityKey: kAudioSubDeviceDriftCompensationMaxQuality],
            ],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        try caCheck(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate), "AudioHardwareCreateAggregateDevice")

        // The HAL publishes the new device asynchronously; wait briefly for it to become usable.
        var ready = false
        for _ in 0..<40 {
            if AudioDevices.channelCount(aggregate, scope: kAudioObjectPropertyScopeOutput) >= speakers.outputChannels + 2 { ready = true; break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        if !ready && AudioObject.deviceID(forUID: uid) == kAudioObjectUnknown { throw RouteError.aggregateNotFound }

        try configure(aggregate: aggregate, speakers: speakers, headphones: headphones)
        return Route(aggregateUID: uid, aggregateID: aggregate, headphoneUID: headphones.uid, speakerUID: speakers.uid, name: name)
    }

    /// Map stereo onto the headphones' first two channels, match sample rates, and lay the
    /// channels out so the speaker channels are present but silent.
    static func configure(aggregate: AudioObjectID, speakers: AudioDeviceInfo, headphones: AudioDeviceInfo) throws {
        // Pick a sample rate both devices support; prefer the headphones' current rate.
        if let aggRates = AudioDevices.info(for: aggregate)?.availableSampleRates, !aggRates.isEmpty {
            let preferred = [headphones.nominalSampleRate, 48000, 44100].first { aggRates.contains($0) }
            if let rate = preferred {
                let addr = AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate)
                try? AudioObject.set(aggregate, addr, Float64(rate))
                // Rate changes are applied asynchronously by the HAL.
                for _ in 0..<20 where (try? AudioObject.get(aggregate, addr, default: Float64(0))) != rate {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
            }
        }
        let firstHeadphoneChannel = UInt32(speakers.outputChannels + 1)
        try AudioObject.setArray(
            aggregate,
            .init(kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput),
            [firstHeadphoneChannel, firstHeadphoneChannel + 1]
        )
    }

    public static func destroy(uid: String) {
        let id = AudioObject.deviceID(forUID: uid)
        guard id != kAudioObjectUnknown else { return }
        AudioHardwareDestroyAggregateDevice(id)
    }

    /// Destroys every native-route aggregate and any SpatialEngine multi-output / tap aggregate left in this
    /// process (call only after stopping the engines: a running engine's aggregate would be destroyed too).
    public static func destroyAll() {
        let devices = AudioDevices.all()
        for d in existingRoutes(in: devices) { AudioHardwareDestroyAggregateDevice(d.id) }
        for d in devices where d.uid.hasPrefix(SpatialBridgeIDs.multiAggregatePrefix) || d.uid.hasPrefix(SpatialBridgeIDs.tapAggregatePrefix) {
            AudioHardwareDestroyAggregateDevice(d.id)
        }
    }

    /// Diagnostics: the headphone UID a route aggregate is built on (from its sub-device list).
    public static func headphoneUID(ofAggregate id: AudioObjectID) -> String? {
        guard let comp = try? AudioObject.getCFDictionary(id, .init(kAudioAggregateDevicePropertyComposition)),
              let subs = comp[kAudioAggregateDeviceSubDeviceListKey] as? [[String: Any]] else { return nil }
        return subs.compactMap { $0[kAudioSubDeviceUIDKey] as? String }.last
    }
}
