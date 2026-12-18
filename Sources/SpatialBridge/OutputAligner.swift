import AVFoundation
import Foundation
import os
import SpatialBridgeCore
import SwiftUI

/// A measured latency as stored per device.
struct StoredLatency: Codable {
    var latencyMS: Float
    var date: Date
}

/// Lines the multi-output devices up: by microphone (measures what each output really needs, the only way
/// to get Bluetooth right), from the devices' own figures, or by ear with sync clicks.
@MainActor
final class OutputAligner: ObservableObject {
    enum Phase: Equatable {
        case idle, measuring, checking
        case done(Report)
        case failed(String)
    }
    struct Report: Equatable {
        /// Outputs the microphone did not hear; they keep an estimate.
        var unheard: [String]
        /// Largest difference left between the outputs in the check, ms (nil = could not be checked).
        var remainingMS: Float?
    }

    @Published private(set) var phase: Phase = .idle
    @Published var micUID: String?
    @Published private(set) var clicking = false
    private let log = Logger(subsystem: "dev.spatialbridge.app", category: "align")

    init(phase: Phase = .idle) { self.phase = phase }

    var busy: Bool { phase == .measuring || phase == .checking }

    /// Microphones that can be used. Never a Bluetooth one: opening it would drop the headphones to call quality.
    static func microphones(_ devices: [AudioDeviceInfo]) -> [AudioDeviceInfo] {
        let usable: [AudioTransport] = [.builtIn, .usb, .thunderbolt, .firewire, .pci, .displayPort]
        return devices.filter { $0.hasInput && !$0.isOwnedBySpatialBridge && usable.contains($0.transport) }
            .sorted { ($0.transport == .builtIn ? 0 : 1, $0.name) < ($1.transport == .builtIn ? 0 : 1, $1.name) }
    }
    func microphone(_ devices: [AudioDeviceInfo]) -> AudioDeviceInfo? {
        let all = Self.microphones(devices)
        return all.first { $0.uid == micUID } ?? all.first
    }

    func reset() { if !busy { phase = .idle } }

    func measure(_ c: AppController) {
        guard !busy else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            phase = .failed("Allow Microphone access for Audio Works in System Settings first.")
            return
        }
        guard let mic = microphone(c.devices) else {
            phase = .failed("No usable microphone found. Connect a USB microphone, or align by ear.")
            return
        }
        if clicking { setClicking(false, c) }
        phase = .measuring
        Task {
            defer { c.engine.endAlignment() }
            do {
                let found = try await c.engine.measureLatency(microphoneUID: mic.uid)
                let targets = c.activeTargets.map(\.deviceUID)
                let unheard = targets.filter { found[$0] == nil }
                log.notice("microphone \(mic.name, privacy: .public), not heard: \(unheard.joined(separator: ", "), privacy: .public)")
                for (uid, m) in found { log.notice("measured \(uid, privacy: .public): \(m.latencyMS) ms, jitter \(m.jitterMS) ms") }
                guard !found.isEmpty else {
                    phase = .failed("The microphone didn't hear any output. Turn the volume up a little, move the speakers or headphones closer to \(mic.name), and try again.")
                    return
                }
                let oldDelays = c.activeTargets.map { (uid: $0.deviceUID, ms: $0.delayMS) }, oldLatency = c.measuredLatency
                c.storeMeasuredLatencies(found.mapValues(\.latencyMS))
                c.alignOutputs()
                guard found.count > 1 else {
                    phase = .done(Report(unheard: unheard, remainingMS: nil))
                    return
                }
                phase = .checking
                let check = ((try? await c.engine.measureLatency(microphoneUID: mic.uid, throughDelays: true)) ?? [:]).filter { found[$0.key] != nil }
                let v = check.values.map(\.latencyMS)
                let remaining = v.count > 1 ? v.max()! - v.min()! : nil
                log.notice("check: \(v.count) outputs, \(remaining ?? -1) ms apart")
                if let remaining, remaining > 40 {
                    c.restoreMeasuredLatencies(oldLatency)
                    c.setDelays(oldDelays)
                    phase = .failed("The second measurement didn't agree with the first, so your delays were left as they were. Move the outputs closer to the microphone, keep the room quiet, and try again.")
                    return
                }
                phase = .done(Report(unheard: unheard, remainingMS: remaining))
            } catch {
                phase = .failed("Couldn't measure: \(error)")
            }
        }
    }

    func setClicking(_ on: Bool, _ c: AppController) {
        guard !busy, on != clicking else { return }
        clicking = on
        if on { c.engine.startSyncClicks() } else { c.engine.endAlignment() }
    }

    /// The engine was rebuilt (outputs changed, sleep, …): the clicks are gone with it.
    func engineRestarted() { clicking = false }
}

extension AppController {
    enum LatencyBasis { case measured, reported, typical }

    /// Best known playback latency of an output: measured, else what the device reports. Bluetooth devices
    /// that report next to nothing get a typical codec + radio delay instead.
    func latency(for uid: String) -> (ms: Float, basis: LatencyBasis)? {
        if let m = measuredLatency[uid] { return (m.latencyMS, .measured) }
        guard let reported = latencyMS(for: uid) else { return nil }
        let t = device(uid)?.transport
        if t == .bluetooth || t == .bluetoothLE, reported < 150 { return (150, .typical) }
        return (reported, .reported)
    }

    /// Delay the faster outputs so all of them line up with the slowest.
    func alignOutputs() {
        let targets = activeTargets
        let lat = Dictionary(uniqueKeysWithValues: targets.compactMap { t in latency(for: t.deviceUID).map { (t.deviceUID, $0.ms) } })
        guard let slowest = lat.values.max() else { return }
        setDelays(targets.map { ($0.deviceUID, min(slowest - (lat[$0.deviceUID] ?? slowest), OutputTarget.maxDelayMS)) })
    }
}

// MARK: - View

struct AlignSection: View {
    @EnvironmentObject var c: AppController
    @ObservedObject var aligner: OutputAligner

    var body: some View {
        let mics = OutputAligner.microphones(c.devices)
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text("Plays a short noise from each output and times it with a microphone. Bluetooth headphones and speakers don't report their real delay, so this is how to line them up. Your sound pauses for about 15 seconds.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Label("Take headphones off and hold them close to the microphone. AirPods: turn Automatic Ear Detection off first.", systemImage: "headphones")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button { aligner.measure(c) } label: {
                    if aligner.busy { ProgressView().controlSize(.small).padding(.horizontal, 24) } else { Label("Measure", systemImage: "mic") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(aligner.busy || mics.isEmpty || c.activeTargets.count < 2)
                if mics.count > 1 {
                    Picker("", selection: Binding(get: { aligner.microphone(c.devices)?.uid ?? "" }, set: { aligner.micUID = $0 })) {
                        ForEach(mics, id: \.uid) { Text($0.name).tag($0.uid) }
                    }
                    .labelsHidden().frame(maxWidth: 220).disabled(aligner.busy)
                }
                Button("Use estimates") { c.clearMeasuredLatencies(); c.alignOutputs(); aligner.reset() }
                    .disabled(aligner.busy)
                    .help("Aligns from the delays the devices report, without playing anything. Less exact with Bluetooth.")
                Spacer()
                Toggle("Sync clicks", isOn: Binding(get: { aligner.clicking }, set: { aligner.setClicking($0, c) }))
                    .toggleStyle(.switch).controlSize(.small).disabled(aligner.busy)
                    .help("Ticks on every output at once. Move the Delay sliders until you hear a single click.")
            }
            status
        }
    }

    @ViewBuilder private var status: some View {
        switch aligner.phase {
        case .idle:
            if aligner.clicking { line("Move the Delay sliders below until the clicks become one.", "metronome", .secondary) }
        case .measuring: line("Listening to each output…", "waveform", .secondary)
        case .checking: line("Delays set. Checking the result…", "waveform", .secondary)
        case .failed(let m): line(m, "exclamationmark.triangle.fill", .orange)
        case .done(let r):
            if let ms = r.remainingMS {
                line(String(format: "Checked: outputs are %.1f ms apart.%@", ms, ms > 15 ? " Measure again if you hear an echo." : ""),
                     ms > 15 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", ms > 15 ? .orange : .green)
            }
            if !r.unheard.isEmpty {
                line("Didn't hear \(r.unheard.map(c.shortName).joined(separator: ", ")), so its delay is estimated. Move it closer to the microphone and measure again, or use Sync clicks.",
                     "exclamationmark.triangle.fill", .orange)
            } else if r.remainingMS == nil {
                line("Delays set. The check couldn't hear every output.", "info.circle", .secondary)
            }
        }
    }

    private func line(_ text: String, _ symbol: String, _ tint: Color) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol).foregroundStyle(tint) }
            .font(.system(size: 11.5))
    }
}
