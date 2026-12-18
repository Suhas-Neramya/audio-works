import AppKit
import SpatialBridgeCore
import SwiftUI

enum Pane: String, CaseIterable, Identifiable {
    case overview = "Spatial Audio", outputs = "Outputs", apps = "Apps", equalizer = "Equalizer"
    case headphones = "Devices", diagnostics = "Diagnostics", settings = "Settings"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: "waveform.circle"
        case .outputs: "hifispeaker.2"
        case .apps: "square.grid.2x2"
        case .equalizer: "slider.vertical.3"
        case .headphones: "headphones"
        case .diagnostics: "stethoscope"
        case .settings: "gearshape"
        }
    }
}

struct MainView: View {
    @EnvironmentObject var c: AppController
    @State private var pane: Pane? = .overview

    var body: some View {
        NavigationSplitView {
            List(selection: $pane) {
                Section("Listen") {
                    ForEach([Pane.overview, .outputs, .apps, .equalizer]) { p in Label(p.rawValue, systemImage: p.symbol).tag(p) }
                }
                Section("Setup") {
                    ForEach([Pane.headphones, .diagnostics, .settings]) { p in Label(p.rawValue, systemImage: p.symbol).tag(p) }
                }
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let err = c.lastError {
                        ErrorBanner(text: err) { c.lastError = nil }
                    }
                    switch pane ?? .overview {
                    case .overview: OverviewPane()
                    case .outputs: OutputsPane()
                    case .apps: AppsPane()
                    case .equalizer: EqualizerPane()
                    case .headphones: DevicesPane()
                    case .diagnostics: DiagnosticsPane()
                    case .settings: SettingsPane()
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onChange(of: c.requestedPane) { _, p in
            if let p { pane = p; c.requestedPane = nil }
        }
    }
}

struct ErrorBanner: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.callout).textSelection(.enabled)
            Spacer()
            Button("Dismiss", action: dismiss).buttonStyle(.borderless)
        }
        .padding(12)
        .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct Card<Content: View>: View {
    let title: String
    var symbol: String? = nil
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                if let symbol { Image(systemName: symbol).foregroundStyle(.secondary) }
                Text(title).font(.headline)
            }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.07)))
    }
}

// MARK: Overview

struct OverviewPane: View {
    @EnvironmentObject var c: AppController
    @State private var showAdvanced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            PaneHeader(title: "Spatial Audio", subtitle: "Dolby Atmos and 3D sound on any headphones.")
            NowPlayingCard(status: c.engineStatus.flatMap { $0.isRunning ? $0 : nil }, allows3D: true)
            if c.showsAppleSpatialHint { AppleSpatialHint() }
            SetupChecklist()
            Card(title: "Sound", symbol: "move.3d") { SoundControls() }
            Card(title: "Source", symbol: "arrow.triangle.branch") {
                VStack(spacing: 6) {
                    ForEach([SpatialRoute.atmosEngine, .stereoEngine, .off]) { r in RouteRow(route: r) }
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        RouteRow(route: .native).padding(.top, 6)
                        if c.route == .native { NativeDetail() }
                    }
                    .font(.callout)
                    .padding(.top, 4)
                }
            }
            if c.engineStatus?.isRunning == true {
                DisclosureGroup("Channel meters") { EngineMeters(title: "Incoming channels").padding(.top, 8) }
                    .font(.callout)
            }
        }
        .onAppear { c.refreshMusicSetting() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in c.refreshMusicSetting() }
    }
}

/// Only what still needs doing: each item is a check or an action.
struct SetupChecklist: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        let selected = c.defaultOutputUID == SpatialBridgeIDs.loopbackDeviceUID
        let usesAtmosPath = c.route == .atmosEngine || c.multiOutputEnabled
        let items: [(ok: Bool, text: String, action: String?, run: () -> Void)] = [
            (c.driverState == .active && !c.driverUpdateAvailable,
             c.driverState != .active ? "Install the Audio Works output (admin password)"
                : c.driverUpdateAvailable ? "Update the Audio Works output (bit-perfect Atmos at any volume)" : "Audio Works output installed",
             c.driverState != .active ? "Install" : c.driverUpdateAvailable ? "Update" : nil, { c.installDriver() }),
            (!usesAtmosPath || selected, selected ? "“Audio Works” is the Sound output" : "Select “Audio Works” as the Sound output", (usesAtmosPath && !selected && c.driverState == .active) ? "Select" : nil, { c.selectSpatialBridgeOutput() }),
            (c.musicAtmosSetting == .automatic, c.musicAtmosSetting == .automatic ? "Apple Music Dolby Atmos: Automatic" : "Apple Music Dolby Atmos is \(c.musicAtmosSetting.label) — set it to Automatic", c.musicAtmosSetting == .automatic ? nil : "Fix", { c.setMusicAtmosAutomatic() }),
        ]
        if items.contains(where: { !$0.ok }) {
            Card(title: "Setup", symbol: "checklist") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(items.indices, id: \.self) { i in
                        let it = items[i]
                        HStack(spacing: 8) {
                            Image(systemName: it.ok ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(it.ok ? .green : .orange)
                            Text(it.text).font(.callout).foregroundStyle(it.ok ? .secondary : .primary)
                            Spacer()
                            if let a = it.action { Button(a, action: it.run).disabled(c.busy) }
                        }
                    }
                }
            }
        }
    }
}

struct SoundControls: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Spatial Audio").font(.body.weight(.medium))
                    Text(c.mode == .off ? "Off — every channel folded to plain stereo" : "On — each speaker placed around you in 3D")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(get: { c.mode != .off }, set: { c.mode = $0 ? .fixed : .off })).toggleStyle(.switch).labelsHidden()
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Stereo music").font(.callout).foregroundStyle(.secondary)
                    Spacer()
                    Text("Dolby Atmos and surround always play unchanged").font(.caption).foregroundStyle(.tertiary)
                }
                StereoStylePicker(selection: $c.stereoStyle, compact: false)
                    .frame(maxWidth: 520)
                    .disabled(c.mode == .off)
                    .opacity(c.mode == .off ? 0.5 : 1)
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    Text("Head profile").foregroundStyle(.secondary)
                    Picker("", selection: $c.hrtf) {
                        Text("Personalized (auto)").tag(HRTFMode.auto)
                        Text("Personalized").tag(HRTFMode.on)
                        Text("Generic").tag(HRTFMode.off)
                    }
                    .labelsHidden().frame(maxWidth: 260, alignment: .leading)
                    .disabled(c.mode == .off)
                }
                GridRow {
                    Text("Output gain").foregroundStyle(.secondary)
                    HStack {
                        Slider(value: Binding(get: { c.outputGainDB }, set: { c.outputGainDB = ($0 * 2).rounded() / 2 }), in: -12...12).frame(maxWidth: 220)
                        Text(String(format: "%+.1f dB", c.outputGainDB)).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .font(.callout)
        }
    }
}

struct StatusHeader: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: c.activeHeadphones == nil ? "headphones.slash" : "headphones")
                .font(.system(size: 34, weight: .light))
                .frame(width: 56, height: 56)
                .background(.tint.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(c.activeHeadphones?.device.name ?? "No headphones").font(.title2.weight(.semibold))
                Text(c.activeStateSummary).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if let f = c.formatLabel { FormatBadge(text: f) }
                    Text("Sound output: \(c.defaultOutputName)").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }
}

struct FormatBadge: View {
    let text: String
    var body: some View {
        Group {
            if text.hasPrefix("Dolby Atmos") {
                HStack(spacing: 4) {
                    DolbyMark().frame(width: 13, height: 10)
                    Text(text)
                }
            } else {
                Label(text, systemImage: "dot.radiowaves.left.and.right")
            }
        }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.tint.opacity(0.15), in: Capsule())
    }
}

struct RouteRow: View {
    @EnvironmentObject var c: AppController
    let route: SpatialRoute
    var body: some View {
        Button { c.route = route } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: c.route == route ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(c.route == route ? Color.accentColor : .secondary)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if route == .atmosEngine { DolbyMark().frame(width: 16, height: 12) }
                        Text(route.title).font(.body.weight(.medium))
                    }
                    Text(route.subtitle).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if route == .native && !c.builtInSpeakersAvailable {
                    Text("Needs built-in speakers").font(.caption2).foregroundStyle(.orange)
                }
                if route == .atmosEngine && c.driverState != .active {
                    Text("Driver required").font(.caption2).foregroundStyle(.orange)
                }
            }
            .contentShape(Rectangle())
            .padding(10)
            .background(c.route == route ? Color.accentColor.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

struct RouteDetail: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        switch c.route {
        case .native: NativeDetail()
        case .atmosEngine: AtmosDetail()
        case .stereoEngine: EngineMeters(title: "Stereo spatializer")
        case .off: EmptyView()
        }
    }
}

struct NativeDetail: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        Card(title: "Built-in speaker aggregate (experimental)", symbol: "flask") {
            if let hp = c.activeHeadphones, let uid = c.nativeRouteUID {
                let selected = c.defaultOutputUID == uid
                HStack {
                    Label(selected ? "Active in the Sound menu" : "Available in the Sound menu",
                          systemImage: selected ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(selected ? .green : .secondary)
                    Spacer()
                    if !selected { Button("Select “\(hp.device.name) – Spatial Audio”") { c.useNativeRouteNow() } }
                }
                Text("This output uses macOS’s own spatial pipeline for the built-in speakers and plays it on your headphones. Only AVFoundation players (IINA, mpv with --ao=avfoundation) engage it. In testing on macOS 27, macOS showed no Spatial Audio section or Dolby Atmos label and no volume control for it. For Dolby Atmos use the Atmos route.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if !c.builtInSpeakersAvailable {
                Text("This Mac has no built-in speakers, which the native route uses as its Spatial Audio anchor. Use the Dolby Atmos route instead.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Connect headphones to create the native route.").foregroundStyle(.secondary)
            }
        }
    }
}

struct AtmosDetail: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        VStack(spacing: 18) {
            Card(title: "Audio Works Atmos output (9.1.6)", symbol: "hifispeaker.2") {
                switch c.driverState {
                case .notInstalled:
                    Text("Installs a virtual 16-channel Dolby Atmos 9.1.6 output into /Library/Audio/Plug-Ins/HAL (administrator password required; SIP stays enabled). It appears as “Audio Works” in the Sound menu.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Button(c.busy ? "Installing…" : "Install Audio Works Output") { c.installDriver() }.disabled(c.busy)
                case .installedNotLoaded:
                    Text("The driver is installed but Core Audio hasn’t loaded it yet. Reinstall to restart Core Audio.").font(.callout)
                    Button("Reinstall") { c.installDriver() }.disabled(c.busy)
                case .active:
                    let selected = c.defaultOutputUID == SpatialBridgeIDs.loopbackDeviceUID
                    HStack {
                        Label(selected ? "“Audio Works” is the system output" : "“Audio Works” is not selected",
                              systemImage: selected ? "checkmark.circle.fill" : "circle.dashed")
                            .foregroundStyle(selected ? .green : .secondary)
                        Spacer()
                        if !selected { Button("Select Audio Works") { c.selectSpatialBridgeOutput() }.disabled(c.activeHeadphones == nil) }
                    }
                    HStack {
                        Label("Apple Music Dolby Atmos: \(c.musicAtmosSetting.label)",
                              systemImage: c.musicAtmosSetting == .automatic ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(c.musicAtmosSetting == .automatic ? .green : .orange)
                        Spacer()
                        if c.musicAtmosSetting != .automatic {
                            Button("Set to Automatic") { c.setMusicAtmosAutomatic() }
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("With Dolby Atmos on **Automatic**, Apple Music decodes Atmos to 9.1.6 for this output (adding front-wide and top-middle speakers to 7.1.4) and Apple’s spatial renderer turns the 16 channels into binaural audio on your headphones. (“Always On” makes Music send stereo instead.)")
                        Text("Apple TV, browsers, IINA and games send 5.1/7.1 to it the same way. The menu bar volume controls Audio Works as usual.")
                    }
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if c.driverState == .active { EngineMeters(title: "Incoming channels") }
        }
    }
}

struct EngineMeters: View {
    @EnvironmentObject var c: AppController
    let title: String
    static let labels714 = ["L", "R", "C", "LFE", "Ls", "Rs", "Rls", "Rrs", "Vhl", "Vhr", "Ltr", "Rtr"]
    static let labels916 = ["L", "R", "C", "LFE", "Ls", "Rs", "Rls", "Rrs", "Lw", "Rw", "Vhl", "Vhr", "Ltm", "Rtm", "Ltr", "Rtr"]

    /// Friendly speaker name for a channel label ("Ltm" -> "Top middle left").
    static func speakerName(_ label: String) -> String {
        let names: [String: String] = [
            "L": "Front left", "R": "Front right", "C": "Centre", "LFE": "Subwoofer", "LFE2": "Subwoofer 2",
            "Ls": "Side left", "Rs": "Side right", "Lsd": "Side left", "Rsd": "Side right",
            "Rls": "Rear left", "Rrs": "Rear right", "Cs": "Rear centre", "Lc": "Front left centre", "Rc": "Front right centre",
            "Lw": "Wide left", "Rw": "Wide right", "Vhl": "Top front left", "Vhr": "Top front right", "Vhc": "Top front centre",
            "Ltm": "Top middle left", "Rtm": "Top middle right", "Ts": "Top centre",
            "Ltr": "Top rear left", "Rtr": "Top rear right", "Tbl": "Top rear left", "Tbr": "Top rear right", "Tbc": "Top rear centre",
        ]
        return names[label].map { "\($0) (\(label))" } ?? label
    }

    static func channelLabel(_ i: Int, count: Int) -> String {
        switch count {
        case 16: return labels916[i]
        case 12: return labels714[i]
        case 2: return ["L", "R"][i]
        default: return "\(i + 1)"
        }
    }

    var body: some View {
        Card(title: title, symbol: "chart.bar") {
            if let s = c.engineStatus, s.isRunning {
                HStack {
                    FormatBadge(text: s.detectedFormat.label)
                    Text("\(s.inputChannels) ch · \(Int(s.sampleRate)) Hz").font(.caption).foregroundStyle(.secondary)
                    if s.personalizedHRTFActive { Text("Personalized HRTF").font(.caption).foregroundStyle(.green) }
                    Spacer()
                    if s.underruns > 0 { Text("\(s.underruns) dropouts").font(.caption).foregroundStyle(.orange) }
                }
                HStack(alignment: .bottom, spacing: 6) {
                    ForEach(Array(s.channelLevels.enumerated()), id: \.offset) { i, level in
                        VStack(spacing: 4) {
                            LevelBar(level: level)
                            Text(Self.channelLabel(i, count: s.channelLevels.count))
                                .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(height: 90)
                if let e = s.lastError { Text(e).font(.caption).foregroundStyle(.orange) }
            } else {
                Text(c.activeHeadphones == nil ? "Connect headphones." : "The engine starts when the matching output is selected in the Sound menu.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

struct LevelBar: View {
    let level: Float
    var body: some View {
        GeometryReader { g in
            let db = 20 * log10(max(level, 1e-5))
            let frac = CGFloat(max(0, min(1, (db + 60) / 60)))
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 3).fill(.quaternary)
                RoundedRectangle(cornerRadius: 3).fill(frac > 0.9 ? Color.orange : Color.accentColor)
                    .frame(height: g.size.height * frac)
            }
        }
        .frame(width: 18)
        .animation(.linear(duration: 0.1), value: level)
    }
}

struct ModeControls: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if c.route == .native {
                Text("macOS owns the mode for the native route: open Control Centre → Sound → Spatial Audio while media is playing.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Picker("Mode", selection: $c.mode) {
                    Text("Off").tag(SpatialRenderMode.off)
                    Text("Fixed").tag(SpatialRenderMode.fixed)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                HStack(spacing: 24) {
                    Picker("HRTF", selection: $c.hrtf) {
                        Text("Personalized (auto)").tag(HRTFMode.auto)
                        Text("Personalized").tag(HRTFMode.on)
                        Text("Generic").tag(HRTFMode.off)
                    }
                    .frame(maxWidth: 260)
                    Picker("Stereo music", selection: $c.stereoStyle) {
                        ForEach(StereoStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .frame(maxWidth: 320)
                    .help("How ordinary 2-channel stereo is played. Dolby Atmos and surround content are never changed by this setting.")
                }
                Picker("Surround & Atmos", selection: $c.tuning) {
                    Text("Apple tuning (with room)").tag(RenderTuning.system)
                    Text("Dry (speakers only)").tag(RenderTuning.dry)
                }
                .frame(maxWidth: 420)
                .help("Apple tuning loads the settings macOS uses for its own Spatial Audio on headphones: Apple's speaker positions, listening room and bass level. Dry places the speakers with no room.")
                HStack {
                    Text("Output gain")
                    Slider(value: Binding(get: { c.outputGainDB }, set: { c.outputGainDB = ($0 * 2).rounded() / 2 }), in: -12...12).frame(maxWidth: 240)
                    Text(String(format: "%+.1f dB", c.outputGainDB)).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: Menu bar

struct MenuBarView: View {
    @EnvironmentObject var c: AppController

    private var status: SpatialEngineStatus? { c.engineStatus.flatMap { $0.isRunning ? $0 : nil } }
    private var spatialOn: Bool { c.route != .off && c.route != .native && c.mode != .off }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            NowPlayingCard(status: status)
            if let warning = setupWarning { warning }
            VStack(spacing: 0) {
                MenuSwitchRow(symbol: "move.3d", title: "Spatial Audio",
                              subtitle: spatialOn ? "3D on your headphones" : "Normal stereo",
                              isOn: Binding(get: { spatialOn }, set: setSpatial))
                if spatialOn {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 4) {
                            Text("Stereo music").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            Spacer()
                            Text("Atmos plays unchanged").font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                        StereoStylePicker(selection: $c.stereoStyle, compact: true)
                    }
                    .padding(.horizontal, 8).padding(.bottom, 10)
                }
                if c.driverState == .active {
                    Divider().padding(.leading, 40)
                    MenuSwitchRow(symbol: "point.3.filled.connected.trianglepath.dotted", title: "Multi-Output",
                                  subtitle: multiSubtitle, isOn: $c.multiOutputEnabled) {
                        c.requestedPane = .outputs; WindowOpener.open()
                    }
                }
            }
            .padding(.vertical, 4)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Button { WindowOpener.open() } label: { Label("Open Audio Works", systemImage: "macwindow") }
                Spacer()
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                    .help("Quit Audio Works (restores normal audio)")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
        }
        .padding(14)
        .frame(width: 340)
    }

    private func setSpatial(_ on: Bool) {
        if on {
            if c.route == .off || c.route == .native { c.route = .atmosEngine }
            c.mode = .fixed
        } else {
            c.mode = .off
        }
    }

    private var multiSubtitle: String {
        guard c.multiOutputEnabled else { return "One output" }
        let names = c.activeTargets.map { c.shortName($0.deviceUID) }
        return names.isEmpty ? "No outputs selected" : names.joined(separator: " + ")
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: c.activeHeadphones == nil ? "headphones.slash" : "headphones")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(c.activeHeadphones == nil ? Color.secondary : .white)
                .frame(width: 32, height: 32)
                .background(c.activeHeadphones == nil ? AnyShapeStyle(.quaternary) : AnyShapeStyle(Color.accentColor), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(c.activeHeadphones?.device.name ?? "No headphones").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(headerSubtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private var headerSubtitle: String {
        if c.activeHeadphones == nil && !c.multiOutputActive { return "Connect headphones to start" }
        if c.engineStatus?.isRunning == true { return c.multiOutputActive ? "Playing through Audio Works · \(c.activeTargets.count) outputs" : "Playing through Audio Works" }
        return "Not active"
    }

    @ViewBuilder private var setupWarning: (some View)? {
        if c.driverState != .active {
            WarningRow(text: "Audio Works output not installed", action: "Install") { c.installDriver() }
        } else if c.driverUpdateAvailable {
            WarningRow(text: "Audio Works output update: bit-perfect Atmos at any volume", action: "Update") { c.installDriver() }
        } else if (c.activeHeadphones != nil || c.multiOutputActive), c.route != .off, c.route != .native,
                  c.defaultOutputUID != SpatialBridgeIDs.loopbackDeviceUID, c.route != .stereoEngine {
            WarningRow(text: "Sound output isn’t Audio Works", action: "Select") { c.selectSpatialBridgeOutput() }
        } else if c.musicAtmosSetting == .alwaysOn || c.musicAtmosSetting == .off {
            WarningRow(text: "Apple Music Atmos is set to \(c.musicAtmosSetting.label)", action: "Fix") { c.setMusicAtmosAutomatic() }
        }
    }
}

struct MenuSwitchRow: View {
    let symbol: String
    let title: String
    let subtitle: String
    @Binding var isOn: Bool
    var settings: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 26, height: 26)
                .foregroundStyle(isOn ? .white : .primary)
                .background(isOn ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                Text(subtitle).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 6)
            if let settings {
                Button(action: settings) { Image(systemName: "slider.horizontal.3") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("Outputs, delay and EQ")
            }
            Toggle("", isOn: $isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
    }
}

private extension SpatialRoute {
    var menuTitle: String {
        switch self {
        case .atmosEngine: "Dolby Atmos & Multichannel"
        case .stereoEngine: "Spatialize Stereo"
        case .native: "Built-in Speaker Aggregate"
        case .off: "Off (Normal Headphones)"
        }
    }
    var menuSymbol: String {
        switch self {
        case .atmosEngine: "hifispeaker.2"
        case .stereoEngine: "headphones"
        case .native: "flask"
        case .off: "speaker.slash"
        }
    }
}

struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MenuRow(configuration: configuration)
    }
    private struct MenuRow: View {
        let configuration: ButtonStyle.Configuration
        @State private var hover = false
        var body: some View {
            configuration.label
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hover ? 0.07 : 0)))
                .onHover { hover = $0 }
        }
    }
}

/// AirPods / Beats: macOS's own Spatial Audio must be off for Audio Works, or the 3D mix is spatialised twice.
struct AppleSpatialHint: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "airpodspro").font(.system(size: 15)).foregroundStyle(.secondary).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text("For the clearest sound on \(c.activeHeadphones?.device.name ?? "AirPods")").font(.callout.weight(.semibold))
                Text("While Audio Works is playing, open Control Centre › Sound and set Spatial Audio to Off. Audio Works already renders the 3D mix; macOS would otherwise spatialise it a second time and soften the detail.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Done") { c.appleSpatialHintDismissed = true }.controlSize(.small)
        }
        .padding(12)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct WarningRow: View {
    let text: String
    let action: String
    let perform: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.system(size: 11.5)).lineLimit(2)
            Spacer()
            Button(action, action: perform).controlSize(.small)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
    }
}

/// Live format + a top-down map of the virtual speakers, each lit by its own level.
struct NowPlayingCard: View {
    @EnvironmentObject var c: AppController
    let status: SpatialEngineStatus?
    /// The main window offers the 3D room; the menu bar keeps the compact top-down map.
    var allows3D = false

    private var labels: [String] {
        guard let s = status else { return [] }
        let n = s.channelLevels.count
        if s.upmixActive, n == 16 { return EngineMeters.labels916 }
        if let dev = c.devices.first(where: \.isSpatialBridgeLoopback), dev.outputChannelLayout.count == n,
           case .loopbackDevice? = c.engineSource {
            return dev.outputChannelLayout
        }
        return (0..<n).map { EngineMeters.channelLabel($0, count: n) }
    }

    private var isAtmos: Bool {
        guard let f = status?.detectedFormat else { return false }
        return f == .atmos7_1_4 || f == .atmos9_1_6 || f == .atmosExtended
    }

    @AppStorage("speakerView3D") private var show3D = true

    var body: some View {
        Group {
            if allows3D && show3D {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        info
                        Spacer(minLength: 8)
                        viewToggle
                    }
                    SpeakerScene3D(labels: labels, levels: status?.channelLevels ?? [], active: status != nil,
                                   solo: c.soloChannel, onSelect: status == nil ? nil : { c.toggleSolo($0) })
                        .frame(height: 320)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.white.opacity(0.06)))
                        .overlay(alignment: .bottomLeading) {
                            Text(status == nil ? "Drag to rotate · pinch to zoom · double-click to reset"
                                 : "Click a speaker to hear it alone · drag to rotate · double-click to reset")
                                .font(.system(size: 10)).foregroundStyle(Color.white.opacity(0.35))
                                .padding(10)
                                .allowsHitTesting(false)
                        }
                }
            } else {
                HStack(alignment: .center, spacing: 16) {
                    SpeakerMap(labels: labels, levels: status?.channelLevels ?? [], active: status != nil,
                               solo: c.soloChannel, onSelect: status == nil ? nil : { c.toggleSolo($0) })
                        .frame(width: 132, height: 144)
                    info
                    Spacer(minLength: 0)
                    if allows3D { viewToggle.frame(maxHeight: .infinity, alignment: .top) }
                }
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 14))
    }

    private var viewToggle: some View {
        Picker("View", selection: $show3D) {
            Text("3D").tag(true)
            Text("Top").tag(false)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Show the speakers as a 3D room or a top-down map")
    }

    @ViewBuilder private var soloBanner: some View {
        if let solo = c.soloChannel, status != nil {
            let name = solo < labels.count ? labels[solo] : "Channel \(solo + 1)"
            HStack(spacing: 6) {
                Image(systemName: "headphones").font(.system(size: 10, weight: .semibold))
                Text("Isolated: \(EngineMeters.speakerName(name))").font(.system(size: 11, weight: .semibold))
                Button { c.toggleSolo(nil) } label: {
                    Text("Hear all").font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.borderless)
            }
            .foregroundStyle(Color.yellow)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.yellow.opacity(0.12), in: Capsule())
        }
    }

    private var info: some View {
        VStack(alignment: .leading, spacing: 8) {
            soloBanner
            if let s = status, s.detectedFormat != .silence {
                if isAtmos {
                    DolbyAtmosLabel(size: 17, weight: .bold)
                } else {
                    Text(s.detectedFormat.shortTitle).font(.system(size: 17, weight: .bold))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(subtitle(s)).font(.system(size: 12, weight: .medium))
                    let playing = s.channelLevels.filter { SpeakerMap.amount($0) > 0.02 }.count
                    Text("\(playing) of \(s.channelLevels.count) speakers active")
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                }
                Text("\(Int(s.sampleRate / 1000)) kHz · \(s.inputChannels) ch\(s.personalizedHRTFActive ? " · Personal HRTF" : "")")
                    .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.tertiary)
            } else {
                Text(status == nil ? "Idle" : "Nothing playing").font(.system(size: 17, weight: .bold)).foregroundStyle(.secondary)
                Text(status == nil ? "Audio Works isn’t processing" : "Play something to see it here")
                    .font(.system(size: 11.5)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }

    private func subtitle(_ s: SpatialEngineStatus) -> String {
        if s.upmixActive { return "Upmixed to 9.1.6" }
        switch s.detectedFormat {
        case .atmos9_1_6: return "9.1.6 · 6 overhead"
        case .atmos7_1_4: return "7.1.4 · 4 overhead"
        case .atmosExtended: return "Extended layout"
        case .surround7_1: return "7.1 surround"
        case .surround5_1: return "5.1 surround"
        case .stereo: return c.mode == .off ? "Stereo" : "Front speakers"
        case .mono: return "Mono"
        default: return ""
        }
    }
}

struct Chip: View {
    let text: String
    var tint: Color? = nil
    var body: some View {
        Text(text).font(.system(size: 9.5, weight: .semibold)).monospacedDigit()
            .foregroundStyle(tint == nil || tint == .secondary ? AnyShapeStyle(.secondary) : AnyShapeStyle(tint!))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(tint == nil || tint == .secondary ? AnyShapeStyle(.quaternary) : AnyShapeStyle(tint!.opacity(0.14)), in: Capsule())
    }
}

/// Top-down speaker layout: listener in the middle, front at the top. Every speaker is a small
/// meter: an outline that fills from the centre with that channel's level, and stays empty when
/// the channel is silent. Floor speakers are circles on the outer ring, height speakers are
/// rounded squares on the inner ring, LFE is the bar underneath.
struct SpeakerMap: View {
    let labels: [String]
    let levels: [Float]
    let active: Bool
    /// Isolated channel: drawn highlighted, the others dimmed.
    var solo: Int? = nil
    /// Click on a speaker (its index) or on empty space (nil). No handler: not clickable.
    var onSelect: ((Int?) -> Void)? = nil

    /// Where the engine renders each channel (SESpeakerLayout.forLabels): the views show the real
    /// virtual-speaker positions: side / rear surrounds at ±110° / ±150° in every layout.
    static func position(_ label: String, wides: Bool = true) -> (az: Double, el: Double)? {
        let side: Double = 110, rear: Double = 150
        switch label {
        case "C": return (0, 0)
        case "L": return (-30, 0)
        case "R": return (30, 0)
        case "Lc": return (-15, 0)
        case "Rc": return (15, 0)
        case "Lw": return (-60, 0)
        case "Rw": return (60, 0)
        case "Ls": return (-side, 0)
        case "Rs": return (side, 0)
        case "Lsd", "Lss": return (-90, 0)
        case "Rsd", "Rss": return (90, 0)
        case "Rls": return (-rear, 0)
        case "Rrs": return (rear, 0)
        case "Cs": return (180, 0)
        case "Vhl": return (-45, 45)
        case "Vhr": return (45, 45)
        case "Vhc": return (0, 45)
        case "Ltm": return (-90, 45)
        case "Rtm": return (90, 45)
        case "Ts": return (0, 90)
        case "Ltr", "Tbl": return (-135, 45)
        case "Rtr", "Tbr": return (135, 45)
        case "Tbc": return (180, 45)
        default: return nil
        }
    }

    /// 0 = silent (below -60 dBFS), 1 = loud (-12 dBFS and up).
    static func amount(_ level: Float) -> CGFloat {
        let db = 20 * log10(Double(max(level, 1e-7)))
        return CGFloat(max(0, min(1, (db + 60) / 48)))
    }

    private struct Spot { let index: Int; let label: String; let rect: CGRect; let kind: Kind; enum Kind { case floor, height, lfe } }

    private static func hit(_ spots: [Spot], at pt: CGPoint) -> Int? {
        var best: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for spot in spots {
            let d = hypot(spot.rect.midX - pt.x, spot.rect.midY - pt.y)
            let inside = spot.kind == .lfe ? spot.rect.insetBy(dx: -2, dy: -8).contains(pt) : d < 11
            if inside && d < bestDistance { best = spot.index; bestDistance = d }
        }
        return best
    }

    private struct Geometry { let center: CGPoint; let outer: CGFloat; let inner: CGFloat; let spots: [Spot] }

    private func geometry(_ size: CGSize) -> Geometry {
        let lfeSpace: CGFloat = labels.contains("LFE") ? 12 : 0
        let center = CGPoint(x: size.width / 2, y: (size.height - lfeSpace) / 2)
        let outer = min(size.width, size.height - lfeSpace) / 2 - 9
        let inner = outer * 0.52
        var spots: [Spot] = []
        let wides = labels.contains("Lw") || labels.contains("Rw")
        for (i, label) in labels.enumerated() {
            if label == "LFE" || label == "LFE2" {
                let total = outer * 1.1
                let two = labels.contains("LFE2")
                let w = two ? total / 2 - 2 : total
                let x = center.x - total / 2 + (label == "LFE2" ? total / 2 + 2 : 0)
                spots.append(Spot(index: i, label: label, rect: CGRect(x: x, y: size.height - 5, width: w, height: 4), kind: .lfe))
                continue
            }
            guard let p = Self.position(label, wides: wides) else { continue }
            let height = p.el > 0
            let radius = p.el >= 80 ? 0 : (height ? inner : outer)
            let a = p.az * .pi / 180
            let pt = CGPoint(x: center.x + radius * sin(a), y: center.y - radius * cos(a))
            let R: CGFloat = height ? 5.5 : 6.5
            spots.append(Spot(index: i, label: label, rect: CGRect(x: pt.x - R, y: pt.y - R, width: 2 * R, height: 2 * R),
                              kind: height ? .height : .floor))
        }
        return Geometry(center: center, outer: outer, inner: inner, spots: spots)
    }

    var body: some View {
        GeometryReader { proxy in
            let g = geometry(proxy.size)
            Canvas { ctx, size in
                let fill = Color.accentColor
                let soloTint = Color.yellow
                let line = Color.primary
                let center = g.center

                for r in [g.outer, g.inner] {
                    ctx.stroke(Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)),
                               with: .color(line.opacity(0.10)), lineWidth: 1)
                }
                // Listener (head + nose pointing to the front)
                ctx.fill(Path(ellipseIn: CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)), with: .color(line.opacity(0.35)))
                var nose = Path()
                nose.move(to: CGPoint(x: center.x - 2.5, y: center.y - 4)); nose.addLine(to: CGPoint(x: center.x, y: center.y - 8.5)); nose.addLine(to: CGPoint(x: center.x + 2.5, y: center.y - 4))
                ctx.fill(nose, with: .color(line.opacity(0.35)))

                for spot in g.spots {
                    let isSolo = solo == spot.index
                    let muted = solo != nil && !isSolo
                    let t = active && !muted && spot.index < levels.count ? Self.amount(levels[spot.index]) : 0
                    let on = t > 0.02
                    let tint = isSolo ? soloTint : fill
                    var layer = ctx
                    if muted { layer.opacity = 0.35 }

                    if spot.kind == .lfe {
                        let rect = spot.rect
                        layer.stroke(Path(roundedRect: rect, cornerRadius: 2), with: .color(isSolo ? soloTint : line.opacity(on ? 0.5 : 0.25)), lineWidth: 1)
                        if on { layer.fill(Path(roundedRect: CGRect(x: rect.minX, y: rect.minY, width: rect.width * t, height: 4), cornerRadius: 2), with: .color(tint)) }
                        continue
                    }
                    let R = spot.rect.width / 2
                    let pt = CGPoint(x: spot.rect.midX, y: spot.rect.midY)
                    func shape(_ r: CGFloat) -> Path {
                        let rect = CGRect(x: pt.x - r, y: pt.y - r, width: 2 * r, height: 2 * r)
                        return spot.kind == .height ? Path(roundedRect: rect, cornerRadius: r * 0.35) : Path(ellipseIn: rect)
                    }
                    if isSolo { layer.stroke(shape(R + 3), with: .color(soloTint.opacity(0.55)), lineWidth: 1) }
                    // Backing so the meter reads against the rings
                    layer.fill(shape(R), with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.9)))
                    // Level fill grows from the centre
                    if on { layer.fill(shape(max(1.5, R * t)), with: .color(tint)) }
                    layer.stroke(shape(R), with: .color(isSolo ? soloTint : (on ? fill : line.opacity(0.3))), lineWidth: on || isSolo ? 1.3 : 1)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { pt in
                guard let onSelect else { return }
                onSelect(Self.hit(g.spots, at: pt))
            }
            .help(onSelect == nil ? "" : "Click a speaker to hear it on its own; click it again to hear all")
        }
        .animation(.linear(duration: 0.1), value: levels)
        .accessibilityLabel("Speaker map with \(labels.count) channels")
    }
}

extension DetectedFormat {
    var shortTitle: String {
        switch self {
        case .silence: "Nothing playing"
        case .mono: "Mono"
        case .stereo: "Stereo"
        case .surround5_1: "Surround 5.1"
        case .surround7_1: "Surround 7.1"
        case .atmos7_1_4, .atmos9_1_6, .atmosExtended: "Dolby Atmos"
        @unknown default: "Multichannel"
        }
    }
    var layoutText: String {
        switch self {
        case .atmos9_1_6: "9.1.6 · 6 height speakers"
        case .atmos7_1_4: "7.1.4 · 4 height speakers"
        case .atmosExtended: "Extended layout · beyond 9.1.6"
        case .surround7_1: "8 speakers, spatialized"
        case .surround5_1: "6 speakers, spatialized"
        case .stereo: "Virtual speakers"
        case .mono: "Centre speaker"
        default: ""
        }
    }
}

// MARK: Dolby Atmos mark

/// The double-D mark, drawn as a vector so it stays crisp and follows the text colour.
/// Shown only when the engine has actually detected Atmos content (height channels active).
struct DolbyMark: Shape {
    func path(in rect: CGRect) -> Path {
        // Proportions: each D is 0.6 H wide with a 0.2 H flat top; gap 0.12 H; total 1.32 H.
        let h = min(rect.height, rect.width / 1.32)
        let w = h * 0.6, flat = h * 0.2, gap = h * 0.12
        let x0 = rect.midX - (2 * w + gap) / 2, y0 = rect.midY - h / 2
        var p = Path()
        func d(_ originX: CGFloat, mirrored: Bool) {
            let rx = w - flat, ry = h / 2
            let s: CGFloat = mirrored ? -1 : 1
            let edge = mirrored ? originX + w : originX          // flat outer edge
            let curveStart = edge + s * flat
            p.move(to: CGPoint(x: edge, y: y0))
            p.addLine(to: CGPoint(x: curveStart, y: y0))
            // Half-ellipse bulging toward the centre, built from two quarter curves.
            let k: CGFloat = 0.5523
            p.addCurve(to: CGPoint(x: curveStart + s * rx, y: y0 + ry),
                       control1: CGPoint(x: curveStart + s * rx * k, y: y0),
                       control2: CGPoint(x: curveStart + s * rx, y: y0 + ry * (1 - k)))
            p.addCurve(to: CGPoint(x: curveStart, y: y0 + h),
                       control1: CGPoint(x: curveStart + s * rx, y: y0 + ry * (1 + k)),
                       control2: CGPoint(x: curveStart + s * rx * k, y: y0 + h))
            p.addLine(to: CGPoint(x: edge, y: y0 + h))
            p.closeSubpath()
        }
        d(x0, mirrored: false)
        d(x0 + w + gap, mirrored: true)
        return p
    }
}

/// "[DD] Dolby Atmos" lockup used wherever real Atmos is detected.
struct DolbyAtmosLabel: View {
    var size: CGFloat = 13
    var weight: Font.Weight = .semibold
    var body: some View {
        HStack(spacing: size * 0.35) {
            DolbyMark().frame(width: size * 1.32 * 0.9, height: size * 0.9)
            Text("Dolby Atmos").font(.system(size: size, weight: weight))
        }
    }
}


extension StereoStyle {
    var title: String {
        switch self {
        case .virtualSpeakers: "Front speakers (accurate)"
        case .ambienceBed: "Wide room"
        case .upmix916: "Immersive 9.1.6 upmix"
        @unknown default: rawValue
        }
    }
    var shortTitle: String {
        switch self {
        case .virtualSpeakers: "Front"
        case .ambienceBed: "Wide"
        case .upmix916: "Immersive"
        @unknown default: rawValue
        }
    }
    var tag: String {
        switch self {
        case .virtualSpeakers: "Accurate"
        case .ambienceBed: "Spacious"
        case .upmix916: "9.1.6 upmix"
        @unknown default: ""
        }
    }
    var explanation: String {
        switch self {
        case .virtualSpeakers: "Two speakers in front of you, like a studio pair. Closest to the original mix."
        case .ambienceBed: "Front speakers plus room ambience at your sides for a bigger stage."
        case .upmix916: "Stereo spread over all 16 speakers of a 9.1.6 room, including overhead."
        @unknown default: ""
        }
    }
}

/// Three tiles, each with a small top-down diagram of where the virtual speakers sit.
struct StereoStylePicker: View {
    @Binding var selection: StereoStyle
    var compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: compact ? 6 : 10) {
                ForEach(StereoStyle.allCases, id: \.self) { style in tile(style) }
            }
            if !compact {
                Text(selection.explanation).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func tile(_ style: StereoStyle) -> some View {
        let on = style == selection
        return Button { selection = style } label: {
            VStack(spacing: compact ? 5 : 7) {
                StereoStyleGlyph(style: style, active: on)
                    .frame(width: compact ? 46 : 60, height: compact ? 34 : 44)
                VStack(spacing: 1) {
                    Text(style.shortTitle).font(.system(size: compact ? 11.5 : 12.5, weight: .semibold))
                    Text(style.tag).font(.system(size: compact ? 9.5 : 10.5)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, compact ? 8 : 11)
            .background(on ? AnyShapeStyle(Color.accentColor.opacity(0.14)) : AnyShapeStyle(Color.primary.opacity(0.04)),
                        in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: on ? 1.5 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .help(style.explanation)
        .animation(.snappy(duration: 0.18), value: on)
    }
}

/// Top-down sketch: listener's head in the middle (nose = front), speakers as dots.
/// Circles are ear-level speakers, small squares are overhead speakers.
struct StereoStyleGlyph: View {
    let style: StereoStyle
    let active: Bool

    var body: some View {
        Canvas { ctx, size in
            let ink = active ? Color.accentColor : Color.primary.opacity(0.75)
            let faint = active ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.3)
            let cx = size.width / 2
            let r = min(size.width / 2, size.height / 2) - 2.5
            let headY: CGFloat
            switch style {
            case .virtualSpeakers: headY = size.height - 9
            default: headY = size.height / 2 + 1
            }
            let head = CGPoint(x: cx, y: headY)

            func dot(_ angleDeg: Double, _ radius: CGFloat, _ color: Color, _ d: CGFloat = 5.5, square: Bool = false) {
                let a = angleDeg * .pi / 180
                let p = CGPoint(x: head.x + radius * CGFloat(sin(a)), y: head.y - radius * CGFloat(cos(a)))
                let rect = CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)
                ctx.fill(square ? Path(roundedRect: rect, cornerRadius: 1.2) : Path(ellipseIn: rect), with: .color(color))
            }

            switch style {
            case .virtualSpeakers:
                let rr = size.height - 13
                var arc = Path()
                arc.addArc(center: head, radius: rr, startAngle: .degrees(-90 - 42), endAngle: .degrees(-90 + 42), clockwise: false)
                ctx.stroke(arc, with: .color(faint), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                dot(-30, rr, ink, 6.5); dot(30, rr, ink, 6.5)
            case .ambienceBed:
                var ring = Path(); ring.addEllipse(in: CGRect(x: head.x - r, y: head.y - r, width: 2 * r, height: 2 * r))
                ctx.stroke(ring, with: .color(faint), style: StrokeStyle(lineWidth: 1, dash: [2, 2]))
                dot(-30, r, ink, 6); dot(30, r, ink, 6)
                dot(-100, r, faint, 5); dot(100, r, faint, 5)
                dot(-145, r, faint, 4.5); dot(145, r, faint, 4.5)
            default:
                var ring = Path(); ring.addEllipse(in: CGRect(x: head.x - r, y: head.y - r, width: 2 * r, height: 2 * r))
                ctx.stroke(ring, with: .color(faint), lineWidth: 1)
                for a in [-30.0, 0, 30, -60, 60, -100, 100, -145, 145] { dot(a, r, ink, a == 0 ? 4.5 : 5) }
                let ri = r * 0.6
                for a in [-40.0, 40, -140, 140, -90, 90] { dot(a, ri, ink, 3.6, square: true) }
            }

            // Listener head with a small nose mark pointing forward.
            let hr: CGFloat = style == .virtualSpeakers ? 4.5 : style == .ambienceBed ? 3.5 : 3
            ctx.fill(Path(ellipseIn: CGRect(x: head.x - hr, y: head.y - hr, width: 2 * hr, height: 2 * hr)), with: .color(ink))
            var nose = Path()
            nose.move(to: CGPoint(x: head.x - 2, y: head.y - hr + 0.5))
            nose.addLine(to: CGPoint(x: head.x, y: head.y - hr - 2.5))
            nose.addLine(to: CGPoint(x: head.x + 2, y: head.y - hr + 0.5))
            ctx.fill(nose, with: .color(ink))
        }
    }
}


struct MultiOutputMenuRow: View {
    @EnvironmentObject var c: AppController
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 24)
                .foregroundStyle(c.multiOutputEnabled ? .white : .primary)
                .background(c.multiOutputEnabled ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text("Multi-Output").font(.system(size: 12.5))
                if c.multiOutputEnabled {
                    Text(c.activeTargets.map { c.shortName($0.deviceUID) }.joined(separator: " + ").ifEmpty("No outputs on"))
                        .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            Button { c.requestedPane = .outputs; WindowOpener.open() } label: { Image(systemName: "slider.horizontal.3") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Outputs, delay and EQ")
            Toggle("", isOn: $c.multiOutputEnabled).toggleStyle(.switch).labelsHidden().controlSize(.mini)
        }
        .padding(.horizontal, 6).padding(.vertical, 2)
    }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}
