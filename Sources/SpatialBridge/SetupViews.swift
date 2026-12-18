import AppKit
import AVFoundation
import SpatialBridgeCore
import SwiftUI

// Devices, Diagnostics and Settings tabs, built from grouped native-style lists.

// MARK: - Grouped list building blocks

struct SettingsGroup<Content: View>: View {
    var title: String? = nil
    var footer: String? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 4)
            }
            VStack(spacing: 0) { content }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07)))
            if let footer {
                Text(footer).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            }
        }
    }
}

struct RowDivider: View {
    var inset: CGFloat = 14
    var body: some View { Divider().padding(.leading, inset) }
}

/// Small coloured symbol tile, as in System Settings.
struct IconTile: View {
    let symbol: String
    var tint: Color = .accentColor
    var size: CGFloat = 24
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.52, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint.gradient, in: RoundedRectangle(cornerRadius: size * 0.26))
    }
}

struct SettingsRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var tint: Color = .accentColor
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            if let symbol { IconTile(symbol: symbol, tint: tint) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .frame(minHeight: 40)
    }
}

extension SettingsRow where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil, tint: Color = .accentColor) {
        self.init(title: title, subtitle: subtitle, symbol: symbol, tint: tint) { EmptyView() }
    }
}

enum Health {
    case good, warn, bad, idle
    var color: Color {
        switch self {
        case .good: .green
        case .warn: .orange
        case .bad: .red
        case .idle: .secondary.opacity(0.5)
        }
    }
}

struct StatusDot: View {
    let health: Health
    var body: some View { Circle().fill(health.color).frame(width: 7, height: 7) }
}

/// "● Text" status label used as a row trailing value.
struct StatusText: View {
    let health: Health
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            StatusDot(health: health)
            Text(text).foregroundStyle(.secondary)
        }
        .font(.callout)
    }
}

// MARK: - Devices

struct DevicesPane: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        let visible = c.profiles.filter { !$0.device.isOwnedBySpatialBridge && $0.device.transport != .aggregate }
        let hp = visible.filter(\.isEligible)
        let others = visible.filter { !$0.isEligible }

        VStack(alignment: .leading, spacing: 22) {
            PaneHeader(title: "Devices", subtitle: "Headphones are detected automatically, whatever the brand or connection. If a device is detected wrongly, change it here.")

            SettingsGroup(title: "Spatial Audio plays on") {
                ActiveHeadphonesRow()
                RowDivider()
                SettingsRow(title: "Choose headphones", subtitle: "Automatic uses the most recently connected pair.") {
                    Picker("", selection: Binding(get: { c.prefs.preferredHeadphoneUID ?? "" },
                                                  set: { c.selectHeadphones($0.isEmpty ? nil : $0) })) {
                        Text("Automatic").tag("")
                        if !hp.isEmpty { Divider() }
                        ForEach(hp) { Text($0.device.name).tag($0.device.uid) }
                    }
                    .labelsHidden().fixedSize()
                }
            }

            SettingsGroup(title: "Headphones", footer: hp.isEmpty ? "Connect headphones by Bluetooth, USB, a wireless dongle or the headphone jack." : nil) {
                if hp.isEmpty {
                    SettingsRow(title: "No headphones connected", symbol: "headphones", tint: .gray)
                }
                ForEach(hp) { p in
                    DeviceListRow(profile: p)
                    if p.id != hp.last?.id { RowDivider(inset: 56) }
                }
            }

            if !others.isEmpty {
                SettingsGroup(title: "Speakers and other outputs", footer: "Use “Treat as Headphones” for headphones connected through a dock, DAC or audio interface.") {
                    ForEach(others) { p in
                        DeviceListRow(profile: p)
                        if p.id != others.last?.id { RowDivider(inset: 56) }
                    }
                }
            }
        }
    }
}

struct ActiveHeadphonesRow: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: c.activeHeadphones == nil ? "headphones.slash" : "headphones")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(c.activeHeadphones == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.accentColor))
                .frame(width: 44, height: 44)
                .background(Color.accentColor.opacity(c.activeHeadphones == nil ? 0 : 0.12), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(c.activeHeadphones == nil ? 0.1 : 0)))
            VStack(alignment: .leading, spacing: 3) {
                Text(c.activeHeadphones?.device.name ?? "No headphones").font(.headline)
                Text(c.activeStateSummary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let f = c.formatLabel { FormatBadge(text: f) }
        }
        .padding(14)
    }
}

struct DeviceListRow: View {
    @EnvironmentObject var c: AppController
    let profile: DeviceCapabilityProfile
    @State private var expanded = false

    private var override: Bool? { c.prefs.headphoneOverrides[profile.device.uid] }

    var body: some View {
        let d = profile.device
        let isActive = c.activeHeadphones?.device.uid == d.uid
        let isDefault = c.defaultOutputUID == d.uid
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: DeviceGlyph.symbol(for: d, isHeadphones: profile.isEligible))
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(d.name).lineLimit(1)
                        if isActive { Chip(text: "Spatial Audio", tint: .accentColor) }
                        if isDefault { Chip(text: "Sound output", tint: .secondary) }
                    }
                    Text(summary(d)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Menu {
                    Picker("Treat as", selection: Binding(get: { override.map { $0 ? 1 : 2 } ?? 0 },
                                                          set: { c.setOverride(d.uid, isHeadphones: $0 == 0 ? nil : $0 == 1) })) {
                        Text("Automatic (\(profile.confidence >= .possible && override == nil ? "headphones" : override == nil ? "speakers" : "detected"))").tag(0)
                        Text("Headphones").tag(1)
                        Text("Speakers").tag(2)
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(override == nil ? "Automatic" : (override! ? "Headphones" : "Speakers"))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .foregroundStyle(.secondary)
                Button { withAnimation(.snappy(duration: 0.2)) { expanded.toggle() } } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.tertiary)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Details")
            }
            if expanded {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                    detail("Connection", d.transport.label)
                    detail("Channels", "\(d.outputChannels) out" + (d.hasInput ? " · \(d.inputChannels) in (microphone)" : ""))
                    detail("Sample rates", d.availableSampleRates.map { rateText($0) }.joined(separator: ", ").ifEmpty("—"))
                    detail("Detected as", "\(confidenceText) — \(profile.reasons.joined(separator: "; "))")
                    detail("ID", d.uid)
                }
                .font(.caption)
                .textSelection(.enabled)
                .padding(.leading, 42).padding(.top, 10)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    private func detail(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(v).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var confidenceText: String {
        switch profile.confidence {
        case .certain: "headphones (certain)"
        case .likely: "headphones (likely)"
        case .possible: "headphones (possible)"
        case .notHeadphones: "not headphones"
        }
    }

    private func summary(_ d: AudioDeviceInfo) -> String {
        let ch = d.outputChannels == 2 ? "Stereo" : d.outputChannels == 1 ? "Mono" : "\(d.outputChannels) ch"
        return "\(d.transport.label) · \(rateText(d.nominalSampleRate)) · \(ch)"
    }

    private func rateText(_ r: Double) -> String {
        r.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(r / 1000)) kHz" : String(format: "%.1f kHz", r / 1000)
    }
}

// MARK: - Diagnostics

struct DiagnosticsPane: View {
    @EnvironmentObject var c: AppController
    @State private var showReport = false
    @State private var copied = false

    private var s: SpatialEngineStatus? { c.engineStatus.flatMap { $0.isRunning ? $0 : nil } }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top) {
                PaneHeader(title: "Diagnostics", subtitle: "Live engine status and a quick health check.")
                Spacer()
                Button { c.restartEngine() } label: { Label("Restart Engine", systemImage: "arrow.clockwise") }
                    .disabled(c.engineStatus == nil)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                StatusTile(title: "Engine", value: s == nil ? "Stopped" : "Running",
                           detail: engineDetail, health: s == nil ? .idle : (s?.lastError == nil ? .good : .warn))
                formatTile
                StatusTile(title: "Sample rate", value: s.map { rateText($0.sampleRate) } ?? "—",
                           detail: s.map { "\($0.inputChannels) channels in" } ?? "No signal path", health: s == nil ? .idle : .good)
                StatusTile(title: "Dropouts", value: s.map { "\($0.underruns)" } ?? "—",
                           detail: "Since the engine started", health: s == nil ? .idle : (s!.underruns == 0 ? .good : .warn))
                StatusTile(title: "Stereo upmix", value: s.map { $0.upmixActive ? "Active" : "Idle" } ?? "—",
                           detail: "Mode: \(c.stereoStyle.shortTitle)", health: s?.upmixActive == true ? .good : .idle)
                renderingTile
                StatusTile(title: "Head profile", value: s.map { $0.personalizedHRTFActive ? "Personalized" : "Generic" } ?? "—",
                           detail: c.mode == .off ? "Spatial Audio off" : "Spatial Audio on", health: s == nil ? .idle : .good)
                StatusTile(title: "Output latency", value: latencyText ?? "—",
                           detail: c.activeHeadphones?.device.name ?? "No headphones", health: latencyText == nil ? .idle : .good)
            }

            SettingsGroup(title: "Health check") {
                check("Audio Works output", ok: c.driverState == .active && !c.driverUpdateAvailable,
                      detail: driverText,
                      action: c.driverState != .active ? ("Install", { c.installDriver() })
                            : c.driverUpdateAvailable ? ("Update", { c.installDriver() }) : nil)
                RowDivider()
                check("Headphones", ok: c.activeHeadphones != nil,
                      detail: c.activeHeadphones?.device.name ?? "None connected", action: nil)
                RowDivider()
                let selected = c.defaultOutputUID == SpatialBridgeIDs.loopbackDeviceUID
                check("Sound output", ok: selected || c.route == .off || c.route == .native,
                      detail: c.defaultOutputName, action: selected || c.driverState != .active ? nil : ("Select Audio Works", { c.selectSpatialBridgeOutput() }))
                RowDivider()
                let mic = AVCaptureDevice.authorizationStatus(for: .audio)
                check("Microphone access", ok: mic == .authorized,
                      detail: mic == .authorized ? "Allowed — needed to read the Audio Works output" : "Needed to read the Audio Works output",
                      action: mic == .authorized ? nil : ("Open Settings", { Privacy.open("Privacy_Microphone") }))
                RowDivider()
                check("Apple Music Dolby Atmos", ok: c.musicAtmosSetting == .automatic,
                      detail: c.musicAtmosSetting.label, action: c.musicAtmosSetting == .automatic ? nil : ("Set to Automatic", { c.setMusicAtmosAutomatic() }))
                if let s, s.effectiveMode != .off, s.systemTuningActive {
                    RowDivider()
                    check("Apple headphone tuning", ok: s.tuningDifferences.isEmpty,
                          detail: s.tuningDifferences.isEmpty
                            ? "Running exactly on the macOS settings: \(s.tuningVerified) values read back from the renderer match the system files. No fallback."
                              + (s.inputChannels == 16 ? " Layout 9.1.6: 12 speakers are Apple-tuned, the 4 extra (wides, top-middle) use standard positions." : s.inputChannels == 12 ? " Layout 7.1.4: all 12 speakers are Apple-tuned." : "")
                            : "\(s.tuningDifferences.count) of \(s.tuningVerified + s.tuningDifferences.count) values differ from the system files: \(s.tuningDifferences.prefix(4).joined(separator: ", "))",
                          action: nil)
                }
                if let s, s.effectiveMode != .off, let f = s.tuningFallback {
                    RowDivider()
                    check("Apple tuning fallback", ok: false, detail: f, action: nil)
                }
                if let e = s?.lastError ?? c.engineStatus?.lastError {
                    RowDivider()
                    check("Engine error", ok: false, detail: e, action: nil)
                }
            }

            SettingsGroup(title: "Technical report") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Button { withAnimation(.snappy(duration: 0.2)) { showReport.toggle() } } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                                    .rotationEffect(.degrees(showReport ? 90 : 0))
                                Text(showReport ? "Hide report" : "Show report")
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(c.diagnosticsReport(), forType: .string)
                            copied = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                        } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                    }
                    if showReport {
                        ScrollView(.horizontal) {
                            Text(c.diagnosticsReport())
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize()
                                .padding(10)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
                .padding(14)
            }
        }
        .onAppear { c.refreshMusicSetting() }
    }

    @ViewBuilder private var renderingTile: some View {
        if let s, s.effectiveMode != .off {
            if s.systemTuningActive {
                StatusTile(title: "Rendering", value: "Apple tuning",
                           detail: s.tuningDifferences.isEmpty ? "Exact · \(s.tuningVerified) values verified" : "\(s.tuningDifferences.count) values differ",
                           health: s.tuningDifferences.isEmpty ? .good : .warn)
            } else {
                StatusTile(title: "Rendering", value: s.tuningFallback == nil ? "Dry" : "Dry (fallback)",
                           detail: s.tuningFallback == nil ? "Speakers only, no room" : "Apple tuning not in use", health: s.tuningFallback == nil ? .good : .warn)
            }
        } else {
            StatusTile(title: "Rendering", value: "—", detail: s == nil ? "No signal path" : "Spatial Audio off", health: .idle)
        }
    }

    @ViewBuilder private var formatTile: some View {
        if let s, s.detectedFormat.label.hasPrefix("Dolby Atmos") {
            StatusTile(title: "Format", value: "", detail: s.detectedFormat.label.replacingOccurrences(of: "Dolby Atmos · ", with: "") + (s.detectedFormat == .atmos9_1_6 ? " · 6 overhead" : ""),
                       health: .good, valueView: AnyView(DolbyAtmosLabel(size: 15)))
        } else {
            StatusTile(title: "Format", value: s.map { $0.detectedFormat.label.replacingOccurrences(of: "Spatialize Stereo", with: "Stereo") } ?? "—",
                       detail: s?.upmixActive == true ? "Upmixed to 9.1.6" : (s == nil ? "Nothing playing" : "As received"), health: s == nil ? .idle : .good)
        }
    }

    private var engineDetail: String {
        switch c.engineSource {
        case .loopbackDevice?: return "Reading the Audio Works output"
        case .systemTap?: return "Capturing system audio"
        case .processTap?: return "Capturing app audio"
        default: return c.route == .off ? "Spatial route is off" : "Waiting for output"
        }
    }

    private var latencyText: String? {
        guard let s, let uid = c.activeHeadphones?.device.uid, let ms = s.outputLatencyMS[uid] else { return nil }
        return String(format: "%.0f ms", ms)
    }

    private var driverText: String {
        switch c.driverState {
        case .active:
            let n = c.device(SpatialBridgeIDs.loopbackDeviceUID)?.outputChannels ?? 0
            if c.driverUpdateAvailable { return "Update available — bit-perfect Atmos at any volume" }
            return "Installed · \(n) channels\(n == 16 ? " (9.1.6)" : n == 12 ? " (7.1.4)" : "")"
        case .installedNotLoaded: return "Installed but not loaded — reinstall"
        case .notInstalled: return "Not installed"
        }
    }

    private func rateText(_ r: Double) -> String {
        r.truncatingRemainder(dividingBy: 1000) == 0 ? "\(Int(r / 1000)) kHz" : String(format: "%.1f kHz", r / 1000)
    }

    private func check(_ title: String, ok: Bool, detail: String, action: (String, () -> Void)?) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(ok ? .green : .orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if let action { Button(action.0, action: action.1).disabled(c.busy) }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}

struct StatusTile: View {
    let title: String
    let value: String
    let detail: String
    let health: Health
    var valueView: AnyView? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                StatusDot(health: health)
                Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.4).foregroundStyle(.secondary)
            }
            Group {
                if let valueView { valueView } else {
                    Text(value).font(.system(size: 19, weight: .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            .frame(height: 24, alignment: .leading)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.07)))
    }
}

enum Privacy {
    static func open(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Settings

struct SettingsPane: View {
    @EnvironmentObject var c: AppController
    @State private var confirmUninstall = false

    static func layoutLabel(_ channels: Int) -> String {
        switch channels {
        case 16: return "9.1.6 · 16 speakers"
        case 12: return "7.1.4 · 12 speakers"
        case 0: return "—"
        default: return "\(channels) channels"
        }
    }

    private var layoutSubtitle: String {
        if c.driverState == .active && c.loopbackLayouts.count < 2 { return "Update the output below to switch between 9.1.6 and 7.1.4" }
        return c.loopbackChannels == 12
            ? "Every speaker sits where Apple's headphone tuning places it"
            : "Apple's tuning covers 12 of these 16; wides and top-middle use standard positions"
    }

    static func rateLabel(_ r: Double) -> String {
        let k = r / 1000
        return k == k.rounded() ? "\(Int(k)) kHz" : String(format: "%.1f kHz", k)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            PaneHeader(title: "Settings", subtitle: "Startup, the Audio Works output, permissions and app information.")

            SettingsGroup(title: "General") {
                SettingsRow(title: "Switch automatically", subtitle: "Use Audio Works as soon as headphones connect.", symbol: "headphones", tint: .blue) {
                    Toggle("", isOn: $c.autoActivate).toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                RowDivider(inset: 50)
                SettingsRow(title: "Open at login", subtitle: "Starts quietly in the background.", symbol: "power", tint: .gray) {
                    Toggle("", isOn: Binding(get: { c.launchAtLogin }, set: { c.setLaunchAtLogin($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
                RowDivider(inset: 50)
                SettingsRow(title: "Show in menu bar", subtitle: c.showMenuBarIcon ? nil : "Reopen Audio Works from Finder or Spotlight to see this window.", symbol: "menubar.rectangle", tint: .indigo) {
                    Toggle("", isOn: $c.showMenuBarIcon).toggleStyle(.switch).labelsHidden().controlSize(.small)
                }
            }

            SettingsGroup(title: "Audio Works output",
                          footer: "A virtual 9.1.6 Dolby Atmos output in /Library/Audio/Plug-Ins/HAL. Installing asks for your administrator password; System Integrity Protection stays on. Uninstalling switches back to your headphones and removes it completely.") {
                SettingsRow(title: "Status", symbol: "hifispeaker.2.fill", tint: .teal) {
                    StatusText(health: c.driverState == .active && !c.driverUpdateAvailable ? .good
                               : c.driverState == .notInstalled ? .idle : .warn, text: driverText)
                }
                RowDivider(inset: 50)
                SettingsRow(title: "Sample rate", subtitle: "Pick the rate your music is mastered at, or the highest",
                            symbol: "waveform", tint: .indigo) {
                    Picker("", selection: Binding(get: { c.loopbackRate }, set: { c.setLoopbackRate($0) })) {
                        ForEach(c.loopbackRates, id: \.self) { r in Text(Self.rateLabel(r)).tag(r) }
                        if !c.loopbackRates.contains(c.loopbackRate) { Text("—").tag(c.loopbackRate) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .disabled(c.driverState != .active || c.loopbackRates.isEmpty)
                }
                RowDivider(inset: 50)
                SettingsRow(title: "Bit depth", subtitle: "32-bit float keeps full precision; apps convert automatically",
                            symbol: "slider.vertical.3", tint: .indigo) {
                    Picker("", selection: Binding(get: { c.loopbackDepth ?? .float32 }, set: { c.setLoopbackDepth($0) })) {
                        ForEach(c.loopbackDepths.isEmpty ? [LoopbackFormat.BitDepth.float32] : c.loopbackDepths) { d in
                            Text(d.label).tag(d)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .disabled(c.driverState != .active || c.loopbackDepths.count < 2)
                }
                RowDivider(inset: 50)
                SettingsRow(title: "Speaker layout", subtitle: layoutSubtitle, symbol: "dot.radiowaves.left.and.right", tint: .indigo) {
                    Picker("", selection: Binding(get: { c.loopbackChannels }, set: { c.setLoopbackChannels($0) })) {
                        ForEach(c.loopbackLayouts, id: \.self) { n in Text(Self.layoutLabel(n)).tag(n) }
                        if !c.loopbackLayouts.contains(c.loopbackChannels) { Text(Self.layoutLabel(c.loopbackChannels)).tag(c.loopbackChannels) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .disabled(c.driverState != .active || c.loopbackLayouts.count < 2)
                }
                if c.driverUpdateAvailable {
                    RowDivider(inset: 50)
                    SettingsRow(title: "Driver update", subtitle: "Adds the 7.1.4 speaker layout that Apple's headphone tuning is made for",
                                symbol: "arrow.down.circle.fill", tint: .orange) {
                        Button("Update…") { c.installDriver() }.disabled(c.busy)
                    }
                }
                RowDivider(inset: 50)
                let selected = c.defaultOutputUID == SpatialBridgeIDs.loopbackDeviceUID
                SettingsRow(title: "Sound output", subtitle: c.defaultOutputName, symbol: "speaker.wave.2.fill", tint: .pink) {
                    if c.driverState == .active && !selected {
                        Button("Use Audio Works") { c.selectSpatialBridgeOutput() }
                    } else if selected {
                        StatusText(health: .good, text: "In use")
                    }
                }
                RowDivider(inset: 50)
                HStack(spacing: 8) {
                    Spacer()
                    if c.busy { ProgressView().controlSize(.small) }
                    Button(c.driverState == .notInstalled ? "Install…" : c.driverUpdateAvailable ? "Update…" : "Reinstall…") { c.installDriver() }
                        .disabled(c.busy)
                    Button("Uninstall…", role: .destructive) { confirmUninstall = true }
                        .disabled(c.busy || c.driverState == .notInstalled)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
            .confirmationDialog("Uninstall the Audio Works output?", isPresented: $confirmUninstall) {
                Button("Uninstall", role: .destructive) { c.uninstallDriver() }
            } message: {
                Text("Sound switches back to your headphones or speakers. Dolby Atmos playback through Audio Works stops until you install it again.")
            }

            SettingsGroup(title: "Apple Music") {
                SettingsRow(title: "Dolby Atmos", subtitle: c.musicAtmosSetting == .automatic
                            ? "Automatic — Music sends the full 9.1.6 mix to Audio Works."
                            : "Set it to Automatic. “Always On” makes Music send stereo to non-Apple outputs.",
                            symbol: "music.note", tint: .red) {
                    if c.musicAtmosSetting == .automatic {
                        StatusText(health: .good, text: "Automatic")
                    } else {
                        Button("Set to Automatic") { c.setMusicAtmosAutomatic() }
                    }
                }
            }

            SettingsGroup(title: "Permissions",
                          footer: "Audio Works never records or saves audio. These permissions let it read sound in real time and play it back on your devices.") {
                let mic = AVCaptureDevice.authorizationStatus(for: .audio)
                SettingsRow(title: "Microphone", subtitle: "Reads the Audio Works output. Your microphone is used only while you run Auto-align > Measure.", symbol: "mic.fill", tint: .orange) {
                    HStack(spacing: 10) {
                        StatusText(health: mic == .authorized ? .good : mic == .notDetermined ? .idle : .bad,
                                   text: mic == .authorized ? "Allowed" : mic == .notDetermined ? "Not asked yet" : "Denied")
                        if mic != .authorized { Button("Open Settings") { Privacy.open("Privacy_Microphone") } }
                    }
                }
                RowDivider(inset: 50)
                SettingsRow(title: "System Audio Recording", subtitle: "Needed only to route individual apps. macOS asks the first time.", symbol: "waveform", tint: .purple) {
                    Button("Open Settings") { Privacy.open("Privacy_AudioCapture") }
                }
            }

            SettingsGroup(title: "About") {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Audio Works").font(.headline)
                        Text("Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("Dolby Atmos, multi-output and per-app routing for any headphones and speakers.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(14)
            }
        }
        .onAppear { c.refreshMusicSetting() }
    }

    private var driverText: String {
        switch c.driverState {
        case .active:
            let n = c.device(SpatialBridgeIDs.loopbackDeviceUID)?.outputChannels ?? 0
            if c.driverUpdateAvailable { return "Update available" }
            return "Installed · \(n == 16 ? "9.1.6" : n == 12 ? "7.1.4" : "\(n) ch")"
        case .installedNotLoaded: return "Needs reinstall"
        case .notInstalled: return "Not installed"
        }
    }
}
