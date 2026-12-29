import AppKit
import SceneKit
import SwiftUI

/// Interactive 3D view of the virtual speaker room, shown on a dark stage. The listener sits in the
/// middle facing the front; ear-level speakers stand on a ring around them, height speakers float
/// on a smaller ring above, the subwoofer sits on the floor. Each speaker's driver glows with its
/// channel's level and sends ripples toward the listener while it plays.
/// Drag to orbit, pinch to zoom, double-click to reset. The scroll wheel still scrolls the page.
struct SpeakerScene3D: NSViewRepresentable {
    let labels: [String]
    let levels: [Float]
    let active: Bool
    /// The Apple headphone tuning is active: show its speaker positions.
    var tuned = false
    /// Apple's stereo spatializer is playing: show the positions of its 5.1 speakers.
    var appleStereo = false
    /// Isolated channel (highlighted; the other speakers dim).
    var solo: Int? = nil
    /// Click on a speaker (its index) or on empty space (nil).
    var onSelect: ((Int?) -> Void)? = nil

    func makeCoordinator() -> SpeakerSceneModel { SpeakerSceneModel() }

    func makeNSView(context: Context) -> SCNView {
        let model = context.coordinator
        let v = SpeakerSCNView(frame: .zero)
        v.model = model
        v.delegate = model
        v.scene = model.scene
        v.pointOfView = model.cameraNode
        v.backgroundColor = SpeakerSceneModel.stageColor
        v.antialiasingMode = .multisampling4X
        v.preferredFramesPerSecond = 60
        v.rendersContinuously = false
        v.allowsCameraControl = true
        let cc = v.defaultCameraController
        cc.interactionMode = .orbitTurntable
        cc.target = SpeakerSceneModel.target
        cc.minimumVerticalAngle = -5
        cc.maximumVerticalAngle = 80
        cc.inertiaEnabled = true
        v.onSelect = onSelect
        model.apply(labels: labels, levels: levels, active: active, tuned: tuned, appleStereo: appleStereo, solo: solo, animated: false)
        return v
    }

    func updateNSView(_ v: SCNView, context: Context) {
        (v as? SpeakerSCNView)?.onSelect = onSelect
        context.coordinator.apply(labels: labels, levels: levels, active: active, tuned: tuned, appleStereo: appleStereo, solo: solo, animated: true)
    }
}

/// SCNView that leaves the scroll wheel to the page, resets the camera on double-click and reports
/// single clicks (not drags) on a speaker.
final class SpeakerSCNView: SCNView {
    weak var model: SpeakerSceneModel?
    var onSelect: ((Int?) -> Void)?
    private var downAt: NSPoint?

    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { downAt = nil; model?.resetCamera(in: self); return }
        downAt = convert(event.locationInWindow, from: nil)
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        guard let start = downAt, event.clickCount <= 1, let onSelect else { return }
        downAt = nil
        let p = convert(event.locationInWindow, from: nil)
        guard hypot(p.x - start.x, p.y - start.y) < 4 else { return }   // a drag (orbit), not a click
        onSelect(model?.speakerIndex(at: p, in: self))
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onSelect != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

/// Owns the SceneKit scene. Speakers are rebuilt only when the channel layout changes; level
/// updates animate the rings' glow and their ripples.
final class SpeakerSceneModel: NSObject, SCNSceneRendererDelegate {
    // Seen from 24° to the right and 34° up: from there no two speaker labels cover each other
    // in the 7.1.4 and 9.1.6 layouts, with or without the Apple tuning positions.
    static let target = SCNVector3(0, 0.2, -0.05)
    static let home = SCNVector3(2.29, 4.0, 5.1)
    static let stageColor = NSColor(srgbRed: 0.016, green: 0.02, blue: 0.03, alpha: 1)
    /// The light the sound sources are drawn in, and the deeper blue behind lit labels.
    static let glow = NSColor(srgbRed: 0.40, green: 0.74, blue: 1.0, alpha: 1)
    static let glowDeep = NSColor(srgbRed: 0.10, green: 0.44, blue: 0.95, alpha: 1)

    // Room geometry (scene units ≈ metres). Ear level is y = 0; front is −z. Speakers sit on a
    // dome around the listener's head (an ellipsoid: `earRadius` wide, `domeHeight` tall), each at
    // its true azimuth and elevation as seen from the head.
    static let earRadius: CGFloat = 1.75
    static let domeHeight: CGFloat = 1.44
    static let floorY: CGFloat = -0.8

    let scene = SCNScene()
    let cameraNode = SCNNode()
    private let room = SCNNode()
    private let speakerRoot = SCNNode()
    private var speakers: [Speaker] = []
    private var layoutKey: String?
    private var cupRims: [SCNMaterial] = []
    /// Label pills, resized on the render thread so they keep one on-screen size at any distance.
    private var labelNodes: [SCNNode] = []
    private let labelLock = NSLock()

    private final class Speaker {
        let index: Int
        var root: SCNNode!
        var labelNode: SCNNode!
        var labelSolo: NSImage!
        let driver: SCNMaterial
        let surround: SCNMaterial
        let waves: SCNNode
        let label: SCNMaterial
        let labelOn: NSImage
        let labelOff: NSImage
        var lit = false
        var labelState = 0   // 0 off, 1 lit, 2 solo
        init(index: Int, driver: SCNMaterial, surround: SCNMaterial, waves: SCNNode,
             label: SCNMaterial, labelOn: NSImage, labelOff: NSImage) {
            self.index = index; self.driver = driver; self.surround = surround
            self.waves = waves; self.label = label; self.labelOn = labelOn; self.labelOff = labelOff
        }
    }

    private var floorGlow: SCNMaterial?

    override init() {
        super.init()
        scene.background.contents = Self.stageImage()

        let cam = SCNCamera()
        cam.fieldOfView = 30
        cam.zNear = 0.05
        cam.zFar = 60
        cam.wantsHDR = true
        cam.wantsExposureAdaptation = false
        cam.bloomIntensity = 0.9
        cam.bloomThreshold = 1.0
        cam.bloomBlurRadius = 10
        cam.vignettingIntensity = 0.35
        cam.vignettingPower = 0.6
        cameraNode.camera = cam
        cameraNode.position = Self.home
        cameraNode.look(at: Self.target)
        scene.rootNode.addChildNode(cameraNode)

        // The sound sources are light themselves; these only shape the listener: a dim key and a
        // blue rim from behind, so the head reads as a silhouette with a lit edge.
        addLight(.ambient, intensity: 160, euler: nil)
        addLight(.directional, intensity: 420, euler: SCNVector3(-0.95, 0.5, 0))
        addLight(.directional, intensity: 900, euler: SCNVector3(-0.35, .pi + 0.4, 0), color: Self.glow)

        scene.rootNode.addChildNode(room)
        scene.rootNode.addChildNode(speakerRoot)
        buildRoom()
        buildListener()
    }

    private func addLight(_ type: SCNLight.LightType, intensity: CGFloat, euler: SCNVector3?, color: NSColor = .white) {
        let n = SCNNode()
        n.light = SCNLight()
        n.light!.type = type
        n.light!.color = color
        n.light!.intensity = intensity
        if let euler { n.eulerAngles = euler }
        scene.rootNode.addChildNode(n)
    }

    // MARK: Updates

    func apply(labels: [String], levels: [Float], active: Bool, tuned: Bool = false, appleStereo: Bool = false, solo: Int? = nil, animated: Bool) {
        let shown = labels.isEmpty ? Self.defaultLayout : labels
        let key = shown.joined(separator: ",") + (tuned ? "|tuned" : "") + (appleStereo ? "|apple" : "")
        if key != layoutKey {
            layoutKey = key
            buildSpeakers(shown, tuned: tuned, appleStereo: appleStereo)
        }
        var anyLit = false
        SCNTransaction.begin()
        SCNTransaction.animationDuration = animated ? 0.12 : 0
        for s in speakers {
            let isSolo = solo == s.index
            let muted = solo != nil && !isSolo
            let t = active && !muted && !labels.isEmpty && s.index < levels.count ? CGFloat(SpeakerMap.amount(levels[s.index])) : 0
            s.root.opacity = muted ? 0.3 : 1
            s.labelNode.opacity = muted ? 0.4 : 1
            s.driver.emission.intensity = 0.42 + 2.6 * t
            s.surround.emission.intensity = 0.22 + 1.1 * t
            s.waves.opacity = min(1, 1.4 * t)
            s.waves.isPaused = t < 0.03
            let lit = t > 0.02
            anyLit = anyLit || lit
            s.lit = lit
            let state = isSolo ? 2 : (lit ? 1 : 0)
            if state != s.labelState {
                s.labelState = state
                let img: NSImage = state == 2 ? s.labelSolo : (state == 1 ? s.labelOn : s.labelOff)
                s.label.diffuse.contents = img
                if let plane = s.labelNode.geometry as? SCNPlane { plane.width = plane.height * img.size.width / img.size.height }
            }
        }
        for m in cupRims { m.emission.intensity = anyLit ? 1.6 : 0.35 }
        floorGlow?.emission.intensity = anyLit ? 0.75 : 0.3
        SCNTransaction.commit()
    }

    /// Index of the speaker under a view point (labels win, since they draw on top), or nil.
    func speakerIndex(at point: CGPoint, in view: SCNView) -> Int? {
        let hits = view.hitTest(point, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .ignoreHiddenNodes: true])
        func index(_ node: SCNNode) -> (Int, Bool)? {
            var n: SCNNode? = node
            while let cur = n {
                if let name = cur.name, name.hasPrefix("spk:"), let i = Int(name.dropFirst(4)) { return (i, false) }
                if let name = cur.name, name.hasPrefix("lbl:"), let i = Int(name.dropFirst(4)) { return (i, true) }
                n = cur.parent
            }
            return nil
        }
        let found = hits.compactMap { index($0.node) }
        if let label = found.first(where: { $0.1 }) { return label.0 }
        // Otherwise only if a speaker is the nearest thing under the pointer (not seen through the head).
        guard let first = hits.first else { return nil }
        return index(first.node)?.0
    }

    func resetCamera(in view: SCNView) {
        view.defaultCameraController.target = Self.target
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.5
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let pov = view.pointOfView ?? cameraNode
        pov.position = Self.home
        pov.look(at: Self.target)
        SCNTransaction.commit()
    }

    // MARK: Positions

    static let defaultLayout = ["L", "R", "C", "LFE", "Ls", "Rs", "Rls", "Rrs", "Lw", "Rw", "Vhl", "Vhr", "Ltm", "Rtm", "Ltr", "Rtr"]

    /// The point on the dome at a true azimuth / elevation (degrees) seen from the listener's head.
    static func domePoint(az: Double, el: Double) -> SCNVector3 {
        let e = CGFloat(min(max(el, -30), 90) * .pi / 180), a = CGFloat(az * .pi / 180)
        let ce = cos(e) / earRadius, se = sin(e) / domeHeight
        let t = 1 / sqrt(ce * ce + se * se)
        let r = t * cos(e)
        return SCNVector3(r * sin(a), t * sin(e), -r * cos(a))
    }

    /// Where a speaker is drawn: exactly the direction the engine renders it from. The subwoofer
    /// has no direction, so it sits on the floor in front.
    static func point(_ label: String, wides: Bool = true, tuned: Bool = false, appleStereo: Bool = false) -> SCNVector3? {
        if label == "LFE" { return SCNVector3(-0.48, floorY + 0.15, -earRadius * 1.12) }
        if label == "LFE2" { return SCNVector3(0.48, floorY + 0.15, -earRadius * 1.12) }
        guard let p = SpeakerMap.position(label, wides: wides, tuned: tuned, appleStereo: appleStereo) else { return nil }
        return domePoint(az: p.az, el: p.el)
    }

    // MARK: Label size

    func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
        guard let pov = renderer.pointOfView else { return }
        sizeLabels(from: pov.presentation.worldPosition)
    }

    /// Scales every label with its distance to the eye: far speakers stay as readable as near ones.
    func sizeLabels(from eye: SCNVector3) {
        labelLock.lock()
        let nodes = labelNodes
        labelLock.unlock()
        for n in nodes {
            let p = n.position
            let d = sqrt((p.x - eye.x) * (p.x - eye.x) + (p.y - eye.y) * (p.y - eye.y) + (p.z - eye.z) * (p.z - eye.z))
            let k = max(0.5, min(3, d / 5.4))
            n.scale = SCNVector3(k, k, k)
        }
    }

    // MARK: Room and listener

    private func buildRoom() {
        // Floor: polar grid texture that fades out toward the edge.
        let size: CGFloat = 5.2
        let floor = SCNPlane(width: size, height: size)
        let fm = SCNMaterial()
        fm.lightingModel = .constant
        fm.diffuse.contents = Self.floorImage()
        fm.diffuse.mipFilter = .linear
        fm.writesToDepthBuffer = false
        fm.isDoubleSided = true
        floor.materials = [fm]
        let floorNode = SCNNode(geometry: floor)
        floorNode.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        floorNode.position = SCNVector3(0, Self.floorY, 0)
        floorNode.renderingOrder = -10
        room.addChildNode(floorNode)

        // Ear-level ring as a thin tube (crisper than a 1-px line); the rings of the height
        // speakers are added with the speakers, at their real elevation.
        room.addChildNode(ring(radius: Self.earRadius, y: 0, alpha: 0.16))
    }

    private func buildListener() {
        let skin = SCNMaterial()
        skin.lightingModel = .physicallyBased
        skin.diffuse.contents = NSColor(white: 0.2, alpha: 1)
        skin.roughness.contents = 0.42
        skin.metalness.contents = 0.0

        let head = SCNNode(geometry: SCNSphere(radius: 0.125))
        head.geometry?.materials = [skin]
        head.scale = SCNVector3(0.9, 1.08, 1.0)
        room.addChildNode(head)

        // A nose, so the way the listener faces reads from any angle.
        let nose = SCNNode(geometry: SCNSphere(radius: 0.026))
        nose.geometry?.materials = [skin]
        nose.scale = SCNVector3(0.8, 1.1, 1.2)
        nose.position = SCNVector3(0, -0.012, -0.122)
        room.addChildNode(nose)

        let neck = SCNNode(geometry: SCNCone(topRadius: 0.045, bottomRadius: 0.06, height: 0.1))
        neck.geometry?.materials = [skin]
        neck.position = SCNVector3(0, -0.15, 0.01)
        room.addChildNode(neck)

        // Headphones: dark band over the head, cups with an accent rim that lights while audio plays.
        let dark = SCNMaterial()
        dark.lightingModel = .physicallyBased
        dark.diffuse.contents = NSColor(white: 0.06, alpha: 1)
        dark.roughness.contents = 0.35
        dark.metalness.contents = 0.3
        let arc: [SCNVector3] = stride(from: -92.0, through: 92.0, by: 11.5).map { d in
            let a = CGFloat(d * .pi / 180)
            return SCNVector3(0.143 * sin(a), 0.152 * cos(a), 0)
        }
        for (a, b) in zip(arc, arc.dropFirst()) {
            room.addChildNode(rod(from: a, to: b, radius: 0.011, material: dark))
        }
        let rim = SCNMaterial()
        rim.lightingModel = .constant
        rim.diffuse.contents = NSColor.black
        rim.emission.contents = Self.glow
        rim.emission.intensity = 0.35
        cupRims.append(rim)
        for side: CGFloat in [-1, 1] {
            let cup = SCNNode(geometry: SCNCylinder(radius: 0.062, height: 0.05))
            cup.geometry?.materials = [dark]
            cup.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2)
            cup.position = SCNVector3(side * 0.135, -0.012, 0)
            room.addChildNode(cup)
            let ring = SCNNode(geometry: SCNTorus(ringRadius: 0.058, pipeRadius: 0.006))
            ring.geometry?.materials = [rim]
            ring.eulerAngles = SCNVector3(0, 0, CGFloat.pi / 2)
            ring.position = SCNVector3(side * 0.162, -0.012, 0)
            room.addChildNode(ring)
        }

        // A pool of light on the floor under the listener; brighter while sound plays.
        let pool = SCNMaterial()
        pool.lightingModel = .constant
        pool.diffuse.contents = NSColor.black
        pool.emission.contents = Self.poolImage
        pool.emission.intensity = 0.3
        pool.blendMode = .add
        pool.writesToDepthBuffer = false
        pool.isDoubleSided = true
        floorGlow = pool
        let poolPlane = SCNPlane(width: 3.0, height: 3.0)
        poolPlane.materials = [pool]
        let poolNode = SCNNode(geometry: poolPlane)
        poolNode.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        poolNode.position = SCNVector3(0, Self.floorY + 0.004, 0)
        poolNode.renderingOrder = -6
        room.addChildNode(poolNode)
    }

    // MARK: Speakers

    /// Every sound source is a pair of glowing rings with a soft disc of light between them, turned
    /// toward the listener: a wide ring in front and a smaller one behind, like a shallow dish.
    /// The rings brighten with the channel's level and send ripples toward the listener.
    private func buildSpeakers(_ labels: [String], tuned: Bool, appleStereo: Bool) {
        speakerRoot.childNodes.forEach { $0.removeFromParentNode() }
        speakers.removeAll()
        var pills: [SCNNode] = []
        let glow = Self.glow

        let wides = labels.contains("Lw") || labels.contains("Rw")

        // One ring per elevation the height speakers use, at that elevation on the dome.
        let elevations = Set(labels.compactMap { l -> Int? in
            guard !l.hasPrefix("LFE"), let e = SpeakerMap.position(l, wides: wides, tuned: tuned, appleStereo: appleStereo)?.el, e > 0.5, e < 80 else { return nil }
            return Int(e.rounded())
        })
        for e in elevations {
            let q = Self.domePoint(az: 90, el: Double(e))
            speakerRoot.addChildNode(ring(radius: q.x, y: q.y, alpha: 0.1))
        }

        for (i, label) in labels.enumerated() {
            guard var p = Self.point(label, wides: wides, tuned: tuned, appleStereo: appleStereo) else { continue }
            let isSub = label.hasPrefix("LFE")
            let isHeight = !isSub && (SpeakerMap.position(label, wides: wides, tuned: tuned, appleStereo: appleStereo)?.el ?? 0) > 0.5
            let R: CGFloat = isSub ? 0.24 : (isHeight ? 0.15 : 0.17)
            if isSub { p.y = Self.floorY + 0.03 }   // the subwoofer's rings lie on the floor

            let node = SCNNode()
            node.name = "spk:\(i)"
            node.position = p
            speakerRoot.addChildNode(node)
            // The node's −z axis is the way the sound leaves: toward the head, or straight up for the sub.
            if isSub { node.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0) } else { node.look(at: SCNVector3(0, -0.02, 0)) }

            let rings = SCNMaterial()
            rings.lightingModel = .constant
            rings.diffuse.contents = NSColor.black
            rings.emission.contents = glow
            rings.emission.intensity = 0.42
            func torus(_ radius: CGFloat, pipe: CGFloat, z: CGFloat) {
                let t = SCNTorus(ringRadius: radius, pipeRadius: pipe)
                t.ringSegmentCount = 72
                t.pipeSegmentCount = 10
                t.materials = [rings]
                let n = SCNNode(geometry: t)
                n.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
                n.position = SCNVector3(0, 0, z)
                node.addChildNode(n)
            }
            torus(R, pipe: R * 0.05, z: 0)
            torus(R * 0.52, pipe: R * 0.036, z: R * 0.42)

            // Disc of light between the rings (also what a click lands on).
            let disc = SCNMaterial()
            disc.lightingModel = .constant
            disc.diffuse.contents = NSColor.black
            disc.emission.contents = Self.discImage
            disc.emission.intensity = 0.22
            disc.blendMode = .add
            disc.writesToDepthBuffer = false
            disc.isDoubleSided = true
            let plane = SCNPlane(width: R * 2.15, height: R * 2.15)
            plane.materials = [disc]
            let discNode = SCNNode(geometry: plane)
            discNode.position = SCNVector3(0, 0, R * 0.2)
            node.addChildNode(discNode)

            // Ripples leaving the source toward the listener.
            let waves = SCNNode()
            waves.opacity = 0
            waves.isPaused = true
            node.addChildNode(waves)
            let waveMat = SCNMaterial()
            waveMat.lightingModel = .constant
            waveMat.diffuse.contents = NSColor.black
            waveMat.emission.contents = glow
            waveMat.emission.intensity = 1.5
            waveMat.writesToDepthBuffer = false
            waveMat.blendMode = .add
            for k in 0..<3 {
                let wt = SCNTorus(ringRadius: R * 0.8, pipeRadius: 0.003)
                wt.ringSegmentCount = 60
                let r = SCNNode(geometry: wt)
                r.geometry?.materials = [waveMat]
                r.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
                r.opacity = 0
                waves.addChildNode(r)
                let period = 1.5
                let grow = SCNAction.group([
                    SCNAction.scale(to: 2.1, duration: period),
                    SCNAction.move(to: SCNVector3(0, 0, -0.34), duration: period),
                    SCNAction.sequence([SCNAction.fadeOpacity(to: 0.6, duration: period * 0.12),
                                        SCNAction.fadeOpacity(to: 0, duration: period * 0.88)]),
                ])
                grow.timingMode = .easeOut
                let reset = SCNAction.group([SCNAction.scale(to: 1, duration: 0), SCNAction.move(to: SCNVector3(0, 0, 0), duration: 0)])
                r.runAction(.sequence([.wait(duration: period / 3 * Double(k)), .repeatForever(.sequence([reset, grow]))]))
            }

            // Name above the source, always facing the camera and drawn on top: plain text, dim while
            // the channel is silent and white while it plays.
            let on = Self.labelImage(label, lit: true)
            let off = Self.labelImage(label, lit: false)
            let ph: CGFloat = 0.125
            let pill = SCNPlane(width: ph * on.size.width / on.size.height, height: ph)
            let lm = SCNMaterial()
            lm.lightingModel = .constant
            lm.diffuse.contents = off
            lm.readsFromDepthBuffer = false
            lm.writesToDepthBuffer = false
            pill.materials = [lm]
            let labelNode = SCNNode(geometry: pill)
            labelNode.name = "lbl:\(i)"
            labelNode.position = SCNVector3(p.x, p.y + (isSub ? 0.16 : R + 0.1), p.z)
            labelNode.constraints = [SCNBillboardConstraint()]
            labelNode.renderingOrder = 100
            speakerRoot.addChildNode(labelNode)
            pills.append(labelNode)

            let spk = Speaker(index: i, driver: rings, surround: disc, waves: waves,
                              label: lm, labelOn: on, labelOff: off)
            spk.root = node
            spk.labelNode = labelNode
            spk.labelSolo = Self.labelImage("\(label)  SOLO", lit: true, solo: true)
            speakers.append(spk)
        }
        labelLock.lock()
        labelNodes = pills
        labelLock.unlock()
    }

    // MARK: Geometry helpers

    private func ring(radius: CGFloat, y: CGFloat, alpha: CGFloat) -> SCNNode {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = Self.glow.withAlphaComponent(alpha)
        m.writesToDepthBuffer = false
        let t = SCNTorus(ringRadius: radius, pipeRadius: 0.004)
        t.ringSegmentCount = 160
        t.pipeSegmentCount = 8
        t.materials = [m]
        let n = SCNNode(geometry: t)
        n.position = SCNVector3(0, y, 0)
        return n
    }

    /// A cylinder between two points.
    private func rod(from a: SCNVector3, to b: SCNVector3, radius: CGFloat, material: SCNMaterial) -> SCNNode {
        let dx = b.x - a.x, dy = b.y - a.y, dz = b.z - a.z
        let len = sqrt(dx * dx + dy * dy + dz * dz)
        let c = SCNCylinder(radius: radius, height: len)
        c.radialSegmentCount = 12
        c.materials = [material]
        let n = SCNNode(geometry: c)
        n.position = SCNVector3((a.x + b.x) / 2, (a.y + b.y) / 2, (a.z + b.z) / 2)
        // Rotate the cylinder's +y axis onto (dx, dy, dz): axis = y × v, angle = acos(v.y).
        let v = SCNVector3(dx / len, dy / len, dz / len)
        let ax = v.z, az = -v.x
        let axisLen = sqrt(ax * ax + az * az)
        if axisLen > 1e-6 {
            n.rotation = SCNVector4(ax / axisLen, 0, az / axisLen, acos(max(-1, min(1, v.y))))
        } else if v.y < 0 {
            n.rotation = SCNVector4(1, 0, 0, CGFloat.pi)
        }
        return n
    }

    // MARK: Textures

    private static func image(_ size: CGSize, _ draw: (CGContext) -> Void) -> NSImage {
        let img = NSImage(size: size)
        img.lockFocusFlipped(true)
        if let ctx = NSGraphicsContext.current?.cgContext { draw(ctx) }
        img.unlockFocus()
        return img
    }

    /// Charcoal stage with a soft lift behind the listener.
    static func stageImage() -> NSImage {
        image(CGSize(width: 512, height: 512)) { ctx in
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            ctx.setFillColor(stageColor.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
            let g = CGGradient(colorsSpace: cs, colors: [NSColor(srgbRed: 0.16, green: 0.42, blue: 0.9, alpha: 0.13).cgColor,
                                                         NSColor(srgbRed: 0.16, green: 0.42, blue: 0.9, alpha: 0).cgColor] as CFArray, locations: [0, 1])!
            ctx.drawRadialGradient(g, startCenter: CGPoint(x: 256, y: 250), startRadius: 0, endCenter: CGPoint(x: 256, y: 250), endRadius: 330, options: [])
        }
    }

    /// Soft disc of the glow colour: brightest toward the rim, fading to nothing at the edge and
    /// thinning toward the middle.
    static let discImage: NSImage = image(CGSize(width: 256, height: 256)) { ctx in
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        let c = glow.usingColorSpace(.sRGB) ?? glow
        func tone(_ k: CGFloat) -> CGColor { NSColor(srgbRed: c.redComponent * k, green: c.greenComponent * k, blue: c.blueComponent * k, alpha: 1).cgColor }
        let g = CGGradient(colorsSpace: cs, colors: [tone(0.10), tone(0.22), tone(0.55), tone(0.0)] as CFArray, locations: [0, 0.5, 0.86, 1])!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: 128, y: 128), startRadius: 0, endCenter: CGPoint(x: 128, y: 128), endRadius: 126, options: [])
    }

    /// A few faint rings around the listener and a FRONT marker.
    static func floorImage() -> NSImage {
        let px: CGFloat = 1024
        return image(CGSize(width: px, height: px)) { ctx in
            let c = CGPoint(x: px / 2, y: px / 2)
            let scale = px / 5.2                          // pixels per metre
            ctx.setLineCap(.round)
            for (r, a) in [(0.6, 0.06), (1.2, 0.05), (Double(earRadius), 0.08), (2.3, 0.03)] {
                let rr = CGFloat(r) * scale
                ctx.setStrokeColor(glow.withAlphaComponent(CGFloat(a)).cgColor)
                ctx.setLineWidth(1.4)
                ctx.strokeEllipse(in: CGRect(x: c.x - rr, y: c.y - rr, width: 2 * rr, height: 2 * rr))
            }
            // FRONT chevron and word (texture top = −z = front).
            let fy = c.y - 2.25 * scale
            ctx.setStrokeColor(NSColor(white: 1, alpha: 0.35).cgColor)
            ctx.setLineWidth(3)
            ctx.move(to: CGPoint(x: c.x - 18, y: fy + 14)); ctx.addLine(to: CGPoint(x: c.x, y: fy - 4)); ctx.addLine(to: CGPoint(x: c.x + 18, y: fy + 14))
            ctx.strokePath()
            let text = NSAttributedString(string: "FRONT", attributes: [
                .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: NSColor(white: 1, alpha: 0.3),
                .kern: 4,
            ])
            let ts = text.size()
            text.draw(at: CGPoint(x: c.x - ts.width / 2 + 2, y: fy + 18))
        }
    }

    /// Soft pool of light for the floor under the listener: brightest in the middle, gone at the edge.
    static let poolImage: NSImage = image(CGSize(width: 256, height: 256)) { ctx in
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        let c = glowDeep.usingColorSpace(.sRGB) ?? glowDeep
        func tone(_ k: CGFloat) -> CGColor { NSColor(srgbRed: c.redComponent * k, green: c.greenComponent * k, blue: c.blueComponent * k, alpha: 1).cgColor }
        let g = CGGradient(colorsSpace: cs, colors: [tone(0.5), tone(0.2), tone(0.0)] as CFArray, locations: [0, 0.45, 1])!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: 128, y: 128), startRadius: 0, endCenter: CGPoint(x: 128, y: 128), endRadius: 126, options: [])
    }

    /// A speaker's name as plain text with a soft dark halo (readable over the rings). `solo`: dark
    /// text on a yellow pill.
    static func labelImage(_ text: String, lit: Bool, solo: Bool = false) -> NSImage {
        let halo = NSShadow()
        halo.shadowColor = NSColor(white: 0, alpha: 0.9)
        halo.shadowBlurRadius = 7
        var attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 30, weight: lit ? .bold : .medium),
            .foregroundColor: solo ? NSColor(white: 0.08, alpha: 1) : (lit ? NSColor.white : NSColor(white: 1, alpha: 0.5)),
        ]
        if !solo { attrs[.shadow] = halo }
        let s = NSAttributedString(string: text, attributes: attrs)
        let ts = s.size()
        let size = CGSize(width: ceil(ts.width) + 30, height: 46)
        return image(size) { ctx in
            if solo {
                let rect = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil))
                ctx.setFillColor(NSColor.systemYellow.withAlphaComponent(0.95).cgColor)
                ctx.fillPath()
            }
            s.draw(at: CGPoint(x: (size.width - ts.width) / 2, y: (size.height - ts.height) / 2))
        }
    }
}

extension SpeakerSceneModel {
    /// Off-screen render (design checks): the live view is Metal-backed and doesn't show up in `cacheDisplay`.
    func render(size: CGSize) -> NSImage? {
        let r = SCNRenderer(device: MTLCreateSystemDefaultDevice(), options: nil)
        r.scene = scene
        r.pointOfView = cameraNode
        sizeLabels(from: cameraNode.worldPosition)
        return r.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}
