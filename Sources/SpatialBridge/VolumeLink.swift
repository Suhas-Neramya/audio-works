import CoreAudio
import Foundation
import os
import SpatialBridgeCore

/// Makes the Audio Works slider *be* the headphones' volume.
///
/// While the engine plays, the Mac volume keys move the Audio Works device,
/// not the headphones. Mirroring the position onto the headphones' own control gives the same loudness
/// at the same slider position as playing to them directly, over the full range and with the
/// headphones' own taper, and the engine sends its render at full level. Changes made on the
/// headphones (AirPods stem, buttons) move the Audio Works slider the same way.
///
/// The positions are copied, never the dB values: Bluetooth headphones report a constant 0 dB, which
/// made an earlier dB-based version leave AirPods part-way down with no way to turn them up.
@MainActor
final class VolumeLink {
    private var key: (uid: String, hp: AudioObjectID, sb: AudioObjectID)?
    private var listeners: [PropertyListener] = []
    /// Position both controls were last known to agree on.
    private var position: Float = -1
    private var lastPush = Date.distantPast
    private var settle: DispatchWorkItem?
    private let log = Logger(subsystem: "dev.spatialbridge.app", category: "volume")

    /// Hardware steps are coarser than the slider; differences below this are rounding, not a change.
    private static let tolerance: Float = 0.02

    static func canLink(source: SpatialSource, outputUID: String) -> Bool {
        guard case .loopbackDevice = source,
              (DriverManager.installedVersion ?? 0) >= SpatialEngine.transparentLoopbackDriverVersion else { return false }
        let id = AudioObject.deviceID(forUID: outputUID)
        return id != kAudioObjectUnknown && AudioDevices.mainVolume(id) != nil
    }

    /// Link, re-link or unlink to match the running engine configuration. Cheap when nothing changed.
    func update(for config: SpatialEngineConfiguration?) {
        guard let c = config, c.hardwareVolume, case .loopbackDevice(let source) = c.source else { return unlink() }
        let sb = AudioObject.deviceID(forUID: source), hp = AudioObject.deviceID(forUID: c.outputDeviceUID)
        guard sb != kAudioObjectUnknown, hp != kAudioObjectUnknown else { return unlink() }
        if let k = key, k == (c.outputDeviceUID, hp, sb) { return }
        unlink()
        guard let v = AudioDevices.mainVolume(hp) else { return }
        key = (c.outputDeviceUID, hp, sb)
        position = v
        AudioDevices.setMainVolume(sb, v)
        log.notice("volume linked to \(c.outputDeviceUID, privacy: .public) at \(v)")
        for a in AudioDevices.outputVolumeAddresses(sb) { listen(sb, a) { $0.sliderMoved() } }
        for a in AudioDevices.outputVolumeAddresses(hp) { listen(hp, a) { $0.headphonesMoved() } }
    }

    private func listen(_ id: AudioObjectID, _ a: AudioObjectPropertyAddress, _ action: @escaping @MainActor (VolumeLink) -> Void) {
        if let l = try? PropertyListener(object: id, address: a, handler: { [weak self] in
            MainActor.assumeIsolated { if let self { action(self) } }
        }) { listeners.append(l) }
    }

    private func unlink() {
        listeners.forEach { $0.cancel() }
        listeners = []
        settle?.cancel()
        settle = nil
        key = nil
    }

    private func sliderMoved() {
        guard let k = key, let v = AudioDevices.mainVolume(k.sb), abs(v - position) > 0.002 else { return }
        position = v
        lastPush = Date()
        AudioDevices.setMainVolume(k.hp, v)
        // Bluetooth echoes our writes back late; once things are quiet, take what the headphones really have.
        settle?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.headphonesMoved() } }
        settle = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }

    private func headphonesMoved() {
        guard let k = key, Date().timeIntervalSince(lastPush) > 0.7,
              let v = AudioDevices.mainVolume(k.hp), abs(v - position) > Self.tolerance else { return }
        position = v
        AudioDevices.setMainVolume(k.sb, v)
    }
}
