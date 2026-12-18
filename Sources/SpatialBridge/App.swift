import AppKit
import SpatialBridgeCore
import SwiftUI
import SceneKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { AppController.shared.start() }
        // Launched at login: stay in the background. Launched by the user: show the window.
        let launchedAtLogin = (NSAppleEventManager.shared().currentAppleEvent?.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem)) != nil
        if launchedAtLogin {
            NSApp.setActivationPolicy(.accessory)
        }
        // Developer hook (off unless `defaults write dev.spatialbridge.app debugSnapshots -bool true`): `snapshot <pane>` (distributed notification) saves a PNG of the main window
        // to ~/Library/Application Support/Spatial Bridge/snapshots/. Renders only our own window.
        if UserDefaults.standard.bool(forKey: "debugSnapshots") {
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("dev.spatialbridge.snapshot"), object: nil, queue: .main) { note in
            let paneName = note.object as? String
            MainActor.assumeIsolated {
                // Debug: "solo:<n>" / "solo:off" isolates a channel (same as clicking a speaker).
                if let name = paneName, name.hasPrefix("solo:") {
                    AppController.shared.soloChannel = Int(name.dropFirst(5))
                    return
                }
                WindowSnapshot.capture(paneName: paneName)
            }
        }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppController.shared.shutdown() }
    }

    /// Re-opening the app (Finder / Spotlight) brings the settings window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { WindowOpener.open() }
        return true
    }
}

enum WindowOpener {
    @MainActor static var openAction: (() -> Void)?
    @MainActor static func open() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "Audio Works" }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openAction?()
        }
    }
}

@main
struct SpatialBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var controller = AppController.shared

    var body: some Scene {
        Window("Audio Works", id: "main") {
            MainView()
                .environmentObject(controller)
                .frame(minWidth: 760, minHeight: 560)
                .background(WindowActionCapture())
                .onDisappear { NSApp.setActivationPolicy(.accessory) }
        }
        .windowResizability(.contentMinSize)
        .commands { CommandGroup(replacing: .newItem) {} }

        MenuBarExtra(isInserted: Binding(
            get: { controller.showMenuBarIcon },
            set: { if $0 != controller.showMenuBarIcon { controller.showMenuBarIcon = $0 } }
        )) {
            MenuBarView().environmentObject(controller)
        } label: {
            Image(systemName: controller.engineSource != nil || controller.defaultOutputUID == controller.nativeRouteUID && controller.nativeRouteUID != nil
                  ? "headphones.circle.fill" : "headphones.circle")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
enum WindowSnapshot {
    static func capture(paneName: String?) {
        if paneName == "menu" { captureMenu(); return }
        if paneName == "sound" { captureSound(); return }
        if paneName == "dynamic" { captureDynamic(); return }
        if paneName == "align" { captureAlign(); return }
        if let paneName, paneName.hasPrefix("scene") { captureScene(paneName); return }
        if let paneName, paneName.hasPrefix("top") { captureTop(paneName); return }
        WindowOpener.open()
        if let paneName, let pane = Pane.allCases.first(where: { "\($0)" == paneName || $0.rawValue == paneName }) {
            AppController.shared.requestedPane = pane
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            guard let w = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "Audio Works" }),
                  let view = w.contentView?.superview ?? w.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            // Metal-backed SceneKit views don't draw into cacheDisplay: paint their own snapshots in.
            let scnViews = sceneViews(in: view)
            if !scnViews.isEmpty, let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                for v in scnViews {
                    var r = v.convert(v.bounds, to: view)
                    if view.isFlipped { r.origin.y = view.bounds.height - r.maxY }
                    v.snapshot().draw(in: r, from: .zero, operation: .sourceOver, fraction: 1)
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Spatial Bridge/snapshots", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(paneName ?? "window").png"))
        }
    }
}

extension WindowSnapshot {
    static func sceneViews(in v: NSView) -> [SCNView] {
        (v as? SCNView).map { [$0] } ?? v.subviews.flatMap { sceneViews(in: $0) }
    }

    @MainActor static func captureAlign() {
        let uids = AppController.shared.outputCandidates.map(\.uid)
        let phases: [OutputAligner.Phase] = [.measuring, .failed("The microphone didn't hear any output. Turn the volume up a little, move the speakers or headphones closer to MacBook Pro Microphone, and try again."),
                                             .done(.init(unheard: [], remainingMS: 0.4)), .done(.init(unheard: Array(uids.prefix(1)), remainingMS: 21))]
        captureOffscreen("align", width: 640, VStack(alignment: .leading, spacing: 14) {
            SyncTimeline(aligner: AppController.shared.aligner, showAlign: true)
            ForEach(phases.indices, id: \.self) { AlignSection(aligner: OutputAligner(phase: phases[$0])) }
            ForEach(uids.prefix(1), id: \.self) { OutputCard(uid: $0) }
        }.padding(14))
    }

    /// Renders a view off-screen (same controller) with a dark backdrop.
    static func captureOffscreen<V: View>(_ name: String, width: CGFloat?, _ view: V) {
        let root = view.environmentObject(AppController.shared)
            .frame(width: width)
            .background(Color(nsColor: NSColor(white: 0.15, alpha: 1)))
            .environment(\.colorScheme, .dark)
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame.size = host.fittingSize
        let win = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.appearance = NSAppearance(named: .darkAqua)
        win.contentView = host
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            host.frame.size = host.fittingSize
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Spatial Bridge/snapshots", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
            _ = win
        }
    }

    /// The 3D room rendered off-screen (design and position checks without music playing):
    /// `scene` = 9.1.6 with sound, add `-714`, `-tuned` (Apple tuning positions) or `-idle`.
    static func captureScene(_ name: String) {
        let labels = name.contains("714") ? EngineMeters.labels714 : EngineMeters.labels916
        let pattern: [Float] = [0.25, 0.2, 0.1, 0.05, 0, 0.02, 0, 0.01, 0.06, 0, 0.03, 0.04, 0, 0, 0.01, 0]
        let idle = name.contains("idle")
        let model = SpeakerSceneModel()
        model.apply(labels: labels, levels: idle ? [] : labels.indices.map { pattern[$0 % pattern.count] }, active: !idle,
                    tuned: name.contains("tuned"), animated: false)
        guard let img = model.render(size: CGSize(width: 1280, height: 720)), let tiff = img.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return }
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Spatial Bridge/snapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? png.write(to: dir.appendingPathComponent("\(name).png"))
    }

    /// The top-view map off-screen: `top` = 9.1.6 with sound on the stage, add `-714`, `-tuned`,
    /// `-idle` or `-compact` (the menu's small map).
    static func captureTop(_ name: String) {
        let labels = name.contains("714") ? EngineMeters.labels714 : EngineMeters.labels916
        let pattern: [Float] = [0.25, 0.2, 0.1, 0.05, 0, 0.02, 0, 0.01, 0.06, 0, 0.03, 0.04, 0, 0, 0.01, 0]
        let idle = name.contains("idle"), compact = name.contains("compact")
        let map = SpeakerMap(labels: idle ? [] : labels, levels: idle ? [] : labels.indices.map { pattern[$0 % pattern.count] },
                             active: !idle, tuned: name.contains("tuned"), stage: !compact)
        if compact { captureOffscreen(name, width: 172, map.frame(width: 132, height: 144).padding(20)) }
        else { captureOffscreen(name, width: 640, map.frame(height: 360)) }
    }

    static func captureMenu() { captureOffscreen("menu", width: nil, MenuBarView()) }
    /// The Dynamic EQ strip + curve with a representative live state (layout check without music playing).
    static func captureDynamic() {
        var st = DynamicEQ.State()
        st.gains = [2.2, 3.4, 2.7, 1.7, 0.6, 1.0, 0.2, -3.1, -1.2, -3.9]
        st.levelDB = -30; st.loudness = 0.5; st.active = true
        let eq = EQSettings.dynamic.withDynamicGains(st.gains, autoHeadroom: false)
        let spectrum: [Float] = [-34, -30, -29, -31, -33, -36, -39, -44, -50, -58]
        let view = VStack(spacing: 12) {
            DynamicEQStrip(state: st, running: true)
            EQCurveEditor(eq: .constant(eq), selected: .constant(nil), spectrum: spectrum).frame(height: 250)
            DynamicEQStrip(state: nil, running: false)
        }.padding(20)
        captureOffscreen("dynamic", width: 760, view)
    }

    static func captureSound() { captureOffscreen("sound", width: 620, Card(title: "Sound", symbol: "move.3d") { SoundControls() }.padding(20)) }
}

/// Captures SwiftUI's openWindow so AppKit code can reopen the main window.
private struct WindowActionCapture: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.onAppear { WindowOpener.openAction = { openWindow(id: "main") } }
    }
}
