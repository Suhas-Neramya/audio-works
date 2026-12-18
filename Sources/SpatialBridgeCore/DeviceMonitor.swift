import CoreAudio
import Foundation

/// Watches Core Audio for device add/remove, default-output changes and per-device changes
/// (data source, sample rate, liveness) and publishes fresh snapshots on the main queue.
public final class DeviceMonitor {
    public struct Snapshot: Sendable {
        public var devices: [AudioDeviceInfo]
        public var defaultOutputUID: String?
        public var defaultSystemOutputUID: String?
    }

    public var onChange: ((Snapshot, Snapshot?) -> Void)?
    public private(set) var snapshot = Snapshot(devices: [], defaultOutputUID: nil, defaultSystemOutputUID: nil)

    private var systemListeners: [PropertyListener] = []
    private var deviceListeners: [AudioObjectID: [PropertyListener]] = [:]
    private var pending = false

    public init() {}

    public func start() {
        snapshot = Self.capture()
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDefaultSystemOutputDevice,
        ]
        systemListeners = selectors.compactMap {
            try? PropertyListener(object: AudioObject.system, address: .init($0)) { [weak self] in self?.scheduleRefresh() }
        }
        rebindDeviceListeners()
        onChange?(snapshot, nil)
    }

    public func stop() {
        systemListeners.forEach { $0.cancel() }
        systemListeners = []
        deviceListeners.values.flatMap { $0 }.forEach { $0.cancel() }
        deviceListeners = [:]
    }

    /// Coalesce bursts of HAL notifications (a single plug event fires many).
    private func scheduleRefresh() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.pending = false
            self.refresh()
        }
    }

    public func refresh() {
        let old = snapshot
        snapshot = Self.capture()
        rebindDeviceListeners()
        onChange?(snapshot, old)
    }

    private func rebindDeviceListeners() {
        let ids = Set(snapshot.devices.map(\.id))
        for gone in deviceListeners.keys where !ids.contains(gone) {
            deviceListeners[gone]?.forEach { $0.cancel() }
            deviceListeners[gone] = nil
        }
        for id in ids where deviceListeners[id] == nil {
            let addrs: [AudioObjectPropertyAddress] = [
                .init(kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput),
                .init(kAudioDevicePropertyNominalSampleRate),
                .init(kAudioDevicePropertyDeviceIsAlive),
                .init(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput),
            ]
            deviceListeners[id] = addrs.compactMap { addr in
                guard AudioObject.has(id, addr) else { return nil }
                return try? PropertyListener(object: id, address: addr) { [weak self] in self?.scheduleRefresh() }
            }
        }
    }

    public static func capture() -> Snapshot {
        let devices = AudioDevices.all()
        let def = AudioDevices.defaultOutputID()
        let sys = AudioDevices.defaultSystemOutputID()
        return Snapshot(
            devices: devices,
            defaultOutputUID: devices.first { $0.id == def }?.uid,
            defaultSystemOutputUID: devices.first { $0.id == sys }?.uid
        )
    }
}
