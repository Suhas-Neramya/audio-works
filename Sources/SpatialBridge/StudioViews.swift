import AppKit
import SpatialBridgeCore
import SwiftUI

// Outputs (multi-output + alignment), Apps (per-app routing matrix) and Equalizer tabs.

// MARK: - Shared bits

enum DeviceGlyph {
    static func symbol(for d: AudioDeviceInfo?, isHeadphones: Bool) -> String {
        guard let d else { return "hifispeaker" }
        if isHeadphones { return d.transport == .bluetooth ? "headphones" : "headphones" }
        switch d.transport {
        case .builtIn: return "laptopcomputer"
        case .bluetooth: return "hifispeaker"
        case .usb: return "cable.connector"
        case .hdmi, .displayPort: return "tv"
        case .airPlay: return "airplayaudio"
        default: return "hifispeaker"
        }
    }
}

extension AppController {
    func device(_ uid: String) -> AudioDeviceInfo? { devices.first { $0.uid == uid } }
    func isHeadphones(_ uid: String) -> Bool { headphones.contains { $0.device.uid == uid } }
    func glyph(_ uid: String) -> String { DeviceGlyph.symbol(for: device(uid), isHeadphones: isHeadphones(uid)) }
    func shortName(_ uid: String) -> String {
        let n = device(uid)?.name ?? uid
        return n.replacingOccurrences(of: "MacBook Pro ", with: "").replacingOccurrences(of: "MacBook Air ", with: "")
    }
    func targetBinding(_ uid: String) -> Binding<OutputTarget> {
        Binding(get: { self.target(for: uid) }, set: { self.updateTarget($0) })
    }

    /// Live Dynamic EQ state of an output (nil unless it uses the Dynamic preset and the engine runs).
    func dynamicState(_ uid: String) -> DynamicEQ.State? {
        let eq = target(for: uid).eq
        guard eq.enabled, eq.isDynamic, let s = engineStatus, s.isRunning else { return nil }
        return s.dynamicEQ[uid] ?? DynamicEQ.State()
    }

    /// The EQ as it sounds right now: for the Dynamic preset, the live curve (without the automatic headroom).
    func liveEQ(_ uid: String) -> EQSettings {
        let eq = target(for: uid).eq
        guard eq.isDynamic else { return eq }
        return eq.withDynamicGains(dynamicState(uid)?.gains ?? Array(repeating: 0, count: DynamicEQ.bandCount), autoHeadroom: false)
    }

    /// Binding for the curve / faders. Editing a band of the live Dynamic curve freezes it as "Custom".
    func liveEQBinding(_ uid: String) -> Binding<EQSettings> {
        Binding(get: { self.liveEQ(uid) }, set: { new in
            var t = self.target(for: uid)
            if t.eq.isDynamic && new.isDynamic {
                if new.bands != self.liveEQ(uid).bands {
                    var n = new
                    n.presetName = "Custom"
                    let boost = n.bands.filter { $0.enabled && $0.kind.usesGain }.map(\.gainDB).max() ?? 0
                    n.preampDB = boost > 0 ? -(boost * 0.6 * 2).rounded() / 2 : 0
                    t.eq = n
                } else {
                    t.eq.enabled = new.enabled
                }
            } else {
                t.eq = new
            }
            self.updateTarget(t)
        })
    }

    /// Pre-EQ octave-band levels (dBFS) of an output while the engine runs.
    func spectrum(_ uid: String) -> [Float]? {
        guard let s = engineStatus, s.isRunning else { return nil }
        return s.outputSpectrumDB[uid]
    }
}

struct PaneHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 22, weight: .bold))
            Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct StereoMeter: View {
    let levels: [Float]
    var body: some View {
        VStack(spacing: 2) {
            ForEach(0..<2, id: \.self) { i in
                GeometryReader { g in
                    let t = SpeakerMap.amount(i < levels.count ? levels[i] : 0)
                    ZStack(alignment: .leading) {
                        Capsule().fill(.quaternary)
                        Capsule().fill(Color.accentColor).frame(width: g.size.width * t)
                    }
                }
                .frame(height: 3)
            }
        }
        .animation(.linear(duration: 0.1), value: levels)
    }
}

/// Labelled slider row: title · slider · value text.
struct ValueSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var step: Float = 0.5
    let format: (Float) -> String
    var body: some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(.secondary).frame(width: 54, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { value = ($0 / step).rounded() * step }), in: range).controlSize(.small)
            Text(format(value)).font(.system(size: 11.5).monospacedDigit()).frame(width: 64, alignment: .trailing)
        }
    }
}

// MARK: - Outputs

struct OutputsPane: View {
    @EnvironmentObject var c: AppController
    @State var showAlign = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PaneHeader(title: "Outputs", subtitle: "Play to several speakers and headphones at once. Every output has its own delay, volume, tone and 3D or stereo rendering.")
            MultiOutputHeader(showAlign: $showAlign)
            if c.multiOutputEnabled, c.activeTargets.count > 0 {
                SyncTimeline(aligner: c.aligner, showAlign: showAlign && c.activeTargets.count > 1)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 14)], spacing: 14) {
                ForEach(c.outputCandidates, id: \.uid) { d in OutputCard(uid: d.uid) }
            }
        }
    }
}

struct MultiOutputHeader: View {
    @EnvironmentObject var c: AppController
    @Binding var showAlign: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 40, height: 40)
                .foregroundStyle(c.multiOutputEnabled ? .white : .secondary)
                .background(c.multiOutputEnabled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text("Multi-Output").font(.headline)
                Text(summary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if c.multiOutputEnabled {
                Button { withAnimation(.snappy(duration: 0.2)) { showAlign.toggle() } } label: { Label("Auto-align", systemImage: "metronome") }
                    .help("Delays faster outputs so all of them play in sync with the slowest one")
                    .disabled(c.activeTargets.count < 2)
            }
            Toggle("", isOn: $c.multiOutputEnabled).toggleStyle(.switch).labelsHidden()
                .disabled(c.driverState != .active)
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
    }

    private var summary: String {
        if c.driverState != .active { return "Needs the Audio Works output driver (Spatial Audio tab)." }
        guard c.multiOutputEnabled else { return "Off — audio plays on one output. Turn on to choose several." }
        let n = c.activeTargets.count
        if n == 0 { return "Turn on at least one output below." }
        let spatial = c.mode != .off && c.route != .off
        return "Playing to \(n) output\(n == 1 ? "" : "s") · \(spatial ? "3D where selected" : "normal stereo")"
    }
}

/// Visual alignment check: per output, device latency (grey) + added delay (accent), and the Auto-align tools.
struct SyncTimeline: View {
    @EnvironmentObject var c: AppController
    let aligner: OutputAligner
    var showAlign = false
    var body: some View {
        let rows: [(uid: String, latency: Float, delay: Float)] = c.activeTargets.map { t in
            (t.deviceUID, c.latency(for: t.deviceUID)?.ms ?? 0, t.delayMS + max(t.leftTrimMS, t.rightTrimMS))
        }
        let total = max(rows.map { $0.latency + $0.delay }.max() ?? 1, 1)
        let span = max(total * 1.15, 50)
        Card(title: "Sync", symbol: "timeline.selection") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(rows, id: \.uid) { r in
                    HStack(spacing: 10) {
                        Label(c.shortName(r.uid), systemImage: c.glyph(r.uid))
                            .font(.system(size: 11.5)).lineLimit(1).frame(width: 150, alignment: .leading)
                        GeometryReader { g in
                            let w = g.size.width
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 3).fill(.quaternary.opacity(0.5))
                                HStack(spacing: 0) {
                                    Rectangle().fill(Color.accentColor.opacity(0.85)).frame(width: w * CGFloat(r.delay / span))
                                    Rectangle().fill(Color.secondary.opacity(0.45)).frame(width: w * CGFloat(r.latency / span))
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                                Rectangle().fill(Color.primary.opacity(0.6)).frame(width: 1.5)
                                    .offset(x: w * CGFloat(total / span))
                            }
                        }
                        .frame(height: 12)
                        Text(String(format: "%.0f ms", r.latency + r.delay)).font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary).frame(width: 66, alignment: .trailing)
                    }
                }
                HStack(spacing: 14) {
                    LegendDot(color: .accentColor, text: "Added delay")
                    LegendDot(color: .secondary, text: "Device latency")
                    Spacer()
                    let spread = (rows.map { $0.latency + $0.delay }.max() ?? 0) - (rows.map { $0.latency + $0.delay }.min() ?? 0)
                    Text(spread < 2 ? "In sync" : String(format: "%.0f ms apart", spread))
                        .font(.caption.weight(.semibold)).foregroundStyle(spread < 2 ? .green : .orange)
                }
                .font(.caption)
                if showAlign { AlignSection(aligner: aligner).onDisappear { aligner.setClicking(false, c) } }
            }
        }
    }
}

struct LegendDot: View {
    let color: Color
    let text: String
    var body: some View {
        HStack(spacing: 5) { RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 6); Text(text).foregroundStyle(.secondary) }
    }
}

struct OutputCard: View {
    @EnvironmentObject var c: AppController
    let uid: String
    @State private var showTrim = false

    var body: some View {
        let t = c.targetBinding(uid)
        let on = c.multiOutputEnabled ? t.wrappedValue.enabled : (c.activeHeadphones?.device.uid == uid)
        VStack(alignment: .leading, spacing: 12) {
            header(t, on: on)
            Picker("", selection: t.style) {
                ForEach(OutputRenderStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            ValueSlider(title: "Volume", value: t.gainDB, range: -40...12, step: 0.5) { String(format: "%+.1f dB", $0) }
            DelayRow(delay: t.delayMS)
            DisclosureGroup(isExpanded: $showTrim) {
                VStack(spacing: 6) {
                    ValueSlider(title: "Left", value: t.leftTrimMS, range: 0...OutputTarget.maxTrimMS, step: 0.1) { String(format: "%.1f ms", $0) }
                    ValueSlider(title: "Right", value: t.rightTrimMS, range: 0...OutputTarget.maxTrimMS, step: 0.1) { String(format: "%.1f ms", $0) }
                    Text("Per-speaker delay for off-centre seating: delay the speaker you sit closer to (≈ 2.9 ms per metre).")
                        .font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
            } label: {
                Text("Left / right speaker delay").font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            EQPreviewButton(uid: uid)
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(on && c.multiOutputEnabled ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.07), lineWidth: on && c.multiOutputEnabled ? 1.5 : 1))
        .opacity(on || !c.multiOutputEnabled ? 1 : 0.7)
    }

    private func header(_ t: Binding<OutputTarget>, on: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: c.glyph(uid))
                .font(.system(size: 15, weight: .medium))
                .frame(width: 32, height: 32)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(c.device(uid)?.name ?? uid).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                HStack(spacing: 6) {
                    Text(c.device(uid)?.transport.label ?? "").font(.caption2).foregroundStyle(.secondary)
                    if let l = c.latency(for: uid) {
                        Chip(text: String(format: l.basis == .typical ? "≈ %.0f ms latency" : "%.0f ms latency", l.ms), tint: l.basis == .measured ? .green : nil)
                            .help(l.basis == .measured ? "Measured with the microphone" : l.basis == .typical ? "Typical for Bluetooth; measure it with Auto-align" : "As reported by the device")
                    }
                }
            }
            Spacer()
            if c.multiOutputEnabled {
                Button { t.wrappedValue.muted.toggle() } label: {
                    Image(systemName: t.wrappedValue.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(t.wrappedValue.muted ? .orange : .secondary)
                }
                .buttonStyle(.borderless).help(t.wrappedValue.muted ? "Unmute" : "Mute")
                Toggle("", isOn: t.enabled).toggleStyle(.switch).labelsHidden().controlSize(.small)
            } else if on {
                Chip(text: "Active")
            }
        }
        .overlay(alignment: .bottom) {
            if on { StereoMeter(levels: c.engineStatus?.outputLevelsByDevice[uid] ?? []).offset(y: 8) }
        }
    }
}

struct DelayRow: View {
    @Binding var delay: Float
    var body: some View {
        HStack(spacing: 10) {
            Text("Delay").font(.system(size: 11.5)).foregroundStyle(.secondary).frame(width: 54, alignment: .leading)
            Slider(value: Binding(get: { Self.position(delay) }, set: { delay = Self.delay(at: $0) }), in: 0...1).controlSize(.small)
            HStack(spacing: 2) {
                TextField("", value: Binding(get: { delay }, set: { delay = min(max($0, 0), OutputTarget.maxDelayMS) }),
                          format: .number.grouping(.never).precision(.fractionLength(0...1)))
                    .textFieldStyle(.roundedBorder).font(.system(size: 11.5).monospacedDigit())
                    .multilineTextAlignment(.trailing).frame(width: 56)
                Text("ms").font(.system(size: 11)).foregroundStyle(.secondary)
                Stepper("", value: $delay, in: 0...OutputTarget.maxDelayMS, step: 1).labelsHidden().controlSize(.mini)
            }
            .frame(width: 102, alignment: .trailing)
        }
    }

    /// Cubic scale: 1 ms steps where outputs get aligned (the first half covers 0–1250 ms), still up to 10 s.
    static func position(_ ms: Float) -> Float { cbrtf(min(max(ms / OutputTarget.maxDelayMS, 0), 1)) }
    static func delay(at x: Float) -> Float {
        let ms = x * x * x * OutputTarget.maxDelayMS
        let step: Float = ms < 1000 ? 1 : ms < 3000 ? 10 : 50
        return (ms / step).rounded() * step
    }
}

struct EQPreviewButton: View {
    @EnvironmentObject var c: AppController
    let uid: String
    var body: some View {
        let eq = c.target(for: uid).eq
        Button { c.eqFocusUID = uid; c.requestedPane = .equalizer } label: {
            HStack(spacing: 10) {
                EQMiniCurve(eq: c.liveEQ(uid)).frame(width: 90, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Equalizer").font(.system(size: 11.5, weight: .medium))
                    Text(eq.enabled ? eq.presetName : "Off").font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct EQMiniCurve: View {
    let eq: EQSettings
    var body: some View {
        Canvas { ctx, size in
            let n = 48
            let freqs = (0..<n).map { 20 * pow(1000, Double($0) / Double(n - 1)) }
            let db = eq.responseDB(at: freqs)
            var p = Path()
            for (i, v) in db.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(n - 1)
                let y = size.height / 2 - CGFloat(max(-15, min(15, v)) / 15) * (size.height / 2 - 2)
                i == 0 ? p.move(to: CGPoint(x: x, y: y)) : p.addLine(to: CGPoint(x: x, y: y))
            }
            var mid = Path(); mid.move(to: CGPoint(x: 0, y: size.height / 2)); mid.addLine(to: CGPoint(x: size.width, y: size.height / 2))
            ctx.stroke(mid, with: .color(.secondary.opacity(0.3)), lineWidth: 0.5)
            ctx.stroke(p, with: .color(eq.enabled ? Color.accentColor : .secondary), lineWidth: 1.5)
        }
    }
}

// MARK: - Apps

struct AppsPane: View {
    @EnvironmentObject var c: AppController
    private let timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PaneHeader(title: "Apps", subtitle: "Send each app to the outputs you choose. Apps left on System follow the macOS sound output (Audio Works for Dolby Atmos).")
            if !c.appRoutingAvailable {
                Label("Per-app routing needs the process-tap engine, which isn't available in this build.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
            RoutingMatrix()
            VStack(alignment: .leading, spacing: 4) {
                Label("macOS asks once for System Audio Recording permission the first time an app is routed. It's how a single app's sound is captured; nothing is recorded or saved.", systemImage: "lock.shield")
                Label("A routed app plays in stereo (3D on headphone outputs). Keep Apple Music on System to hear true Dolby Atmos 9.1.6.", systemImage: "info.circle")
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { c.refreshAudioApps() }
        .onReceive(timer) { _ in c.refreshAudioApps() }
    }
}

struct RoutingMatrix: View {
    @EnvironmentObject var c: AppController
    @State private var showBackground = false
    private let cell: CGFloat = 88

    var body: some View {
        let outs = c.outputCandidates
        let main = c.audioApps.filter { !$0.isBackground || $0.isPlaying || !c.outputs(forApp: $0.bundleID).isEmpty }
        let background = c.audioApps.filter { a in !main.contains { $0.id == a.id } }
        VStack(spacing: 0) {
            // Column headers
            HStack(spacing: 0) {
                Text("App").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                columnHeader(symbol: "macwindow", name: "System")
                ForEach(outs, id: \.uid) { d in columnHeader(symbol: c.glyph(d.uid), name: c.shortName(d.uid)) }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            Divider()
            if c.audioApps.isEmpty {
                Text("No apps are using audio yet. Start playback in an app and it appears here.")
                    .font(.callout).foregroundStyle(.secondary).padding(24)
            }
            ForEach(main) { app in
                AppRow(app: app, outputs: outs, cell: cell)
                if app.id != main.last?.id { Divider().padding(.leading, 48) }
            }
            if !background.isEmpty {
                Divider()
                Button { withAnimation(.snappy(duration: 0.2)) { showBackground.toggle() } } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(showBackground ? 90 : 0))
                        Text("Background apps").font(.system(size: 12, weight: .medium))
                        Text("\(background.count)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule())
                        Spacer()
                        Text("Menu bar and system helpers").font(.caption2).foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showBackground {
                    ForEach(background) { app in
                        Divider().padding(.leading, 48)
                        AppRow(app: app, outputs: outs, cell: cell)
                    }
                }
            }
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func columnHeader(symbol: String, name: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 14))
            Text(name).font(.system(size: 10.5)).lineLimit(2).multilineTextAlignment(.center)
        }
        .foregroundStyle(.secondary)
        .frame(width: cell)
    }
}

struct AppRow: View {
    @EnvironmentObject var c: AppController
    let app: AudioAppEntry
    let outputs: [AudioDeviceInfo]
    let cell: CGFloat

    var body: some View {
        let routed = c.outputs(forApp: app.bundleID)
        HStack(spacing: 0) {
            HStack(spacing: 10) {
                Group {
                    if let icon = app.icon { Image(nsImage: icon).resizable() } else { Image(systemName: "app.dashed").resizable() }
                }
                .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    HStack(spacing: 4) {
                        Circle().fill(app.isPlaying ? Color.green : Color.secondary.opacity(0.4)).frame(width: 6, height: 6)
                        Text(app.isPlaying ? "Playing" : (app.isRunning ? "Silent" : "Not running"))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            RouteCell(on: routed.isEmpty, exclusive: true) { c.setRoute(app: app.bundleID, outputs: []) }
                .frame(width: cell)
            ForEach(outputs, id: \.uid) { d in
                RouteCell(on: routed.contains(d.uid), exclusive: false) { c.toggleRoute(app: app.bundleID, output: d.uid) }
                    .frame(width: cell)
                    .disabled(!c.appRoutingAvailable)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct RouteCell: View {
    let on: Bool
    let exclusive: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(on ? Color.accentColor : Color.secondary.opacity(hover ? 0.7 : 0.35), lineWidth: 1.5)
                if on {
                    Circle().fill(Color.accentColor).padding(3)
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(.white)
                }
            }
            .frame(width: 20, height: 20)
            .contentShape(Rectangle().inset(by: -10))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

// MARK: - Equalizer

struct EqualizerPane: View {
    @EnvironmentObject var c: AppController
    @State private var selectedBand: UUID?

    private var uid: String? {
        if let f = c.eqFocusUID, c.outputCandidates.contains(where: { $0.uid == f }) { return f }
        return c.activeHeadphones?.device.uid ?? c.outputCandidates.first?.uid
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PaneHeader(title: "Equalizer", subtitle: "A 10-band parametric EQ for each output. Drag the points on the curve, use the faders, or pick Dynamic to let it adapt to the music.")
            DevicePills(selected: uid) { c.eqFocusUID = $0 }
                .fixedSize(horizontal: false, vertical: true)
            if let uid {
                let t = c.targetBinding(uid)
                let live = c.liveEQBinding(uid)
                EQToolbar(uid: uid, eq: t.eq)
                    .fixedSize(horizontal: false, vertical: true)
                if t.wrappedValue.eq.isDynamic && t.wrappedValue.eq.enabled {
                    DynamicEQStrip(state: c.dynamicState(uid), running: c.engineStatus?.isRunning == true)
                }
                EQCurveEditor(eq: live, selected: $selectedBand, spectrum: c.spectrum(uid))
                    .frame(height: 250)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
                    .overlay(alignment: .topTrailing) {
                        if c.spectrum(uid) != nil {
                            HStack(spacing: 5) {
                                RoundedRectangle(cornerRadius: 2).fill(Color.primary.opacity(0.18)).frame(width: 8, height: 10)
                                Text("Music right now").font(.system(size: 10.5)).foregroundStyle(.secondary)
                            }
                            .padding(10)
                        }
                    }
                    .opacity(t.wrappedValue.eq.enabled ? 1 : 0.55)
                BandStrip(eq: live, selected: $selectedBand)
                if let id = selectedBand, let i = live.wrappedValue.bands.firstIndex(where: { $0.id == id }) {
                    BandDetail(band: live.bands[i], index: i) { t.wrappedValue.eq.presetName = "Custom" }
                }
            } else {
                Text("No outputs available.").foregroundStyle(.secondary)
            }
        }
    }
}

struct DevicePills: View {
    @EnvironmentObject var c: AppController
    let selected: String?
    let pick: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(c.outputCandidates, id: \.uid) { d in
                    let on = d.uid == selected
                    Button { pick(d.uid) } label: {
                        HStack(spacing: 6) {
                            Image(systemName: c.glyph(d.uid))
                            Text(c.shortName(d.uid)).lineLimit(1)
                            if c.target(for: d.uid).eq.enabled { Circle().fill(on ? Color.white : Color.accentColor).frame(width: 5, height: 5) }
                        }
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .foregroundStyle(on ? .white : .primary)
                        .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

struct EQToolbar: View {
    @EnvironmentObject var c: AppController
    let uid: String
    @Binding var eq: EQSettings
    @State private var holding = false

    var body: some View {
        // One row when it fits, otherwise presets/actions on top and the preamp underneath.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { primary; Spacer(minLength: 12); preamp; actions }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) { primary; Spacer(minLength: 12); actions }
                preamp
            }
        }
    }

    private var primary: some View {
        HStack(spacing: 12) {
            Toggle("Equalizer", isOn: $eq.enabled).toggleStyle(.switch).controlSize(.small).fixedSize()
            Menu {
                Button { eq = EQSettings.dynamic.with(enabled: true, keepingIDsFrom: eq) } label: {
                    Label("Dynamic — adapts to the music", systemImage: "wand.and.stars")
                }
                Divider()
                ForEach(EQSettings.presetGains, id: \.name) { p in
                    Button(p.name) { eq = EQSettings.preset(p.name).with(enabled: true, keepingIDsFrom: eq) }
                }
            } label: { Label(eq.presetName, systemImage: eq.isDynamic ? "wand.and.stars" : "slider.horizontal.3") }
            .fixedSize()
        }
    }

    @ViewBuilder private var preamp: some View {
        if eq.isDynamic {
            HStack(spacing: 6) {
                Text("Preamp").font(.system(size: 11.5)).foregroundStyle(.secondary)
                Text("Automatic").font(.system(size: 11.5, weight: .medium))
            }
            .fixedSize()
            .help("Dynamic sets its own headroom so boosts never clip")
        } else {
            manualPreamp
        }
    }

    private var manualPreamp: some View {
        HStack(spacing: 8) {
            Text("Preamp").font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize()
            Slider(value: Binding(get: { eq.preampDB }, set: { eq.preampDB = ($0 * 2).rounded() / 2 }), in: -24...12).frame(width: 130).controlSize(.small)
            Text(String(format: "%+.1f dB", eq.preampDB)).font(.system(size: 11.5).monospacedDigit())
                .fixedSize().frame(width: 56, alignment: .trailing)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Text(holding ? "Bypassed" : "Hold to compare")
                .font(.system(size: 11.5, weight: .medium))
                .fixedSize()
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(holding ? AnyShapeStyle(Color.orange.opacity(0.25)) : AnyShapeStyle(.quaternary), in: Capsule())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { _ in if !holding { holding = true; c.setEQBypass(uid, true) } }
                    .onEnded { _ in holding = false; c.setEQBypass(uid, false) })
                .help("Hold to hear this output without EQ")
            Button("Reset") { eq = EQSettings.flat.with(enabled: eq.enabled, keepingIDsFrom: eq) }.fixedSize()
        }
    }
}

extension EQSettings {
    /// Same values with the band identities of `old` kept (so selection survives preset changes).
    func with(enabled: Bool, keepingIDsFrom old: EQSettings) -> EQSettings {
        var s = self
        s.enabled = enabled
        for i in s.bands.indices where i < old.bands.count { s.bands[i].id = old.bands[i].id }
        return s
    }
}

/// Large response curve with draggable band handles.
struct EQCurveEditor: View {
    @Binding var eq: EQSettings
    @Binding var selected: UUID?
    /// Live pre-EQ octave-band levels (dBFS), drawn as faint bars behind the curve.
    var spectrum: [Float]? = nil
    @State private var dragging: UUID?

    static let minF = 20.0, maxF = 20000.0, rangeDB = 18.0

    static func x(_ f: Double, _ w: CGFloat) -> CGFloat { w * CGFloat(log10(f / minF) / log10(maxF / minF)) }
    static func f(_ x: CGFloat, _ w: CGFloat) -> Double { minF * pow(maxF / minF, Double(max(0, min(1, x / w)))) }
    static func y(_ db: Double, _ h: CGFloat) -> CGFloat { h / 2 - CGFloat(max(-rangeDB, min(rangeDB, db)) / rangeDB) * (h / 2 - 14) }
    static func db(_ y: CGFloat, _ h: CGFloat) -> Double { Double((h / 2 - y) / (h / 2 - 14)) * rangeDB }

    var body: some View {
        GeometryReader { g in
            let w = g.size.width - 44, h = g.size.height - 22
            ZStack(alignment: .topLeading) {
                Canvas { ctx, _ in draw(ctx, w: w, h: h) }
                    .frame(width: w, height: h)
                    .offset(x: 36, y: 6)
                    .contentShape(Rectangle())
                    .gesture(drag(w: w, h: h))
                axisLabels(w: w, h: h)
            }
        }
        .padding(.vertical, 6)
    }

    private func handlePoint(_ b: EQBand, w: CGFloat, h: CGFloat) -> CGPoint {
        CGPoint(x: Self.x(Double(b.frequency), w), y: Self.y(b.kind.usesGain ? Double(b.gainDB) : 0, h))
    }

    private func draw(_ ctx: GraphicsContext, w: CGFloat, h: CGFloat) {
        let grid = Color.primary.opacity(0.07)
        for f in [50.0, 100, 200, 500, 1000, 2000, 5000, 10000] {
            var p = Path(); let x = Self.x(f, w); p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h))
            ctx.stroke(p, with: .color(grid), lineWidth: 1)
        }
        for d in stride(from: -Self.rangeDB, through: Self.rangeDB, by: 6) {
            var p = Path(); let y = Self.y(d, h); p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: w, y: y))
            ctx.stroke(p, with: .color(d == 0 ? Color.primary.opacity(0.22) : grid), lineWidth: 1)
        }
        // Live spectrum of the music (relative: loudest band = full height)
        if let spectrum, spectrum.count == EQSettings.graphicFrequencies.count, let top = spectrum.max(), top > -70 {
            for (i, f) in EQSettings.graphicFrequencies.enumerated() {
                let frac = CGFloat(max(0, min(1, (spectrum[i] - top + 42) / 42)))
                guard frac > 0.01 else { continue }
                let x0 = Self.x(Double(f) * pow(2, -0.36), w), x1 = Self.x(Double(f) * pow(2, 0.36), w)
                let bh = frac * h * 0.78
                let rect = CGRect(x: x0, y: h - bh, width: max(x1 - x0, 2), height: bh)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(Color.primary.opacity(0.06)))
            }
        }
        // Response
        let n = 240
        let freqs = (0..<n).map { Self.minF * pow(Self.maxF / Self.minF, Double($0) / Double(n - 1)) }
        let resp = eq.responseDB(at: freqs, sampleRate: 48000)
        var curve = Path()
        for (i, v) in resp.enumerated() {
            let pt = CGPoint(x: w * CGFloat(i) / CGFloat(n - 1), y: Self.y(v, h))
            i == 0 ? curve.move(to: pt) : curve.addLine(to: pt)
        }
        var fill = curve
        fill.addLine(to: CGPoint(x: w, y: Self.y(0, h))); fill.addLine(to: CGPoint(x: 0, y: Self.y(0, h))); fill.closeSubpath()
        ctx.fill(fill, with: .color(Color.accentColor.opacity(0.10)))
        ctx.stroke(curve, with: .color(Color.accentColor), style: StrokeStyle(lineWidth: 2, lineJoin: .round))
        // Handles
        for (i, b) in eq.bands.enumerated() {
            let p = handlePoint(b, w: w, h: h)
            let sel = b.id == selected
            let r: CGFloat = sel ? 9 : 7.5
            let rect = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
            if b.enabled {
                ctx.fill(Path(ellipseIn: rect), with: .color(sel ? Color.accentColor : Color(nsColor: .windowBackgroundColor)))
                ctx.stroke(Path(ellipseIn: rect), with: .color(Color.accentColor), lineWidth: 1.5)
            } else {
                ctx.stroke(Path(ellipseIn: rect), with: .color(.secondary.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
            }
            ctx.draw(Text("\(i + 1)").font(.system(size: 8.5, weight: .bold)).foregroundStyle(sel ? Color.white : (b.enabled ? Color.accentColor : Color.secondary)), at: p)
        }
    }

    private func drag(w: CGFloat, h: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                if dragging == nil {
                    let near = eq.bands.min { a, b in
                        hypot(handlePoint(a, w: w, h: h).x - v.startLocation.x, handlePoint(a, w: w, h: h).y - v.startLocation.y)
                            < hypot(handlePoint(b, w: w, h: h).x - v.startLocation.x, handlePoint(b, w: w, h: h).y - v.startLocation.y)
                    }
                    guard let near, hypot(handlePoint(near, w: w, h: h).x - v.startLocation.x, handlePoint(near, w: w, h: h).y - v.startLocation.y) < 22 else { return }
                    dragging = near.id
                    selected = near.id
                }
                guard let id = dragging, let i = eq.bands.firstIndex(where: { $0.id == id }) else { return }
                var b = eq.bands[i]
                b.frequency = Float(Self.f(v.location.x, w)).rounded()
                if b.kind.usesGain { b.gainDB = (Float(Self.db(v.location.y, h)) * 2).rounded() / 2 }
                b.enabled = true
                eq.bands[i] = b
                eq.enabled = true
                eq.presetName = "Custom"
            }
            .onEnded { _ in dragging = nil }
    }

    private func axisLabels(w: CGFloat, h: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach([-12.0, -6, 0, 6, 12], id: \.self) { d in
                Text(d == 0 ? "0" : String(format: "%+.0f", d)).font(.system(size: 9).monospacedDigit()).foregroundStyle(.tertiary)
                    .frame(width: 30, alignment: .trailing)
                    .offset(x: 0, y: 6 + Self.y(d, h) - 6)
            }
            ForEach([100.0, 1000, 10000], id: \.self) { f in
                Text(f >= 1000 ? "\(Int(f / 1000))k" : "\(Int(f))").font(.system(size: 9).monospacedDigit()).foregroundStyle(.tertiary)
                    .offset(x: 36 + Self.x(f, w) - 8, y: h + 9)
            }
        }
    }
}

struct BandStrip: View {
    @Binding var eq: EQSettings
    @Binding var selected: UUID?
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(eq.bands.indices, id: \.self) { i in
                BandColumn(band: $eq.bands[i], index: i, selected: eq.bands[i].id == selected) {
                    selected = eq.bands[i].id
                } edited: { eq.presetName = "Custom"; eq.enabled = true }
            }
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
    }
}

struct BandColumn: View {
    @Binding var band: EQBand
    let index: Int
    let selected: Bool
    let select: () -> Void
    let edited: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            Text("\(index + 1)").font(.system(size: 10, weight: .bold))
                .frame(width: 18, height: 18)
                .foregroundStyle(selected ? .white : .secondary)
                .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle())
            VerticalFader(value: Binding(get: { band.gainDB }, set: { band.gainDB = $0; edited() }), range: -18...18, enabled: band.kind.usesGain && band.enabled)
                .frame(height: 120)
            Text(band.kind.usesGain ? String(format: "%+.1f", band.gainDB) : "—").font(.system(size: 10.5).monospacedDigit())
            Text(Self.freq(band.frequency)).font(.system(size: 10.5, weight: .medium).monospacedDigit()).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }

    static func freq(_ f: Float) -> String {
        f >= 1000 ? (f.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(f / 1000))k" : String(format: "%.1fk", f / 1000)) : "\(Int(f))"
    }
}

struct VerticalFader: View {
    @Binding var value: Float
    let range: ClosedRange<Float>
    let enabled: Bool
    var body: some View {
        GeometryReader { g in
            let h = g.size.height
            let t = CGFloat((value - range.lowerBound) / (range.upperBound - range.lowerBound))
            let zeroY = h * (1 - CGFloat((0 - range.lowerBound) / (range.upperBound - range.lowerBound)))
            let y = h * (1 - t)
            ZStack(alignment: .top) {
                Capsule().fill(.quaternary).frame(width: 4)
                Rectangle().fill(enabled ? Color.accentColor : .secondary.opacity(0.4))
                    .frame(width: 4, height: abs(y - zeroY))
                    .offset(y: min(y, zeroY))
                Rectangle().fill(Color.primary.opacity(0.25)).frame(width: 12, height: 1).offset(y: zeroY)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(nsColor: .controlColor))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
                    .frame(width: 22, height: 10)
                    .offset(y: y - 5)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                guard enabled else { return }
                let frac = Float(1 - max(0, min(h, v.location.y)) / h)
                let raw = range.lowerBound + frac * (range.upperBound - range.lowerBound)
                value = (raw * 2).rounded() / 2
            })
            .onTapGesture(count: 2) { if enabled { value = 0 } }
        }
        .opacity(enabled ? 1 : 0.5)
    }
}

struct BandDetail: View {
    @Binding var band: EQBand
    let index: Int
    let edited: () -> Void

    var body: some View {
        HStack(spacing: 18) {
            Text("Band \(index + 1)").font(.headline)
            Picker("Type", selection: Binding(get: { band.kind }, set: { band.kind = $0; edited() })) {
                ForEach(EQBand.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .frame(width: 170)
            LabeledSlider(title: "Freq", value: Binding(get: { log10(band.frequency) }, set: { band.frequency = pow(10, $0).rounded(); edited() }),
                          range: log10(20)...log10(20000)) { BandColumn.freq(pow(10, $0).rounded()) + " Hz" }
            LabeledSlider(title: "Q", value: Binding(get: { band.q }, set: { band.q = $0; edited() }), range: 0.1...12) { String(format: "%.2f", $0) }
            Toggle("On", isOn: Binding(get: { band.enabled }, set: { band.enabled = $0; edited() })).toggleStyle(.checkbox)
        }
        .padding(12)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct LabeledSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let format: (Float) -> String
    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(.secondary)
            Slider(value: $value, in: range).controlSize(.small).frame(minWidth: 110)
            Text(format(value)).font(.system(size: 11.5).monospacedDigit()).frame(width: 70, alignment: .leading)
        }
    }
}


/// What the Dynamic EQ is doing right now, in words.
struct DynamicEQStrip: View {
    let state: DynamicEQ.State?
    let running: Bool
    @State private var pulse = false

    var body: some View {
        let active = running && (state?.active ?? false)
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(active ? Color.green.opacity(0.25) : .clear).frame(width: 14, height: 14)
                    .scaleEffect(pulse && active ? 1.25 : 0.8)
                Circle().fill(active ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
            }
            .animation(active ? .easeInOut(duration: 1).repeatForever(autoreverses: true) : .default, value: pulse)
            .onAppear { pulse = true }
            VStack(alignment: .leading, spacing: 1) {
                Text(active ? "Adapting live to the music" : (running ? "Waiting for music" : "Starts when Audio Works is playing"))
                    .font(.system(size: 12, weight: .medium))
                Text(active ? actions : "The curve below moves on its own while music plays.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if active, let state {
                HStack(spacing: 14) {
                    stat("Music level", String(format: "%.0f dB", state.levelDB))
                    stat("Quiet boost", state.loudness < 0.05 ? "Off" : String(format: "%.0f%%", state.loudness * 100))
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func stat(_ k: String, _ v: String) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(k.uppercased()).font(.system(size: 9, weight: .semibold)).tracking(0.3).foregroundStyle(.tertiary)
            Text(v).font(.system(size: 12, weight: .medium).monospacedDigit())
        }
        .fixedSize()
    }

    /// The two or three biggest moves, phrased the way an engineer would.
    private var actions: String {
        guard let g = state?.gains, g.count == 10 else { return "" }
        func avg(_ r: ClosedRange<Int>) -> Float { r.reduce(0) { $0 + g[$1] } / Float(r.count) }
        var parts: [(Float, String)] = []
        let bass = avg(0...2), lowMid = avg(3...4), presence = avg(6...7), air = avg(8...9)
        if bass < -0.8 { parts.append((-bass, String(format: "leaning out bass %.1f dB", bass))) }
        if bass > 0.8 { parts.append((bass, String(format: "warming bass +%.1f dB", bass))) }
        if lowMid < -0.8 { parts.append((-lowMid, "clearing mud")) }
        if lowMid > 0.8 { parts.append((lowMid, "adding body")) }
        if presence < -0.8 { parts.append((-presence, "softening harshness")) }
        if presence > 0.8 { parts.append((presence, "bringing vocals forward")) }
        if air > 0.8 { parts.append((air, String(format: "adding air +%.1f dB", air))) }
        if air < -0.8 { parts.append((-air, "smoothing treble")) }
        let top = parts.sorted { $0.0 > $1.0 }.prefix(3).map(\.1)
        guard !top.isEmpty else { return "The mix is already well balanced — keeping it natural." }
        let text = top.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}
