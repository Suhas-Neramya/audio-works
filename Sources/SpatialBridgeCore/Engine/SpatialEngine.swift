import AudioToolbox
import CoreAudio
import Foundation

/// Binaural renderer built on Apple's AUSpatialMixer, driven with raw AudioUnits / IOProcs.
///
/// Not thread-safe: call every method (and read `status`) from the main thread.
public final class SpatialEngine {
    /// Called on the main queue ~10 Hz while running (and once after stopping).
    public var onStatusChange: ((SpatialEngineStatus) -> Void)?

    public private(set) var configuration: SpatialEngineConfiguration?

    /// Isolate one speaker channel (index in the 9.1.6 / source layout shown by `channelLevels`), or nil.
    /// Live; kept across engine restarts.
    public var soloChannel: Int? {
        didSet { core?.setSolo(soloChannel) }
    }

    private var path: SEPath?
    var core: SERenderCore?
    private var mixer: SESpatialMixer?
    private var layout = SESpeakerLayout.forChannels(0)
    /// Layout of the mixer's buses: `layout`, or 9.1.6 while the stereo upmixer feeds the mixer.
    private var mixerLayout = SESpeakerLayout.forChannels(0)
    /// Upmix configuration the mixer was built with: 0 none, 1 stereo source (16-bus mixer), 2 adaptive.
    private var upmixKindBuilt = 0
    private var timer: DispatchSourceTimer?
    private var startedAt = Date()
    private var lastError: String?
    private var notices: [String] = []
    private var lastActive: [Date] = []
    private var effectiveMode: SpatialRenderMode = .off
    private var headTrackingAvailable = false
    private var hrtfActive = false
    private var tuningFallback: String?
    private var hrtfCheckCounter = 0
    private var aliveListener: PropertyListener?
    // Multi-output
    private var multiDevice: SEMultiOutputDevice?
    /// Device UIDs of the per-output chains the engine was built with (empty = legacy single output).
    private var builtTargetUIDs: [String] = []
    private var outputNotices: [String] = []
    private var latencyCache: [String: Float] = [:]
    /// Targets as configured (Dynamic EQ targets still carry their flat preset bands).
    private var publishedTargets: [OutputTarget] = []
    /// Live Dynamic EQ state per output device (kept across restarts so the curve doesn't reset).
    private var dynamicStates: [String: DynamicEQ.State] = [:]
    private var devicesListener: PropertyListener?
    /// Audio Works device volume / mute, applied after rendering (driver >= 3 keeps the loopback
    /// bit-transparent, so the renderer always sees the decoder's original levels).
    private var volumeListeners: [PropertyListener] = []
    private var deviceVolume: (scalar: Float, muted: Bool) = (1, false)

    /// The first driver build whose loopback ignores volume / mute (the engine applies them instead).
    public static let transparentLoopbackDriverVersion = 3

    public init() {}

    /// Volume taper of the Audio Works device (same as its dB control): amplitude = scalar^2,
    /// i.e. 40*log10(scalar) dB, silent at the bottom of the -64 dB range.
    static func volumeGain(scalar: Float, muted: Bool) -> Float {
        if muted || !(scalar > 0) { return 0 }
        let g = min(scalar, 1) * min(scalar, 1)
        return g <= powf(10, -64 / 20) ? 0 : g
    }

    private func watchDeviceVolume(_ config: SpatialEngineConfiguration) {
        volumeListeners.forEach { $0.cancel() }
        volumeListeners = []
        deviceVolume = (1, false)
        guard case .loopbackDevice(let uid) = config.source, uid == SpatialBridgeIDs.loopbackDeviceUID,
              (DriverManager.installedVersion ?? 0) >= Self.transparentLoopbackDriverVersion else { return }
        let id = AudioObject.deviceID(forUID: uid)
        guard id != kAudioObjectUnknown else { return }
        let volAddr = AudioObjectPropertyAddress(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyScopeOutput)
        let muteAddr = AudioObjectPropertyAddress(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        let read = { [weak self] in
            guard let self else { return }
            let v = (try? AudioObject.get(id, volAddr, default: Float32(1))) ?? 1
            let m = (try? AudioObject.get(id, muteAddr, default: UInt32(0))) ?? 0
            self.deviceVolume = (v, m != 0)
            self.applyGain()
        }
        for a in [volAddr, muteAddr] {
            if let l = try? PropertyListener(object: id, address: a, handler: read) { volumeListeners.append(l) }
        }
        read()
    }

    private func applyGain() {
        guard let core, let config = configuration else { return }
        // Volume on the headphones' own control: only mute / zero is applied here, so the render leaves
        // at full level, exactly as when an app plays to the headphones directly.
        let v = config.hardwareVolume && deviceVolume.scalar > 0 ? 1 : deviceVolume.scalar
        core.setGain(powf(10, config.outputGainDB / 20) * Self.volumeGain(scalar: v, muted: deviceVolume.muted))
        // The other outputs of a multi-output set follow the slider in their own gain.
        if config.hardwareVolume, let m = core.multiOutput, publishedTargets.count > 1 { m.publish(publishedTargets.map(effectiveTarget)) }
    }

    /// Slider attenuation for an output other than the one whose hardware volume carries it, dB.
    private func followerGainDB(_ uid: String) -> Float {
        guard let config = configuration, config.hardwareVolume, uid != config.outputDeviceUID, deviceVolume.scalar > 0 else { return 0 }
        return max(40 * log10f(min(deviceVolume.scalar, 1)), -64)
    }

    deinit { teardown() }

    public var isRunning: Bool { path != nil }

    // MARK: Lifecycle

    public func start(_ config: SpatialEngineConfiguration) throws {
        teardown()
        lastError = nil
        notices = []
        do {
            try bringUp(config)
        } catch {
            teardown()
            lastError = "\(error)"
            publish()
            throw error
        }
        startTimer()
        publish()
    }

    public func update(_ config: SpatialEngineConfiguration) throws {
        guard let old = configuration, path != nil else {
            try start(config)
            return
        }
        if old.source != config.source {
            try start(config)
            return
        }
        // Outputs: rebuild only when the set of usable enabled devices changes (or, without multi-output,
        // when the single output device changes); everything else is published live.
        let plan = planOutputs(config)
        let newUIDs = plan.targets.map(\.deviceUID)
        if Set(newUIDs) != Set(builtTargetUIDs) || (newUIDs.isEmpty && old.outputDeviceUID != config.outputDeviceUID) {
            try start(config)
            return
        }
        guard let core else { return }
        configuration = config
        applyGain()
        outputNotices = plan.notices
        if let m = core.multiOutput {
            publishTargets(plan.targets, to: m)
            refreshLatency()
        }

        let newEffective = resolveMode(config.mode)
        var needsRebuild = false
        if core.channels == 2 && old.stereoStyle != config.stereoStyle { needsRebuild = true }
        if upmixKind(config, newEffective) != upmixKindBuilt { needsRebuild = true }
        if old.tuning != config.tuning { needsRebuild = true }
        if let mixer, !needsRebuild {
            if old.hrtf != config.hrtf && !mixer.setHRTFLive(config.hrtf) { needsRebuild = true }
            if (newEffective == .headTracked) != (effectiveMode == .headTracked),
               !mixer.setHeadTrackingLive(newEffective == .headTracked) { needsRebuild = true }
            if old.speakerDistance != config.speakerDistance { mixer.setDistanceLive(config.speakerDistance, layout: mixerLayout) }
            if old.lfeGainDB != config.lfeGainDB { mixer.setLFEGainLive(config.lfeGainDB, layout: mixerLayout) }
        }
        effectiveMode = newEffective
        if needsRebuild {
            do {
                try rebuildMixer(config)
            } catch {
                lastError = "\(error)"
                publish()
                throw error
            }
        }
        core.setSpatial(newEffective != .off)
        hrtfCheckCounter = 0
        publish()
    }

    public func stop() {
        teardown()
        publish()
    }

    /// Diagnostics: capture the rendered stereo output (single-output mode). Returns the sample rate.
    @discardableResult
    public func startRecording(seconds: Double) -> Double {
        guard let core else { return 0 }
        core.startRecording(frames: Int(seconds * core.sampleRate))
        return core.sampleRate
    }
    /// Interleaved stereo samples captured so far (stops the capture).
    public func takeRecording() -> [Float] { core?.takeRecording() ?? [] }

    // MARK: Status

    public var status: SpatialEngineStatus {
        var s = SpatialEngineStatus()
        s.isRunning = path != nil
        s.effectiveMode = path != nil ? effectiveMode : .off
        s.headTrackingAvailable = headTrackingAvailable
        s.personalizedHRTFActive = hrtfActive
        s.systemTuningActive = mixer?.systemBed ?? false
        s.tuningVerified = mixer?.tuningVerified ?? 0
        s.tuningDifferences = mixer?.tuningDifferences ?? []
        s.tuningFallback = mixer == nil ? nil : tuningFallback
        s.lastError = lastError
        let allNotices = notices + outputNotices + [path?.liveNotice].compactMap { $0 }
        s.notice = allNotices.isEmpty ? nil : allNotices.joined(separator: " ")
        guard let core else { return s }
        s.inputChannels = core.channels
        s.sampleRate = core.sampleRate
        let inputLevels = core.inputLevels
        s.upmixActive = effectiveMode == .fixed && core.upmixEngaged && core.binauralRendered
        s.channelLevels = s.upmixActive ? core.upmixLevels : inputLevels
        if s.upmixActive, core.appleStereoOn, let a = core.appleStereo {
            s.appleStereoActive = true
            s.systemTuningActive = true
            s.tuningVerified = a.tuningVerified
            s.tuningDifferences = a.tuningDifferences
            if a.renderErrors > 0, s.lastError == nil { s.lastError = "Apple's stereo spatializer failed to render (\(a.renderErrors)x)" }
        }
        if let m = core.multiOutput {
            // Per output; the overall level is the maximum over outputs.
            var levels: [String: [Float]] = [:]
            var out: [Float] = [0, 0]
            for (k, uid) in m.uids.enumerated() {
                let l = m.levels(k)
                levels[uid] = l
                out[0] = max(out[0], l[0]); out[1] = max(out[1], l[1])
            }
            s.outputLevelsByDevice = levels
            var spectrum: [String: [Float]] = [:]
            for (k, uid) in m.uids.enumerated() { spectrum[uid] = m.bandEnergies(k).map { 10 * log10f(max($0, 1e-12)) } }
            s.outputSpectrumDB = spectrum
            for t in publishedTargets where t.eq.enabled && t.eq.isDynamic {
                if let st = dynamicStates[t.deviceUID] { s.dynamicEQ[t.deviceUID] = st }
            }
            s.outputLevels = out
            s.outputLatencyMS = latencyCache
        } else {
            s.outputLevels = core.outputLevels
        }
        s.renderedFrames = core.state.pointee.renderedFrames
        s.underruns = Int(core.state.pointee.underruns)
        s.overruns = Int(core.state.pointee.overruns) + (path?.extraOverruns ?? 0)
        // Always from the real source channels: upmixed stereo is never reported as Atmos.
        s.detectedFormat = detectFormat(levels: inputLevels, now: Date())
        if s.lastError == nil {
            if core.state.pointee.renderErrors > 0 {
                s.lastError = "AUSpatialMixer render failed: \(CoreAudioError.fourCC(core.state.pointee.lastRenderStatus)) "
                    + "(\(core.state.pointee.renderErrors)x)"
            } else if let d = path?.diagnostic(core: core, runningFor: Date().timeIntervalSince(startedAt)) {
                s.lastError = d
            }
        }
        return s
    }

    // MARK: Internals

    private func makePath(_ config: SpatialEngineConfiguration, output: SEOutputSpec, clockUID: String) throws -> SEPath {
        switch config.source {
        case .testSignal(let channels):
            return try SETestSignalPath(channels: channels, output: output)
        case .testSignalLabels(let labels):
            return try SETestSignalPath(channels: labels.count, labels: labels, output: output)
        case .testSignalStereoLead(let channels, let seconds):
            return try SETestSignalPath(channels: channels, stereoLeadSeconds: seconds, output: output)
        case .loopbackDevice(let uid):
            return try SELoopbackPath(inputUID: uid, output: output)
        case .processTap(let bundleIDs):
            guard #available(macOS 14.2, *) else {
                throw SpatialEngineError.unsupported("Process taps require macOS 14.2 or later")
            }
            return try SEProcessTapPath(bundleIDs: bundleIDs, output: output, clockUID: clockUID)
        case .systemTap(let tapUID):
            guard #available(macOS 14.2, *) else {
                throw SpatialEngineError.unsupported("System audio taps require macOS 14.2 or later")
            }
            if tapUID != config.outputDeviceUID {
                notices.append("Tap device \(tapUID) differs from output \(config.outputDeviceUID); using the tap device for output.")
            }
            return try SESystemTapPath(outputUID: tapUID)
        }
    }

    private func outputUID(for config: SpatialEngineConfiguration) -> String {
        if case .systemTap(let uid) = config.source { return uid }
        return config.outputDeviceUID
    }

    private func resolveMode(_ mode: SpatialRenderMode) -> SpatialRenderMode {
        notices.removeAll { $0.hasPrefix("Head tracking") }
        if mode == .headTracked && !headTrackingAvailable {
            notices.append("Head tracking is not available on this output device (needs AirPods-class headphones); rendering fixed.")
            return .fixed
        }
        return mode
    }

    /// Usable enabled outputs (deduplicated, connected, not Spatial Bridge / aggregate devices, with output
    /// channels) and the clock master. Empty `targets` = legacy single output (`outputDeviceUID`).
    private func planOutputs(_ config: SpatialEngineConfiguration) -> (targets: [OutputTarget], master: String, notices: [String]) {
        guard !config.outputs.isEmpty else { return ([], outputUID(for: config), []) }
        var notes: [String] = []
        var seen = Set<String>()
        var targets: [OutputTarget] = []
        for t in config.outputs where t.enabled && !seen.contains(t.deviceUID) {
            seen.insert(t.deviceUID)
            let id = AudioObject.deviceID(forUID: t.deviceUID)
            if id == kAudioObjectUnknown {
                notes.append("Output \(t.deviceUID) is not connected; skipped.")
                continue
            }
            if t.deviceUID.hasPrefix("SpatialBridge") || SEHAL.transport(id) == kAudioDeviceTransportTypeAggregate {
                notes.append("Output \(SEHAL.name(id)) is an Audio Works or aggregate device; skipped.")
                continue
            }
            if SEHAL.channelCount(id, input: false) == 0 {
                notes.append("Output \(SEHAL.name(id)) has no output channels; skipped.")
                continue
            }
            targets.append(t)
        }
        if case .systemTap(let tapUID) = config.source {
            // The system tap renders inside the tapped device's own aggregate: one output only.
            if targets.contains(where: { $0.deviceUID != tapUID }) {
                notes.append("System tap plays only to the tapped device; other outputs are ignored (use the loopback source for multi-output).")
            }
            let t = targets.first { $0.deviceUID == tapUID } ?? OutputTarget(deviceUID: tapUID)
            return ([t], tapUID, notes)
        }
        if targets.isEmpty {
            notes.append("No usable output is enabled; playing to \(config.outputDeviceUID).")
            return ([], config.outputDeviceUID, notes)
        }
        let master = targets.contains { $0.deviceUID == config.outputDeviceUID } ? config.outputDeviceUID : targets[0].deviceUID
        return (targets, master, notes)
    }

    private func refreshLatency() {
        var d: [String: Float] = [:]
        for uid in builtTargetUIDs {
            let id = AudioObject.deviceID(forUID: uid)
            if id != kAudioObjectUnknown, let ms = AudioDevices.outputLatencyMS(id) { d[uid] = ms }
        }
        latencyCache = d
    }

    /// A device appeared / disappeared: rebuild when the usable target set changed.
    private func recheckOutputs() {
        guard let config = configuration, path != nil, !builtTargetUIDs.isEmpty else { return }
        if case .systemTap = config.source { return }
        let plan = planOutputs(config)
        let uids = plan.targets.map(\.deviceUID)
        if Set(uids) == Set(builtTargetUIDs) { return }
        if uids.isEmpty {
            teardown()
            lastError = "Output device disappeared"
            publish()
            return
        }
        try? start(config)
    }

    private func bringUp(_ config: SpatialEngineConfiguration) throws {
        let plan = planOutputs(config)
        outputNotices = plan.notices
        let outUID = plan.master
        let outID = AudioObject.deviceID(forUID: outUID)
        guard outID != kAudioObjectUnknown else { throw SpatialEngineError.deviceNotFound(outUID) }
        headTrackingAvailable = SEHAL.supportsHeadTracking(outID)
        effectiveMode = resolveMode(config.mode)

        // Output device: legacy stereo AUHAL; one target -> its own AUHAL (2 ch, or 1 for mono devices);
        // several -> private aggregate, every target writing its L/R into its sub-device's first channels.
        var spec = SEOutputSpec(deviceID: outID, channels: 2)
        var channelMap: [(offset: Int, count: Int)] = []
        var isTap = false
        if case .systemTap = config.source { isTap = true }
        if !plan.targets.isEmpty {
            if isTap {
                let n = SEHAL.channelCount(outID, input: false)
                channelMap = [(0, n)]
                spec.channels = n
            } else if plan.targets.count == 1 {
                let n = min(SEHAL.channelCount(outID, input: false), 2)
                spec.channels = max(n, 1)
                channelMap = [(0, spec.channels)]
            } else {
                let dev = try SEMultiOutputDevice(targetUIDs: plan.targets.map(\.deviceUID), masterUID: plan.master)
                multiDevice = dev
                notices.append(contentsOf: dev.notes)
                spec = SEOutputSpec(deviceID: dev.id, channels: dev.totalChannels)
                channelMap = plan.targets.map { t in
                    if let e = dev.layout.first(where: { $0.uid == t.deviceUID }) { return (e.offset, e.count) }
                    return (0, 0)
                }
            }
        }

        let path = try makePath(config, output: spec, clockUID: outUID)
        self.path = path
        layout = makeLayout(for: path)
        let core = SERenderCore(channels: path.channels, sampleRate: path.sampleRate, layout: layout)
        self.core = core
        if !plan.targets.isEmpty {
            let m = SEMultiOutput(uids: plan.targets.map(\.deviceUID), channelMap: channelMap, totalChannels: spec.channels,
                                  sampleRate: path.sampleRate, maxFrames: core.maxFrames)
            publishTargets(plan.targets, to: m)
            core.attachMulti(m)
            builtTargetUIDs = plan.targets.map(\.deviceUID)
            refreshLatency()
        }
        try path.attach(core: core)
        configuration = config
        try buildMixer(config)
        core.setSpatial(effectiveMode != .off)
        watchDeviceVolume(config)
        applyGain()
        core.setSolo(soloChannel)
        notices.append(contentsOf: path.notes)
        lastActive = Array(repeating: .distantPast, count: path.channels)
        startedAt = Date()
        try path.start()

        if !builtTargetUIDs.isEmpty && !isTap {
            devicesListener = try? PropertyListener(object: AudioObject.system,
                                                    address: AudioObjectPropertyAddress(kAudioHardwarePropertyDevices)) { [weak self] in
                self?.recheckOutputs()
            }
            return
        }
        aliveListener = try? PropertyListener(object: outID, address: AudioObjectPropertyAddress(kAudioDevicePropertyDeviceIsAlive)) { [weak self] in
            guard let self else { return }
            let alive = (try? AudioObject.get(outID, AudioObjectPropertyAddress(kAudioDevicePropertyDeviceIsAlive), default: UInt32(1))) ?? 0
            if alive == 0 {
                self.teardown()
                self.lastError = "Output device disappeared"
                self.publish()
            }
        }
    }

    /// Positions from the source's channel labels when known, else the count-based tables.
    private func makeLayout(for path: SEPath) -> SESpeakerLayout {
        guard let labels = path.channelLabels, labels.count == path.channels,
              let derived = SESpeakerLayout.forLabels(labels) else {
            return SESpeakerLayout.forChannels(path.channels)
        }
        if !derived.unknown.isEmpty {
            let list = derived.unknown.map(String.init).joined(separator: ", ")
            let msg = "Layout: unknown channel label(s) \(list) placed front-centre."
            notices.append(msg)
            FileHandle.standardError.write(("[engine] " + msg + "\n").data(using: .utf8)!)
        }
        return derived.layout
    }

    /// Upmix configuration for StereoStyle.upmix916 (rendered in fixed mode; in off mode the mixer is bypassed;
    /// head tracking gets a plain mixer): 1 = 2-channel source, always upmixed onto a 16-bus 9.1.6 mixer;
    /// 2 = multichannel source with L and R channels, upmixed only while L/R alone carry signal.
    private func upmixKind(_ config: SpatialEngineConfiguration, _ effective: SpatialRenderMode) -> Int {
        guard let core, effective != .headTracked else { return 0 }
        switch config.stereoStyle {
        case .upmix916:
            if core.channels == 2 { return 1 }
            if core.channels > 2, adaptiveUpmixMap() != nil { return 2 }
        case .appleSpatial:
            // 3 / 4: the same two cases through Apple's stereo spatializer.
            if core.channels == 2 { return 3 }
            if core.channels > 2, adaptiveUpmixMap() != nil { return 4 }
        default:
            break
        }
        return 0
    }

    /// For the source layout: upmixer output (9.1.6 index) per source channel by speaker name (-1 = none),
    /// plus the source channels named L and R. Outputs without a matching speaker (e.g. Lw/Rw/Ltm/Rtm on
    /// 7.1.4) are dropped.
    private func adaptiveUpmixMap() -> (map: [Int], left: Int, right: Int)? {
        let names = layout.speakers.map(\.name)
        guard let l = names.firstIndex(of: "L"), let r = names.firstIndex(of: "R") else { return nil }
        var used = Set<Int>()
        let map = names.map { name -> Int in
            guard let i = SESpeakerLayout.names916.firstIndex(of: name), !used.contains(i) else { return -1 }
            used.insert(i)
            return i
        }
        return (map, l, r)
    }

    private func buildMixer(_ config: SpatialEngineConfiguration) throws {
        guard let core else { return }
        core.setMixer(nil)
        mixer = nil
        let kind = upmixKind(config, effectiveMode)
        let upmix = kind == 1
        if kind == 1 || kind == 2 { core.attachUpmix() }
        core.setUpmix(false)
        core.detachAppleStereo()
        upmixKindBuilt = 0
        mixerLayout = upmix ? SESpeakerLayout.forChannels(16) : layout
        let sources = upmix ? 16 : core.channels
        var setup = SEMixerSetup(channels: sources, sampleRate: core.sampleRate, stereoStyle: config.stereoStyle,
                                 hrtf: config.hrtf, headTracking: effectiveMode == .headTracked,
                                 distance: config.speakerDistance, lfeGainDB: config.lfeGainDB, tuning: config.tuning)
        tuningFallback = nil
        var built: SESpatialMixer?
        if setup.tuning == .system {
            if sources <= 2 {
                tuningFallback = "2-channel source: the macOS surround tuning does not apply, plain virtual speakers are used."
            } else if mixerLayout.bedTag == nil {
                tuningFallback = "This \(sources)-channel layout has no macOS headphone tuning; rendering without a room."
            } else {
                do { built = try SESpatialMixer(setup: setup, layout: mixerLayout, refCon: UnsafeMutableRawPointer(core.state)) }
                catch { tuningFallback = "The macOS headphone tuning could not be loaded (\(error)); rendering without a room." }
            }
        }
        if built == nil {
            setup.tuning = .dry
            built = try SESpatialMixer(setup: setup, layout: mixerLayout, refCon: UnsafeMutableRawPointer(core.state))
        }
        let m = built!
        // The system tuning filters and levels the LFE channel inside the mixer.
        core.setLFEFilter(!m.systemBed)
        mixer = m
        if kind == 1 { core.setUpmix(true) }
        if kind == 2, let a = adaptiveUpmixMap() { core.setAdaptiveUpmix(map: a.map, left: a.left, right: a.right) }
        if kind >= 3 {
            do {
                try core.attachAppleStereo(hrtf: config.hrtf)
                if kind == 3 {
                    core.setAppleStereo(adaptive: false)
                    tuningFallback = nil   // the stereo chain brings its own Apple tuning
                } else if let a = adaptiveUpmixMap() {
                    core.setAppleStereo(adaptive: true, left: a.left, right: a.right)
                }
            } catch {
                core.detachAppleStereo()
                tuningFallback = "Apple's stereo spatializer could not be loaded (\(error)); stereo plays without it."
            }
        }
        upmixKindBuilt = kind
        core.setMixer(m.unit)
        hrtfActive = m.personalizedHRTFActive
        notices.removeAll { $0.hasPrefix("Mixer:") }
        notices.append(contentsOf: m.notes.map { "Mixer: \($0)" })
    }

    private func rebuildMixer(_ config: SpatialEngineConfiguration) throws {
        guard let path else { return }
        path.pause()
        defer { try? path.resume() }
        try buildMixer(config)
    }

    private func teardown() {
        timer?.cancel()
        timer = nil
        aliveListener?.cancel()
        aliveListener = nil
        volumeListeners.forEach { $0.cancel() }
        volumeListeners = []
        devicesListener?.cancel()
        devicesListener = nil
        path?.pause()
        path?.teardown()
        path = nil
        multiDevice?.destroy()
        multiDevice = nil
        builtTargetUIDs = []
        latencyCache = [:]
        outputNotices = []
        core?.setMixer(nil)
        mixer = nil
        upmixKindBuilt = 0
        core = nil
        configuration = nil
    }

    private func detectFormat(levels: [Float], now: Date) -> DetectedFormat {
        // A channel is "present" when it carries any signal at all (-120 dBFS RMS), not when it is loud:
        // quiet height / surround channels of an Atmos mix are still part of the programme. (A -60 dBFS
        // threshold made the format, and the speaker map, collapse to the front pair at low volume.)
        let threshold: Float = 1e-6    // -120 dBFS RMS
        if lastActive.count != levels.count { lastActive = Array(repeating: .distantPast, count: levels.count) }
        for (i, l) in levels.enumerated() where l > threshold { lastActive[i] = now }
        let active = lastActive.map { now.timeIntervalSince($0) < 3 }
        guard active.contains(true) else { return .silence }
        if levels.count == 1 { return .mono }
        func any(_ r: Range<Int>) -> Bool { r.contains { $0 < active.count && active[$0] } }
        if levels.count > 12 {
            // Roles come from the speaker layout (labels or count table). Apple's decoder renders the whole
            // bed to the device layout, so ANY height / wide / extra channel decides the label (wides are
            // only intermittently active and must not decide on their own). Bed-only: 7.1 / 5.1 rules.
            var extra = false, rear = false, bed = false
            for i in active.indices where active[i] {
                switch layout.role(i) {
                case .extra: extra = true
                case .rear7_1: rear = true
                case .bed5_1: bed = true
                case .front: break
                }
            }
            if extra { return layout.isAtmos9_1_6 ? .atmos9_1_6 : .atmosExtended }
            if rear { return .surround7_1 }
            if bed { return .surround5_1 }
            return .stereo
        }
        if levels.count >= 12 && any(8..<12) { return .atmos7_1_4 }
        if levels.count >= 8 && any(6..<8) { return .surround7_1 }
        if levels.count >= 6 && any(2..<6) { return .surround5_1 }
        return .stereo
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    // MARK: Dynamic EQ

    private func publishTargets(_ targets: [OutputTarget], to m: SEMultiOutput) {
        publishedTargets = targets
        m.publish(targets.map(effectiveTarget))
    }

    /// A target as rendered: follower volume, and a Dynamic preset's current live gains (flat until the
    /// analyser has heard music).
    private func effectiveTarget(_ t: OutputTarget) -> OutputTarget {
        var t = t
        t.gainDB += followerGainDB(t.deviceUID)
        guard t.eq.enabled, t.eq.isDynamic else { return t }
        t.eq = t.eq.withDynamicGains(dynamicStates[t.deviceUID]?.gains ?? Array(repeating: 0, count: DynamicEQ.bandCount))
        return t
    }

    /// One control step for every output using the Dynamic preset (engine tick, 10 Hz).
    private func stepDynamicEQ(dt: Double) {
        guard let m = core?.multiOutput else { return }
        var updated: [OutputTarget] = []
        for t in publishedTargets where t.eq.enabled && t.eq.isDynamic {
            guard let k = m.uids.firstIndex(of: t.deviceUID) else { continue }
            dynamicStates[t.deviceUID] = DynamicEQ.step(dynamicStates[t.deviceUID] ?? DynamicEQ.State(),
                                                        energies: m.bandEnergies(k), dt: dt)
            updated.append(effectiveTarget(t))
        }
        if !updated.isEmpty { m.publish(updated) }   // unchanged values are skipped by publish
    }

    private func tick() {
        stepDynamicEQ(dt: 0.1)
        hrtfCheckCounter += 1
        if hrtfCheckCounter % 10 == 1, let mixer { hrtfActive = mixer.personalizedHRTFActive }
        publish()
    }

    private func publish() {
        guard let cb = onStatusChange else { return }
        let s = status
        if Thread.isMainThread { cb(s) } else { DispatchQueue.main.async { cb(s) } }
    }
}
