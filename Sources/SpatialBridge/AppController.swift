import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import OSLog
import ServiceManagement
import SpatialBridgeCore

let log = Logger(subsystem: "dev.spatialbridge.app", category: "controller")

/// Orchestrates device detection, the native aggregate route, the Spatial Engine and preferences.
/// The macOS Sound menu stays the primary control surface: whatever output the user picks there
/// decides which pipeline runs.
@MainActor
final class AppController: ObservableObject {
    static let shared = AppController()

    let prefs = Preferences()
    private let monitor = DeviceMonitor()
    let engine = SpatialEngine()
    private var engineConfig: SpatialEngineConfiguration?
    /// Keeps the Audio Works slider and the headphones' own volume in step.
    private let volumeLink = VolumeLink()
    let aligner = OutputAligner()
    private var wakeObserver: NSObjectProtocol?
    private var statusTimer: Timer?

    static var statusFileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Spatial Bridge")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("status.txt")
    }

    /// Plain-text status for `sbctl status` and support.
    func writeStatusFile() {
        var text = diagnosticsReport()
        if let s = engineStatus {
            text += "\nengineLevels: " + s.channelLevels.map { String(format: "%.1f", 20 * log10(max($0, 1e-6))) }.joined(separator: " ")
            text += "\noutputLevels: " + s.outputLevels.map { String(format: "%.1f", 20 * log10(max($0, 1e-6))) }.joined(separator: " ")
            text += "\nrenderedFrames: \(s.renderedFrames) notice: \(s.notice ?? "-")"
        } else {
            text += "\nengine: not running"
        }
        text += "\nlastError: \(lastError ?? "-")\nmicAccess: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)\n"
        try? text.write(to: Self.statusFileURL, atomically: true, encoding: .utf8)
    }

    // Published state
    @Published private(set) var devices: [AudioDeviceInfo] = []
    @Published private(set) var profiles: [DeviceCapabilityProfile] = []
    @Published private(set) var headphones: [DeviceCapabilityProfile] = []
    @Published private(set) var activeHeadphones: DeviceCapabilityProfile?
    @Published private(set) var defaultOutputUID: String?
    @Published private(set) var nativeRouteUID: String?
    @Published private(set) var driverState: DriverManager.State = .notInstalled
    /// Installed driver is older than the bundled one (missing newer features such as 192 kHz / 24-bit).
    @Published private(set) var driverUpdateAvailable = false
    /// Isolated speaker channel (index into the engine's channelLevels), or nil to hear everything.
    @Published var soloChannel: Int? {
        didSet { if soloChannel != oldValue { engine.soloChannel = soloChannel } }
    }

    /// Click on a speaker: isolate it, or hear everything again if it was already isolated.
    func toggleSolo(_ channel: Int?) {
        soloChannel = (channel == nil || channel == soloChannel) ? nil : channel
    }
    /// Audio Works output format (sample rate / bit depth) and what the installed driver offers.
    @Published private(set) var loopbackRate: Double = 0
    @Published private(set) var loopbackDepth: LoopbackFormat.BitDepth?
    @Published private(set) var loopbackRates: [Double] = []
    @Published private(set) var loopbackDepths: [LoopbackFormat.BitDepth] = []
    /// Speaker layout of the Audio Works output (16 = 9.1.6, 12 = 7.1.4) and what the installed driver offers.
    @Published private(set) var loopbackChannels: Int = 0
    @Published private(set) var loopbackLayouts: [Int] = []
    @Published private(set) var engineStatus: SpatialEngineStatus?
    @Published private(set) var engineSource: SpatialSource?
    @Published private(set) var builtInSpeakersAvailable = true
    @Published var lastError: String?
    @Published var busy = false

    @Published var route: SpatialRoute { didSet { guard route != oldValue else { return }; prefs.route = route; rememberRouteForActiveDevice(); reconcile(routeChanged: true) } }
    @Published var mode: SpatialRenderMode { didSet { guard mode != oldValue else { return }; prefs.mode = mode; reconcile() } }
    @Published var hrtf: HRTFMode { didSet { guard hrtf != oldValue else { return }; prefs.hrtf = hrtf; reconcile() } }
    @Published var stereoStyle: StereoStyle { didSet { guard stereoStyle != oldValue else { return }; prefs.stereoStyle = stereoStyle; reconcile() } }
    @Published var tuning: RenderTuning { didSet { guard tuning != oldValue else { return }; prefs.tuning = tuning; reconcile() } }
    @Published var appleSpatialHintDismissed: Bool = false { didSet { prefs.appleSpatialHintDismissed = appleSpatialHintDismissed } }
    /// AirPods / Beats: macOS can run its own Spatial Audio on top of Audio Works' 3D mix (there is no
    /// API to read or switch that per-app setting), which blurs the detail. Show a one-time hint.
    var showsAppleSpatialHint: Bool {
        guard !appleSpatialHintDismissed, engineStatus?.isRunning == true, route != .off, route != .native, mode != .off,
              let n = activeHeadphones?.device.name.lowercased() else { return false }
        return n.contains("airpods") || n.contains("beats")
    }
    @Published var outputGainDB: Float { didSet { guard outputGainDB != oldValue else { return }; prefs.outputGainDB = outputGainDB; reconcile() } }
    @Published var autoActivate: Bool { didSet { guard autoActivate != oldValue else { return }; prefs.autoActivate = autoActivate } }
    @Published var showMenuBarIcon: Bool { didSet { guard showMenuBarIcon != oldValue else { return }; prefs.showMenuBarIcon = showMenuBarIcon } }
    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled
    @Published var autoUpdate: Bool { didSet { guard autoUpdate != oldValue else { return }; prefs.autoUpdate = autoUpdate } }
    /// A release newer than this build, found by the check at start.
    @Published private(set) var update: AppUpdate.Release?
    @Published private(set) var updateStatus = "Checking…"
    @Published private(set) var updating = false
    static let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    @Published var multiOutputEnabled: Bool { didSet { guard multiOutputEnabled != oldValue else { return }; prefs.multiOutputEnabled = multiOutputEnabled; reconcile(routeChanged: true) } }
    @Published private(set) var outputTargets: [String: OutputTarget] = [:]
    /// Playback latency per output as measured by microphone.
    @Published private(set) var measuredLatency: [String: StoredLatency] = [:]
    @Published private(set) var appRoutes: [String: [String]] = [:]
    /// Output whose EQ the Equalizer tab shows.
    @Published var eqFocusUID: String?
    /// Set to jump the main window to a tab (consumed by MainView).
    @Published var requestedPane: Pane?
    /// Outputs whose EQ is temporarily bypassed (hold-to-compare); never persisted.
    @Published private(set) var eqBypass: Set<String> = []
    @Published private(set) var audioApps: [AudioAppEntry] = []
    /// One engine per routed app (bundle ID → engine), fed by a process tap.
    private var appEngines: [String: (engine: SpatialEngine, config: SpatialEngineConfiguration)] = [:]

    private init() {
        route = prefs.route
        mode = prefs.mode
        hrtf = prefs.hrtf
        stereoStyle = prefs.stereoStyle
        tuning = prefs.tuning
        outputGainDB = prefs.outputGainDB
        appleSpatialHintDismissed = prefs.appleSpatialHintDismissed
        autoActivate = prefs.autoActivate
        showMenuBarIcon = prefs.showMenuBarIcon
        autoUpdate = prefs.autoUpdate
        multiOutputEnabled = prefs.multiOutputEnabled
        outputTargets = prefs.outputTargets
        measuredLatency = prefs.measuredLatency
        appRoutes = prefs.appRoutes
    }

    // MARK: Lifecycle

    func start() {
        engine.onStatusChange = { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                // A different channel layout (format change) invalidates an isolated channel index.
                let n = status.channelLevels.count
                if let solo = self.soloChannel,
                   solo >= n || (self.engineStatus.map { $0.channelLevels.count != n } ?? false) {
                    self.soloChannel = nil
                }
                self.engineStatus = status
            }
        }
        monitor.onChange = { [weak self] new, old in
            Task { @MainActor in self?.handleSnapshot(new, old: old) }
        }
        monitor.start()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.restartEngine() }
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in AppController.shared.writeStatusFile() }
        }
        checkForUpdate()
        log.info("Audio Works started")
    }

    /// Restore a clean system audio configuration.
    func shutdown() {
        stopAppEngines()
        engine.stop()
        engineConfig = nil
        volumeLink.update(for: nil)
        let snap = DeviceMonitor.capture()
        if let def = snap.defaultOutputUID, def.hasPrefix("SpatialBridge") {
            switchDefaultToPhysical(snap.devices)
        }
        NativeSpatialRoute.destroyAll()
        monitor.stop()
    }

    // MARK: Device handling

    private func handleSnapshot(_ snap: DeviceMonitor.Snapshot, old: DeviceMonitor.Snapshot?) {
        devices = snap.devices
        defaultOutputUID = snap.defaultOutputUID
        driverState = DriverManager.state
        driverUpdateAvailable = DriverManager.updateAvailable
        refreshLoopbackFormat()
        refreshMusicSetting()
        builtInSpeakersAvailable = AudioDevices.builtInSpeakers(in: snap.devices) != nil
        profiles = snap.devices.filter(\.hasOutput).map { HeadphoneClassifier.profile(for: $0, overrides: prefs.headphoneOverrides) }
        headphones = profiles.filter(\.isEligible).sorted { $0.confidence > $1.confidence }

        // Newly connected headphones (never on first launch snapshot).
        var connected: [DeviceCapabilityProfile] = []
        if let old {
            let oldUIDs = Set(old.devices.map(\.uid))
            connected = headphones.filter { !oldUIDs.contains($0.device.uid) }
        }
        var seen = prefs.lastSeen
        let now = Date().timeIntervalSince1970
        for hp in connected { seen[hp.device.uid] = now }
        for hp in headphones where seen[hp.device.uid] == nil { seen[hp.device.uid] = now }
        prefs.lastSeen = seen

        let previous = activeHeadphones?.device.uid
        activeHeadphones = chooseActiveHeadphones()
        if let uid = activeHeadphones?.device.uid, uid != previous, let r = prefs.perDeviceRoute[uid].flatMap(SpatialRoute.init(rawValue:)), r != route {
            route = r  // didSet reconciles
        }

        let headphonesJustConnected = connected.contains { $0.device.uid == activeHeadphones?.device.uid }
        let lostHeadphones = previous != nil && !snap.devices.contains { $0.uid == previous }
        reconcile(headphonesConnected: headphonesJustConnected, headphonesLost: lostHeadphones)

        // The loopback came back with a different shape (driver reinstalled as 7.1.4 ↔ 9.1.6,
        // coreaudiod restarted, sample rate changed): the running engine still has the old
        // channel count / device ID, so rebuild it.
        if let old, case .loopbackDevice? = engineConfig?.source {
            let before = old.devices.first(where: \.isSpatialBridgeLoopback)
            let after = snap.devices.first(where: \.isSpatialBridgeLoopback)
            if let before, let after,
               before.id != after.id || before.inputChannels != after.inputChannels || before.nominalSampleRate != after.nominalSampleRate {
                log.info("loopback changed (\(before.inputChannels)ch → \(after.inputChannels)ch); restarting engine")
                restartEngine()
            }
        }
    }

    private func chooseActiveHeadphones() -> DeviceCapabilityProfile? {
        if let pref = prefs.preferredHeadphoneUID, let hp = headphones.first(where: { $0.device.uid == pref }) { return hp }
        // If the user is currently listening on a headphone device, that one wins.
        if let def = defaultOutputUID, let hp = headphones.first(where: { $0.device.uid == def }) { return hp }
        if let def = defaultOutputUID, def.hasPrefix(SpatialBridgeIDs.nativeAggregatePrefix),
           let agg = devices.first(where: { $0.uid == def }), let hpUID = NativeSpatialRoute.headphoneUID(ofAggregate: agg.id),
           let hp = headphones.first(where: { $0.device.uid == hpUID }) { return hp }
        let seen = prefs.lastSeen
        return headphones.max { (seen[$0.device.uid] ?? 0, $0.confidence) < (seen[$1.device.uid] ?? 0, $1.confidence) }
    }

    func selectHeadphones(_ uid: String?) {
        prefs.preferredHeadphoneUID = uid
        activeHeadphones = chooseActiveHeadphones()
        if let uid, let r = prefs.perDeviceRoute[uid].flatMap(SpatialRoute.init(rawValue:)) { route = r }
        reconcile(routeChanged: true)
    }

    func setOverride(_ uid: String, isHeadphones: Bool?) {
        var o = prefs.headphoneOverrides
        o[uid] = isHeadphones
        prefs.headphoneOverrides = o
        monitor.refresh()
    }

    private func rememberRouteForActiveDevice() {
        guard let uid = activeHeadphones?.device.uid else { return }
        var m = prefs.perDeviceRoute
        m[uid] = route.rawValue
        prefs.perDeviceRoute = m
    }

    // MARK: Reconciliation

    /// Bring aggregates, default output and engine in line with route + current devices.
    func reconcile(headphonesConnected: Bool = false, headphonesLost: Bool = false, routeChanged: Bool = false) {
        let hp = activeHeadphones?.device
        let shouldSwitch = (headphonesConnected && autoActivate) || routeChanged
        var currentDefault = defaultOutputUID

        // 1. Native aggregate: exactly one for the active headphones while route == .native.
        let wantNativeFor = (route == .native) ? hp : nil
        for agg in NativeSpatialRoute.existingRoutes(in: devices) where agg.uid != wantNativeFor.map({ NativeSpatialRoute.aggregateUID(forHeadphoneUID: $0.uid) }) {
            if currentDefault == agg.uid {
                switchDefaultToPhysical(devices, preferring: hp)
                currentDefault = AudioDevices.info(for: AudioDevices.defaultOutputID())?.uid
            }
            NativeSpatialRoute.destroy(uid: agg.uid)
        }
        nativeRouteUID = nil
        if let hp = wantNativeFor {
            do {
                let r = try NativeSpatialRoute.create(for: hp, devices: AudioDevices.all())
                nativeRouteUID = r.aggregateUID
                if shouldSwitch, currentDefault != r.aggregateUID {
                    try AudioDevices.setDefaultOutput(r.aggregateID)
                    currentDefault = r.aggregateUID
                }
            } catch {
                report(error)
            }
        }

        // 2. Default output for the engine routes.
        let multi = multiOutputActive
        if multi, shouldSwitch, currentDefault != SpatialBridgeIDs.loopbackDeviceUID {
            let id = AudioObject.deviceID(forUID: SpatialBridgeIDs.loopbackDeviceUID)
            if id != kAudioObjectUnknown {
                try? AudioDevices.setDefaultOutput(id)
                currentDefault = SpatialBridgeIDs.loopbackDeviceUID
            }
        } else if let hp, shouldSwitch, !multi {
            switch route {
            case .atmosEngine where driverState == .active:
                let id = AudioObject.deviceID(forUID: SpatialBridgeIDs.loopbackDeviceUID)
                if id != kAudioObjectUnknown, currentDefault != SpatialBridgeIDs.loopbackDeviceUID {
                    try? AudioDevices.setDefaultOutput(id)
                    currentDefault = SpatialBridgeIDs.loopbackDeviceUID
                }
            case .stereoEngine, .off:
                if currentDefault != hp.uid, currentDefault == SpatialBridgeIDs.loopbackDeviceUID || route == .stereoEngine || headphonesConnected {
                    try? AudioDevices.setDefaultOutput(hp.id)
                    currentDefault = hp.uid
                }
            default: break
            }
        }

        // 3. Headphones gone while the virtual output is selected: don't leave audio going nowhere.
        if hp == nil, !multi, currentDefault == SpatialBridgeIDs.loopbackDeviceUID, headphonesLost || routeChanged {
            switchDefaultToPhysical(devices)
            currentDefault = AudioDevices.info(for: AudioDevices.defaultOutputID())?.uid
        }
        defaultOutputUID = currentDefault

        // 4. Engine: driven by what is actually selected in the Sound menu.
        var desired: SpatialEngineConfiguration?
        if multi, currentDefault == SpatialBridgeIDs.loopbackDeviceUID {
            desired = makeMultiConfig()
        } else if let hp {
            if currentDefault == SpatialBridgeIDs.loopbackDeviceUID {
                desired = makeConfig(.loopbackDevice(uid: SpatialBridgeIDs.loopbackDeviceUID), output: hp)
            } else if route == .stereoEngine, currentDefault == hp.uid {
                desired = makeConfig(.systemTap(outputDeviceUID: hp.uid), output: hp)
            }
        }
        applyEngine(desired)
        reconcileAppEngines()
    }

    private func makeConfig(_ source: SpatialSource, output: AudioDeviceInfo) -> SpatialEngineConfiguration {
        var c = SpatialEngineConfiguration(source: source, outputDeviceUID: output.uid)
        c.mode = (mode == .off) ? .off : .fixed  // head tracking intentionally unused
        c.hrtf = hrtf
        c.stereoStyle = stereoStyle
        c.tuning = tuning
        c.outputGainDB = outputGainDB
        c.hardwareVolume = VolumeLink.canLink(source: source, outputUID: output.uid)
        // Single output: the headphones' own EQ / gain still apply. Delay is meaningless alone.
        var t = engineTarget(target(for: output.uid))
        t.enabled = true
        t.delayMS = 0; t.leftTrimMS = 0; t.rightTrimMS = 0
        t.style = .binaural
        c.outputs = [t]
        return c
    }

    // MARK: Multi-output

    /// Devices that can be multi-output targets: real outputs, never Audio Works or aggregates.
    var outputCandidates: [AudioDeviceInfo] {
        devices.filter { $0.hasOutput && !$0.isOwnedBySpatialBridge && $0.transport != .aggregate && $0.transport != .virtual && $0.isAlive }
            .sorted { ($0.transport == .builtIn ? 1 : 0, $0.name) < ($1.transport == .builtIn ? 1 : 0, $1.name) }
    }

    /// Settings for a device (stored, or sensible defaults: headphones → 3D, speakers → stereo).
    func target(for uid: String) -> OutputTarget {
        if let t = outputTargets[uid] { return t }
        let isHeadphones = headphones.contains { $0.device.uid == uid }
        return OutputTarget(deviceUID: uid, enabled: isHeadphones, style: isHeadphones ? .binaural : .stereo)
    }

    func updateTarget(_ t: OutputTarget) {
        let old = target(for: t.deviceUID)
        guard outputTargets[t.deviceUID] != t else { return }
        outputTargets[t.deviceUID] = t
        prefs.outputTargets = outputTargets
        if old.enabled != t.enabled {
            reconcile(routeChanged: multiOutputEnabled)   // the set of outputs changed
        } else {
            refreshEngineOutputs()                        // parameter tweak: live update only
        }
    }

    func setEQBypass(_ uid: String, _ on: Bool) {
        if on { eqBypass.insert(uid) } else { eqBypass.remove(uid) }
        refreshEngineOutputs()
    }

    /// Target as the engine should see it (temporary bypass applied).
    func engineTarget(_ t: OutputTarget) -> OutputTarget {
        var t = t
        if eqBypass.contains(t.deviceUID) { t.eq.enabled = false }
        return t
    }

    /// Push changed per-output parameters to the running engines without re-evaluating routing.
    private func refreshEngineOutputs() {
        if let cfg = engineConfig {
            var new = cfg
            if multiOutputActive, case .loopbackDevice = cfg.source, cfg.outputs.count > 0, defaultOutputUID == SpatialBridgeIDs.loopbackDeviceUID,
               let m = makeMultiConfig() {
                new = m
            } else if let single = cfg.outputs.first, cfg.outputs.count == 1, let d = device(single.deviceUID) {
                new.outputs = makeConfig(cfg.source, output: d).outputs
            }
            applyEngine(new)
        }
        reconcileAppEngines()
    }

    /// Enabled targets whose devices are connected right now.
    var activeTargets: [OutputTarget] {
        outputCandidates.map { target(for: $0.uid) }.filter(\.enabled)
    }

    var multiOutputActive: Bool {
        multiOutputEnabled && driverState == .active && !activeTargets.isEmpty
    }

    private func makeMultiConfig() -> SpatialEngineConfiguration? {
        let targets = activeTargets
        guard !targets.isEmpty else { return nil }
        // Clock master: the active headphones if they're a target, else the first wired/USB target.
        let primary = targets.first { $0.deviceUID == activeHeadphones?.device.uid }
            ?? targets.first { uid in devices.first { $0.uid == uid.deviceUID }?.transport != .bluetooth }
            ?? targets[0]
        var c = SpatialEngineConfiguration(source: .loopbackDevice(uid: SpatialBridgeIDs.loopbackDeviceUID), outputDeviceUID: primary.deviceUID)
        let spatial = route != .off && route != .native && mode != .off
        c.mode = spatial ? .fixed : .off
        c.hrtf = hrtf
        c.stereoStyle = stereoStyle
        c.tuning = tuning
        c.outputGainDB = outputGainDB
        c.hardwareVolume = VolumeLink.canLink(source: c.source, outputUID: primary.deviceUID)
        c.outputs = targets.map(engineTarget)
        return c
    }

    func setDelays(_ delays: [(uid: String, ms: Float)]) {
        for d in delays {
            var t = target(for: d.uid)
            t.delayMS = (d.ms * 10).rounded() / 10
            outputTargets[d.uid] = t
        }
        prefs.outputTargets = outputTargets
        refreshEngineOutputs()
    }

    func storeMeasuredLatencies(_ ms: [String: Float]) {
        for (uid, v) in ms { measuredLatency[uid] = StoredLatency(latencyMS: v, date: Date()) }
        prefs.measuredLatency = measuredLatency
    }

    func restoreMeasuredLatencies(_ old: [String: StoredLatency]) {
        measuredLatency = old
        prefs.measuredLatency = old
    }

    /// Back to estimates for the outputs in use.
    func clearMeasuredLatencies() {
        for t in activeTargets { measuredLatency[t.deviceUID] = nil }
        prefs.measuredLatency = measuredLatency
    }

    func latencyMS(for uid: String) -> Float? {
        if let s = engineStatus?.outputLatencyMS[uid] { return s }
        let id = AudioObject.deviceID(forUID: uid)
        return id == kAudioObjectUnknown ? nil : AudioDevices.outputLatencyMS(id)
    }

    private var awaitingAudioPermission = false

    /// The Atmos path reads the Audio Works input, which macOS treats as audio input. Starting
    /// an input IOProc before the user has answered the permission prompt blocks inside Core Audio,
    /// so ask first and start once granted.
    private func audioInputAuthorized(for config: SpatialEngineConfiguration) -> Bool {
        guard case .loopbackDevice = config.source else { return true }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            if !awaitingAudioPermission {
                awaitingAudioPermission = true
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    Task { @MainActor in
                        let c = AppController.shared
                        c.awaitingAudioPermission = false
                        c.reconcile()
                    }
                }
            }
            lastError = "Allow Audio Works to use audio input (the Audio Works output loopback) in the macOS prompt."
            return false
        default:
            lastError = "Audio Works needs audio-input access to read its Atmos output. Enable it in System Settings → Privacy & Security → Microphone."
            return false
        }
    }

    private func applyEngine(_ desired: SpatialEngineConfiguration?) {
        defer { volumeLink.update(for: engineConfig) }
        var desired = desired
        if let d = desired, !audioInputAuthorized(for: d) { desired = nil }
        guard desired != engineConfig else { return }
        do {
            switch (engineConfig, desired) {
            case (_, nil):
                engine.stop()
                aligner.engineRestarted()
                engineStatus = nil
            case (nil, let new?):
                try engine.start(new)
                aligner.engineRestarted()
            case (let old?, let new?):
                if old.source == new.source && old.outputDeviceUID == new.outputDeviceUID {
                    try engine.update(new)
                } else {
                    engine.stop()
                    aligner.engineRestarted()
                    try engine.start(new)
                }
            }
            engineConfig = desired
            engineSource = desired?.source
            if let d = desired {
                log.info("engine running source=\(String(describing: d.source), privacy: .public) output=\(d.outputDeviceUID, privacy: .public) mode=\(d.mode.rawValue, privacy: .public)")
            } else {
                log.info("engine stopped")
            }
            if desired != nil, lastError?.contains("audio input") == true || lastError?.contains("audio-input") == true { lastError = nil }
        } catch {
            engine.stop()
            engineConfig = nil
            engineSource = nil
            report(error)
        }
    }

    func restartEngine() {
        guard let cfg = engineConfig else { return }
        engine.stop()
        engineConfig = nil
        applyEngine(cfg)
    }

    private func switchDefaultToPhysical(_ devices: [AudioDeviceInfo], preferring hp: AudioDeviceInfo? = nil) {
        let target = hp.flatMap { h in devices.first { $0.uid == h.uid } }
            ?? activeHeadphones.flatMap { a in devices.first { $0.uid == a.device.uid } }
            ?? AudioDevices.builtInSpeakers(in: devices)
            ?? devices.first { $0.hasOutput && !$0.isOwnedBySpatialBridge && $0.transport != .aggregate && $0.transport != .virtual }
        if let target { try? AudioDevices.setDefaultOutput(target.id) }
    }

    private func report(_ error: Error) {
        lastError = String(describing: error)
        log.error("\(String(describing: error), privacy: .public)")
    }

    // MARK: User actions

    func useNativeRouteNow() {
        route = .native
        if let uid = nativeRouteUID {
            let id = AudioObject.deviceID(forUID: uid)
            if id != kAudioObjectUnknown { try? AudioDevices.setDefaultOutput(id) }
        }
    }

    func selectSpatialBridgeOutput() {
        let id = AudioObject.deviceID(forUID: SpatialBridgeIDs.loopbackDeviceUID)
        guard id != kAudioObjectUnknown else { lastError = "The Audio Works output is not installed."; return }
        try? AudioDevices.setDefaultOutput(id)
        monitor.refresh()
    }

    func refreshLoopbackFormat() {
        loopbackRate = LoopbackFormat.sampleRate
        loopbackDepth = LoopbackFormat.bitDepth
        loopbackRates = LoopbackFormat.availableRates
        loopbackDepths = LoopbackFormat.availableDepths
        loopbackChannels = LoopbackFormat.channels
        loopbackLayouts = LoopbackFormat.availableChannelCounts
    }

    /// 9.1.6 (16 channels) or 7.1.4 (12 channels, the layout Apple's headphone tuning is made for).
    /// The engine restarts by itself when the device reports the new channel count.
    func setLoopbackChannels(_ count: Int) {
        do { try LoopbackFormat.setChannels(count) } catch { lastError = "Couldn’t change the speaker layout: \(error.localizedDescription)" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.refreshLoopbackFormat(); self.monitor.refresh() }
    }

    func setLoopbackRate(_ rate: Double) {
        do { try LoopbackFormat.setSampleRate(rate) } catch { lastError = "Couldn’t set sample rate: \(error.localizedDescription)" }
        // The driver applies format changes asynchronously (Core Audio reconfigures the device).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.refreshLoopbackFormat() }
    }

    func setLoopbackDepth(_ depth: LoopbackFormat.BitDepth) {
        do { try LoopbackFormat.setBitDepth(depth) } catch { lastError = "Couldn’t set bit depth: \(error.localizedDescription)" }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { self.refreshLoopbackFormat() }
    }

    func installDriver() {
        busy = true
        Task.detached {
            do {
                try DriverManager.install()
                await MainActor.run { self.lastError = nil }
            } catch {
                await MainActor.run { self.lastError = "Driver install failed: \(error.localizedDescription)" }
            }
            // coreaudiod restarts; give it a moment to publish the device.
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            await MainActor.run {
                self.busy = false
                self.monitor.refresh()
                if self.driverState == .active { self.reconcile(routeChanged: true) }
            }
        }
    }

    func uninstallDriver() {
        busy = true
        engine.stop()
        engineConfig = nil
        volumeLink.update(for: nil)
        if defaultOutputUID == SpatialBridgeIDs.loopbackDeviceUID { switchDefaultToPhysical(devices) }
        Task.detached {
            do { try DriverManager.uninstall() } catch {
                await MainActor.run { self.lastError = "Driver removal failed: \(error.localizedDescription)" }
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            await MainActor.run { self.busy = false; self.monitor.refresh() }
        }
    }

    // MARK: Updates

    /// Runs once at every start: asks GitHub for the latest release and installs it when "Update automatically" is on.
    private func checkForUpdate() {
        Task {
            do {
                let r = try await AppUpdate.latest()
                guard AppUpdate.isNewer(r.version, than: Self.appVersion) else { updateStatus = "Up to date"; return }
                update = r
                updateStatus = "Version \(r.version) is available"
                if autoUpdate { installUpdate() }
            } catch {
                updateStatus = "Could not check for updates: \(error.localizedDescription)"
            }
        }
    }

    func installUpdate() {
        guard let r = update, !updating else { return }
        updating = true
        updateStatus = "Installing version \(r.version)…"
        let app = Bundle.main.bundleURL
        Task {
            do {
                try await Task.detached { try await AppUpdate.install(r, over: app) }.value
                // Reopen the new copy once this one has quit.
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/bin/sh")
                p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; open \"$0\"", app.path]
                try p.run()
                NSApp.terminate(nil)
            } catch {
                updating = false
                updateStatus = "Update failed: \(error.localizedDescription)"
            }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Launch at login: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Apple Music

    @Published private(set) var musicAtmosSetting: AppleMusicAtmos.Setting = .automatic

    func refreshMusicSetting() {
        Task.detached(priority: .utility) {
            // File read: fast and non-blocking.
            let value = AppleMusicAtmos.read()
            await MainActor.run { if self.musicAtmosSetting != value { self.musicAtmosSetting = value } }
        }
    }

    func setMusicAtmosAutomatic() {
        Task.detached {
            let result = AppleMusicAtmos.setAutomatic()
            await MainActor.run {
                if let result { self.lastError = result }
                self.refreshMusicSetting()
            }
        }
    }

    // MARK: Presentation helpers

    /// The real playback format, from the signal actually arriving at the engine.
    var formatLabel: String? {
        guard let s = engineStatus, s.isRunning else { return nil }
        return s.detectedFormat.label
    }

    var defaultOutputName: String {
        devices.first { $0.uid == defaultOutputUID }?.name ?? "—"
    }

    var activeStateSummary: String {
        guard let hp = activeHeadphones else { return "No headphones connected" }
        switch engineSource {
        case .loopbackDevice?: return "Spatial Engine → \(hp.device.name)"
        case .systemTap?: return "Stereo spatializer → \(hp.device.name)"
        default: break
        }
        if let n = nativeRouteUID, defaultOutputUID == n { return "macOS Spatial Audio → \(hp.device.name)" }
        if route == .atmosEngine && driverState != .active { return "Install the Audio Works output to enable Atmos" }
        if route == .native, nativeRouteUID != nil { return "Select “\(hp.device.name) – Spatial Audio” in the Sound menu" }
        if route == .atmosEngine { return "Select “Audio Works” in the Sound menu" }
        return "\(hp.device.name) (not spatialized)"
    }

    func diagnosticsReport() -> String {
        var lines: [String] = []
        lines.append("Audio Works diagnostics — \(Date())")
        lines.append("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        lines.append("Route: \(route.rawValue)  mode: \(mode.rawValue)  hrtf: \(hrtf.rawValue)  driver: \(driverState)")
        lines.append("Default output: \(defaultOutputName) [\(defaultOutputUID ?? "-")]")
        lines.append("Active headphones: \(activeHeadphones?.device.name ?? "-")")
        if let s = engineStatus {
            if s.isRunning, s.effectiveMode != .off {
                if s.systemTuningActive {
                    lines.append("Rendering: macOS headphone tuning, \(s.tuningDifferences.isEmpty ? "exact" : "NOT exact") (\(s.tuningVerified) values equal to the system files, \(s.tuningDifferences.count) different)")
                    if !s.tuningDifferences.isEmpty { lines.append("Rendering differences: " + s.tuningDifferences.joined(separator: ", ")) }
                    if s.appleStereoActive { lines.append("Stereo: Apple spatial upmix (Apple's stereo upmixer to 5.1 and stereo headphone preset)") }
                    else if s.inputChannels == 16 { lines.append("Layout: 9.1.6 (12 speakers Apple-tuned; wides and top-middle at standard positions)") }
                    else if s.inputChannels == 12 { lines.append("Layout: 7.1.4 (all 12 speakers Apple-tuned)") }
                } else {
                    lines.append("Rendering: dry (virtual speakers, no room)")
                }
                if let f = s.tuningFallback { lines.append("Rendering fallback: \(f)") }
            }
            lines.append("Engine: running=\(s.isRunning) in=\(s.inputChannels)ch \(Int(s.sampleRate))Hz format=\(s.detectedFormat.label) hrtfPersonal=\(s.personalizedHRTFActive) underruns=\(s.underruns) err=\(s.lastError ?? "-")")
        }
        lines.append("")
        for p in profiles {
            let d = p.device
            lines.append("• \(d.name) [\(d.uid)] \(d.transport.label) in:\(d.inputChannels) out:\(d.outputChannels) \(Int(d.nominalSampleRate))Hz rates:\(d.availableSampleRates.map { Int($0) }) src:\(d.outputDataSource ?? "-") layout:\(d.outputChannelLayout.joined(separator: " ")) → \(p.confidence.rawValue) (\(p.reasons.joined(separator: "; ")))")
        }
        return lines.joined(separator: "\n")
    }
}

extension DetectedFormat {
    var label: String {
        switch self {
        case .silence: "No audio"
        case .stereo: "Spatialize Stereo"
        case .surround5_1: "Multichannel 5.1"
        case .surround7_1: "Multichannel 7.1"
        case .mono: "Mono"
        case .atmos7_1_4: "Dolby Atmos · 7.1.4"
        case .atmos9_1_6: "Dolby Atmos · 9.1.6"
        case .atmosExtended: "Dolby Atmos · extended"
        }
    }
}


// MARK: - Per-app routing

struct AudioAppEntry: Identifiable, Hashable {
    var id: String { bundleID }
    let bundleID: String
    let name: String
    let icon: NSImage?
    let isPlaying: Bool
    let isRunning: Bool
    var isBackground = false
}

extension AppController {
    /// Apps that have Core Audio process objects (they've opened audio), plus apps with saved routes.
    func refreshAudioApps() {
        let running = NSWorkspace.shared.runningApplications
        var byBundle: [String: NSRunningApplication] = [:]
        for app in running { if let b = app.bundleIdentifier { byBundle[b] = app } }
        // Helper apps ("com.hnc.Discord.helper.Renderer") fold into their parent app; the process tap
        // captures them with the parent (prefix match), so they are one row.
        let all = Set(byBundle.keys)
        let known = all.filter { b in !all.contains { b.hasPrefix($0 + ".") } }
        let procs = AudioProcesses.list(knownApps: known)
        var playing: [String: Bool] = [:]
        for p in procs where p.appBundleID != Bundle.main.bundleIdentifier {
            playing[p.appBundleID] = (playing[p.appBundleID] ?? false) || p.isRunningOutput
        }
        for b in appRoutes.keys where playing[b] == nil { playing[b] = false }
        let entries: [AudioAppEntry] = playing.compactMap { bundle, isPlaying in
            let app = byBundle[bundle]
            // Skip system daemons with no app (coreaudiod helpers, etc.) unless the user routed them.
            if app == nil, appRoutes[bundle] == nil { return nil }
            if let app, app.activationPolicy == .prohibited, appRoutes[bundle] == nil { return nil }
            let url = app?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
            let name = app?.localizedName ?? url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? bundle
            let icon = app?.icon ?? url.map { NSWorkspace.shared.icon(forFile: $0.path) }
            return AudioAppEntry(bundleID: bundle, name: name, icon: icon, isPlaying: isPlaying, isRunning: app != nil,
                                 isBackground: (app?.activationPolicy ?? .regular) != .regular)
        }
        .sorted { ($0.isPlaying ? 0 : 1, $0.name.lowercased()) < ($1.isPlaying ? 0 : 1, $1.name.lowercased()) }
        if entries != audioApps { audioApps = entries }
    }

    func outputs(forApp bundleID: String) -> [String] { appRoutes[bundleID] ?? [] }

    /// Toggle one output for an app. An empty set means "follow the system output".
    func toggleRoute(app bundleID: String, output uid: String) {
        var set = appRoutes[bundleID] ?? []
        if let i = set.firstIndex(of: uid) { set.remove(at: i) } else { set.append(uid) }
        setRoute(app: bundleID, outputs: set)
    }

    func setRoute(app bundleID: String, outputs: [String]) {
        var r = appRoutes
        r[bundleID] = outputs.isEmpty ? nil : outputs
        guard r != appRoutes else { return }
        appRoutes = r
        prefs.appRoutes = r
        reconcileAppEngines()
    }

    /// Start / update / stop one process-tap engine per routed app.
    func reconcileAppEngines() {
        var wanted: [String: SpatialEngineConfiguration] = [:]
        let present = Set(outputCandidates.map(\.uid))
        for (bundle, uids) in appRoutes {
            let targets = uids.filter(present.contains).map { uid -> OutputTarget in
                var t = engineTarget(target(for: uid)); t.enabled = true; return t
            }
            guard let first = targets.first, let source = Self.appTapSource(bundleIDs: [bundle]) else { continue }
            var c = SpatialEngineConfiguration(source: source, outputDeviceUID: first.deviceUID)
            c.mode = (mode == .off) ? .off : .fixed
            c.hrtf = hrtf
            c.stereoStyle = stereoStyle
            c.tuning = tuning
            c.outputGainDB = outputGainDB
            c.outputs = targets
            wanted[bundle] = c
        }
        for (bundle, entry) in appEngines where wanted[bundle] == nil {
            entry.engine.stop()
            appEngines[bundle] = nil
        }
        for (bundle, cfg) in wanted {
            do {
                if let entry = appEngines[bundle] {
                    guard entry.config != cfg else { continue }
                    if entry.config.outputs.map(\.deviceUID) == cfg.outputs.map(\.deviceUID) {
                        try entry.engine.update(cfg)
                    } else {
                        entry.engine.stop()
                        try entry.engine.start(cfg)
                    }
                    appEngines[bundle] = (entry.engine, cfg)
                } else {
                    let e = SpatialEngine()
                    try e.start(cfg)
                    appEngines[bundle] = (e, cfg)
                }
            } catch {
                appEngines[bundle]?.engine.stop()
                appEngines[bundle] = nil
                lastError = "Couldn’t route \(audioApps.first { $0.bundleID == bundle }?.name ?? bundle): \(error)"
            }
        }
    }

    func stopAppEngines() {
        for (_, e) in appEngines { e.engine.stop() }
        appEngines = [:]
    }

    var appRoutingAvailable: Bool { Self.appTapSource(bundleIDs: ["x"]) != nil }

    /// Engine source for an app's audio. Returns nil until the engine supports process taps.
    static func appTapSource(bundleIDs: [String]) -> SpatialSource? {
        if #available(macOS 14.2, *) { return .processTap(bundleIDs: bundleIDs) }
        return nil
    }
}
