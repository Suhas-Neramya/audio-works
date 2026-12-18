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
    /// Isolated channel (highlighted; the other speakers dim).
    var solo: Int? = nil
    /// Click on a speaker (its index) or on empty space (nil).
    var onSelect: ((Int?) -> Void)? = nil

    func makeCoordinator() -> SpeakerSceneModel { SpeakerSceneModel() }

    func makeNSView(context: Context) -> SCNView {
        let model = context.coordinator
        let v = SpeakerSCNView(frame: .zero)
        v.model = model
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
        model.apply(labels: labels, levels: levels, active: active, solo: solo, animated: false)
        return v
    }

    func updateNSView(_ v: SCNView, context: Context) {
        (v as? SpeakerSCNView)?.onSelect = onSelect
        context.coordinator.apply(labels: labels, levels: levels, active: active, solo: solo, animated: true)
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
/// updates animate driver glow, beams and ripples.
final class SpeakerSceneModel {
    static let target = SCNVector3(0, -0.05, -0.2)
    static let home = SCNVector3(2.0, 2.85, 6.1)
    static let stageColor = NSColor(srgbRed: 0.075, green: 0.078, blue: 0.086, alpha: 1)

    // Room geometry (scene units ≈ metres). Ear level is y = 0; front is −z.
    static let earRadius: CGFloat = 1.75
    static let heightRadius: CGFloat = 1.2
    static let heightY: CGFloat = 1.05
    static let floorY: CGFloat = -0.8

    let scene = SCNScene()
    let cameraNode = SCNNode()
    private let room = SCNNode()
    private let speakerRoot = SCNNode()
    private var speakers: [Speaker] = []
    private var layoutKey: String?
    private var cupRims: [SCNMaterial] = []

    private final class Speaker {
        let index: Int
        var root: SCNNode!
        var labelNode: SCNNode!
        var labelSolo: NSImage!
        let driver: SCNMaterial
        let surround: SCNMaterial
        let beam: SCNNode
        let waves: SCNNode
        let label: SCNMaterial
        let labelOn: NSImage
        let labelOff: NSImage
        var lit = false
        var labelState = 0   // 0 off, 1 lit, 2 solo
        init(index: Int, driver: SCNMaterial, surround: SCNMaterial, beam: SCNNode, waves: SCNNode,
             label: SCNMaterial, labelOn: NSImage, labelOff: NSImage) {
            self.index = index; self.driver = driver; self.surround = surround; self.beam = beam
            self.waves = waves; self.label = label; self.labelOn = labelOn; self.labelOff = labelOff
        }
    }

    private var accent: NSColor { NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? .systemBlue }

    init() {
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

        addLight(.ambient, intensity: 300, euler: nil)
        addLight(.directional, intensity: 620, euler: SCNVector3(-0.95, 0.5, 0))          // key, above-front-right
        addLight(.directional, intensity: 240, euler: SCNVector3(-0.35, .pi + 0.4, 0))    // rim, from behind the room

        scene.rootNode.addChildNode(room)
        scene.rootNode.addChildNode(speakerRoot)
        buildRoom()
        buildListener()
    }

    private func addLight(_ type: SCNLight.LightType, intensity: CGFloat, euler: SCNVector3?) {
        let n = SCNNode()
        n.light = SCNLight()
        n.light!.type = type
        n.light!.intensity = intensity
        if let euler { n.eulerAngles = euler }
        scene.rootNode.addChildNode(n)
    }

    // MARK: Updates

    func apply(labels: [String], levels: [Float], active: Bool, solo: Int? = nil, animated: Bool) {
        let shown = labels.isEmpty ? Self.defaultLayout : labels
        let key = shown.joined(separator: ",")
        if key != layoutKey {
            layoutKey = key
            buildSpeakers(shown)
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
            s.driver.emission.intensity = 0.06 + 2.2 * t
            s.surround.emission.intensity = 0.9 * t
            s.beam.opacity = 0.3 * t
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
        for m in cupRims { m.emission.intensity = anyLit ? 1.2 : 0.1 }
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

    static func point(_ label: String, wides: Bool = true) -> SCNVector3? {
        if label == "LFE" { return SCNVector3(-0.48, floorY + 0.15, -earRadius * 1.12) }
        if label == "LFE2" { return SCNVector3(0.48, floorY + 0.15, -earRadius * 1.12) }
        guard let p = SpeakerMap.position(label, wides: wides) else { return nil }
        let a = CGFloat(p.az * .pi / 180)
        if p.el >= 80 { return SCNVector3(0, heightY + 0.1, 0) }
        if p.el > 0 {
            let r = p.el >= 55 ? heightRadius * 0.8 : heightRadius
            return SCNVector3(r * sin(a), heightY, -r * cos(a))
        }
        return SCNVector3(earRadius * sin(a), 0, -earRadius * cos(a))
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

        // Ear-level and height rings as thin tubes (crisper than 1-px lines).
        room.addChildNode(ring(radius: Self.earRadius, y: 0, alpha: 0.16))
        room.addChildNode(ring(radius: Self.heightRadius, y: Self.heightY, alpha: 0.11))
        room.addChildNode(ring(radius: Self.heightRadius * 0.8, y: Self.heightY, alpha: 0.05))
    }

    private func buildListener() {
        let skin = SCNMaterial()
        skin.lightingModel = .physicallyBased
        skin.diffuse.contents = NSColor(white: 0.6, alpha: 1)
        skin.roughness.contents = 0.55
        skin.metalness.contents = 0.0

        let head = SCNNode(geometry: SCNSphere(radius: 0.125))
        head.geometry?.materials = [skin]
        head.scale = SCNVector3(0.9, 1.08, 1.0)
        room.addChildNode(head)

        let neck = SCNNode(geometry: SCNCone(topRadius: 0.045, bottomRadius: 0.06, height: 0.1))
        neck.geometry?.materials = [skin]
        neck.position = SCNVector3(0, -0.15, 0.01)
        room.addChildNode(neck)

        // Headphones: dark band over the head, cups with an accent rim that lights while audio plays.
        let dark = SCNMaterial()
        dark.lightingModel = .physicallyBased
        dark.diffuse.contents = NSColor(white: 0.1, alpha: 1)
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
        rim.emission.contents = accent
        rim.emission.intensity = 0.1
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

        room.addChildNode(shadow(at: SCNVector3(0, Self.floorY + 0.002, 0.02), size: 0.7, alpha: 0.45))
    }

    // MARK: Speakers

    private func buildSpeakers(_ labels: [String]) {
        speakerRoot.childNodes.forEach { $0.removeFromParentNode() }
        speakers.removeAll()
        let accent = self.accent

        let cabinet = SCNMaterial()
        cabinet.lightingModel = .physicallyBased
        cabinet.diffuse.contents = NSColor(white: 0.16, alpha: 1)
        cabinet.roughness.contents = 0.75
        cabinet.metalness.contents = 0.1
        let metal = SCNMaterial()
        metal.lightingModel = .physicallyBased
        metal.diffuse.contents = NSColor(white: 0.22, alpha: 1)
        metal.roughness.contents = 0.7
        metal.metalness.contents = 0.4
        let guide = SCNMaterial()
        guide.lightingModel = .constant
        guide.diffuse.contents = NSColor.white.withAlphaComponent(0.12)
        guide.writesToDepthBuffer = false

        let wides = labels.contains("Lw") || labels.contains("Rw")
        for (i, label) in labels.enumerated() {
            guard let p = Self.point(label, wides: wides) else { continue }
            let isSub = label.hasPrefix("LFE")
            let isHeight = !isSub && p.y > 0.01
            let w: CGFloat = isSub ? 0.3 : (isHeight ? 0.17 : 0.19)
            let h: CGFloat = isSub ? 0.28 : (isHeight ? 0.17 : 0.27)
            let d: CGFloat = isSub ? 0.3 : 0.15

            let node = SCNNode()
            node.name = "spk:\(i)"
            node.position = p
            speakerRoot.addChildNode(node)
            node.look(at: isSub ? SCNVector3(0, p.y, 0) : SCNVector3(0, -0.02, 0))

            let box = SCNBox(width: w, height: h, length: d, chamferRadius: min(w, h) * 0.12)
            box.materials = [cabinet]
            node.addChildNode(SCNNode(geometry: box))

            // Front baffle: woofer (lit cone + surround ring), tweeter on taller cabinets.
            let front = -d / 2 - 0.002
            let wr = w * 0.34
            let wy: CGFloat = (isSub || isHeight) ? 0 : -h * 0.14
            let driver = SCNMaterial()
            driver.lightingModel = .constant
            driver.diffuse.contents = NSColor(white: 0.05, alpha: 1)
            driver.emission.contents = accent
            driver.emission.intensity = 0.06
            let cone = SCNNode(geometry: SCNCylinder(radius: wr * 0.82, height: 0.006))
            cone.geometry?.materials = [driver]
            cone.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
            cone.position = SCNVector3(0, wy, front)
            node.addChildNode(cone)
            let surround = SCNMaterial()
            surround.lightingModel = .physicallyBased
            surround.diffuse.contents = NSColor(white: 0.08, alpha: 1)
            surround.roughness.contents = 0.6
            surround.emission.contents = accent
            surround.emission.intensity = 0
            let ringNode = SCNNode(geometry: SCNTorus(ringRadius: wr * 0.9, pipeRadius: wr * 0.12))
            ringNode.geometry?.materials = [surround]
            ringNode.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
            ringNode.position = SCNVector3(0, wy, front)
            node.addChildNode(ringNode)
            if !isSub && !isHeight {
                let tweeter = SCNNode(geometry: SCNSphere(radius: w * 0.11))
                tweeter.geometry?.materials = [driver]
                tweeter.scale = SCNVector3(1, 1, 0.45)
                tweeter.position = SCNVector3(0, h * 0.27, front)
                node.addChildNode(tweeter)
            }

            // Ripples leaving the driver toward the listener.
            let waves = SCNNode()
            waves.position = SCNVector3(0, wy, front)
            waves.opacity = 0
            waves.isPaused = true
            node.addChildNode(waves)
            let waveMat = SCNMaterial()
            waveMat.lightingModel = .constant
            waveMat.diffuse.contents = NSColor.black
            waveMat.emission.contents = accent
            waveMat.emission.intensity = 1.6
            waveMat.writesToDepthBuffer = false
            waveMat.blendMode = .add
            for k in 0..<3 {
                let r = SCNNode(geometry: SCNTorus(ringRadius: wr, pipeRadius: 0.0028))
                r.geometry?.materials = [waveMat]
                r.eulerAngles = SCNVector3(CGFloat.pi / 2, 0, 0)
                r.opacity = 0
                waves.addChildNode(r)
                let period = 1.5
                let grow = SCNAction.group([
                    SCNAction.scale(to: 2.3, duration: period),
                    SCNAction.move(to: SCNVector3(0, 0, -0.3), duration: period),
                    SCNAction.sequence([SCNAction.fadeOpacity(to: 0.6, duration: period * 0.12),
                                        SCNAction.fadeOpacity(to: 0, duration: period * 0.88)]),
                ])
                grow.timingMode = .easeOut
                let reset = SCNAction.group([SCNAction.scale(to: 1, duration: 0), SCNAction.move(to: SCNVector3(0, 0, 0), duration: 0)])
                r.runAction(.sequence([.wait(duration: period / 3 * Double(k)), .repeatForever(.sequence([reset, grow]))]))
            }

            // Beam to the listener's head.
            let beamMat = SCNMaterial()
            beamMat.lightingModel = .constant
            beamMat.diffuse.contents = NSColor.black
            beamMat.emission.contents = accent
            beamMat.emission.intensity = 1.3
            beamMat.writesToDepthBuffer = false
            beamMat.blendMode = .add
            let beam = rod(from: node.convertPosition(SCNVector3(0, wy, front), to: speakerRoot),
                           to: isSub ? SCNVector3(0, -0.25, 0) : SCNVector3(0, 0, 0), radius: 0.0035, material: beamMat)
            beam.opacity = 0
            speakerRoot.addChildNode(beam)

            // Stand to the floor for ear-level speakers; a faint guide + floor ring under height speakers.
            if isHeight {
                speakerRoot.addChildNode(rod(from: SCNVector3(p.x, p.y - h / 2, p.z), to: SCNVector3(p.x, Self.floorY, p.z), radius: 0.0025, material: guide))
                speakerRoot.addChildNode(floorDot(at: SCNVector3(p.x, Self.floorY + 0.003, p.z)))
            } else if !isSub {
                speakerRoot.addChildNode(rod(from: SCNVector3(p.x, p.y - h / 2, p.z), to: SCNVector3(p.x, Self.floorY, p.z), radius: 0.011, material: metal))
                let base = SCNNode(geometry: SCNCylinder(radius: 0.085, height: 0.012))
                base.geometry?.materials = [metal]
                base.position = SCNVector3(p.x, Self.floorY + 0.006, p.z)
                speakerRoot.addChildNode(base)
                speakerRoot.addChildNode(shadow(at: SCNVector3(p.x, Self.floorY + 0.002, p.z), size: 0.42, alpha: 0.5))
            } else {
                speakerRoot.addChildNode(shadow(at: SCNVector3(p.x, Self.floorY + 0.002, p.z), size: 0.6, alpha: 0.6))
            }

            // Label pill above the speaker, always facing the camera and drawn on top.
            let on = Self.labelImage(label, lit: true, accent: accent)
            let off = Self.labelImage(label, lit: false, accent: accent)
            let ph: CGFloat = 0.085
            let plane = SCNPlane(width: ph * on.size.width / on.size.height, height: ph)
            let lm = SCNMaterial()
            lm.lightingModel = .constant
            lm.diffuse.contents = off
            lm.readsFromDepthBuffer = false
            lm.writesToDepthBuffer = false
            plane.materials = [lm]
            let labelNode = SCNNode(geometry: plane)
            labelNode.name = "lbl:\(i)"
            labelNode.position = SCNVector3(p.x, p.y + h / 2 + 0.11, p.z)
            labelNode.constraints = [SCNBillboardConstraint()]
            labelNode.renderingOrder = 100
            speakerRoot.addChildNode(labelNode)

            let spk = Speaker(index: i, driver: driver, surround: surround, beam: beam, waves: waves,
                              label: lm, labelOn: on, labelOff: off)
            spk.root = node
            spk.labelNode = labelNode
            spk.labelSolo = Self.labelImage("\(label)  SOLO", lit: true, accent: .systemYellow, darkText: true)
            speakers.append(spk)
        }
    }

    // MARK: Geometry helpers

    private func ring(radius: CGFloat, y: CGFloat, alpha: CGFloat) -> SCNNode {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = NSColor.white.withAlphaComponent(alpha)
        m.writesToDepthBuffer = false
        let t = SCNTorus(ringRadius: radius, pipeRadius: 0.0045)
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

    private func shadow(at p: SCNVector3, size: CGFloat, alpha: CGFloat) -> SCNNode {
        let plane = SCNPlane(width: size, height: size)
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = Self.blobImage
        m.transparency = alpha
        m.writesToDepthBuffer = false
        plane.materials = [m]
        let n = SCNNode(geometry: plane)
        n.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        n.position = p
        n.renderingOrder = -5
        return n
    }

    private func floorDot(at p: SCNVector3) -> SCNNode {
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = NSColor.white.withAlphaComponent(0.22)
        m.writesToDepthBuffer = false
        let t = SCNTorus(ringRadius: 0.05, pipeRadius: 0.003)
        t.materials = [m]
        let n = SCNNode(geometry: t)
        n.position = p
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
            let g = CGGradient(colorsSpace: cs, colors: [NSColor(white: 1, alpha: 0.07).cgColor, NSColor(white: 1, alpha: 0).cgColor] as CFArray, locations: [0, 1])!
            ctx.drawRadialGradient(g, startCenter: CGPoint(x: 256, y: 230), startRadius: 0, endCenter: CGPoint(x: 256, y: 230), endRadius: 340, options: [])
        }
    }

    /// Polar grid: rings every 0.5 m, spokes every 30°, a FRONT marker; all fading toward the edge.
    static func floorImage() -> NSImage {
        let px: CGFloat = 1024
        return image(CGSize(width: px, height: px)) { ctx in
            let c = CGPoint(x: px / 2, y: px / 2)
            let scale = px / 5.2                          // pixels per metre
            ctx.setLineCap(.round)
            for i in 1...5 {
                let r = CGFloat(i) * 0.5 * scale
                let a = 0.09 * (1 - CGFloat(i - 1) / 5.5)
                ctx.setStrokeColor(NSColor(white: 1, alpha: a).cgColor)
                ctx.setLineWidth(i == 4 ? 2.2 : 1.4)
                ctx.strokeEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            }
            for k in 0..<12 {
                let a = CGFloat(k) * .pi / 6
                let dir = CGPoint(x: sin(a), y: -cos(a))
                let steps = 24
                for s in 0..<steps {
                    let r0 = (0.35 + CGFloat(s) * 2.2 / CGFloat(steps)) * scale
                    let r1 = (0.35 + CGFloat(s + 1) * 2.2 / CGFloat(steps)) * scale
                    let alpha = (k % 3 == 0 ? 0.07 : 0.035) * (1 - CGFloat(s) / CGFloat(steps))
                    ctx.setStrokeColor(NSColor(white: 1, alpha: alpha).cgColor)
                    ctx.setLineWidth(1.2)
                    ctx.move(to: CGPoint(x: c.x + dir.x * r0, y: c.y + dir.y * r0))
                    ctx.addLine(to: CGPoint(x: c.x + dir.x * r1, y: c.y + dir.y * r1))
                    ctx.strokePath()
                }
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

    static let blobImage: NSImage = image(CGSize(width: 128, height: 128)) { ctx in
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let g = CGGradient(colorsSpace: cs, colors: [NSColor(white: 0, alpha: 0.9).cgColor, NSColor(white: 0, alpha: 0).cgColor] as CFArray, locations: [0, 1])!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: 64, y: 64), startRadius: 0, endCenter: CGPoint(x: 64, y: 64), endRadius: 64, options: [])
    }

    static func labelImage(_ text: String, lit: Bool, accent: NSColor, darkText: Bool = false) -> NSImage {
        let s = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 30, weight: .semibold),
            .foregroundColor: darkText ? NSColor(white: 0.08, alpha: 1) : (lit ? NSColor.white : NSColor(white: 1, alpha: 0.62)),
        ])
        let ts = s.size()
        let size = CGSize(width: ceil(ts.width) + 30, height: 46)
        return image(size) { ctx in
            let rect = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
            let path = CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(lit ? accent.withAlphaComponent(0.9).cgColor : NSColor(white: 0.1, alpha: 0.72).cgColor)
            ctx.fillPath()
            if !lit {
                ctx.addPath(path)
                ctx.setStrokeColor(NSColor(white: 1, alpha: 0.12).cgColor)
                ctx.setLineWidth(1.5)
                ctx.strokePath()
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
        return r.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }
}
