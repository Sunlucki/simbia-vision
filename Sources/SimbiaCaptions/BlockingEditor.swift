import AppKit
import SceneKit
import SimbiaCore
import SwiftUI

// MARK: - The scene

/// The 3D stage's scene as SceneKit draws it: one node per object of `BlockingScene`, kept in step with it, saved to the
/// ad's folder a moment after each change. The editor looks at it through its own free camera; the preview through the
/// scene's active camera.
@MainActor
final class BlockingController: ObservableObject {
    @Published var scene = BlockingScene()
    @Published var selected: String?
    let scn = SCNScene()
    /// The editor's own camera (the person turns it with the mouse).
    let editorCamera = SCNNode()
    /// The preview's view, for pictures taken from the active camera.
    weak var previewView: SCNView?

    /// Things only the editor shows: the grid, labels, camera bodies, the selection ring.
    static let helper = 1 << 1
    static let solid = 1 << 0

    private var nodes: [String: SCNNode] = [:]
    private var built: [String: String] = [:]
    private var root: URL?
    private var ad: String?
    private var saving: Task<Void, Never>?
    private let ring = SCNNode()

    init() {
        scn.background.contents = NSColor(white: 0.10, alpha: 1)
        let ambient = SCNNode(); ambient.light = SCNLight(); ambient.light?.type = .ambient; ambient.light?.intensity = 620
        let sun = SCNNode(); sun.light = SCNLight(); sun.light?.type = .directional; sun.light?.intensity = 780
        sun.eulerAngles = SCNVector3(-CGFloat.pi / 3, CGFloat.pi / 5, 0)
        scn.rootNode.addChildNode(ambient); scn.rootNode.addChildNode(sun)

        editorCamera.camera = SCNCamera()
        editorCamera.camera?.fieldOfView = 45; editorCamera.camera?.zNear = 0.05; editorCamera.camera?.zFar = 200
        editorCamera.position = SCNVector3(5.5, 4.2, 7.5)
        editorCamera.look(at: SCNVector3(0, 0.9, 0))
        scn.rootNode.addChildNode(editorCamera)

        let torus = SCNTorus(ringRadius: 0.5, pipeRadius: 0.018)
        torus.firstMaterial?.diffuse.contents = NSColor.white; torus.firstMaterial?.lightingModel = .constant
        ring.geometry = torus; ring.categoryBitMask = Self.helper; ring.isHidden = true
        scn.rootNode.addChildNode(ring)
    }

    // MARK: Files

    /// Opens the ad's scene (a first one — a camera and two people — when it has none).
    func open(root: URL, ad: String, female: String, male: String, camera: String) {
        guard self.root != root || self.ad != ad else { return }
        self.root = root; self.ad = ad
        scene = BlockingScene.load(root: root, ad: ad) ?? BlockingScene.starter(female: female, male: male, camera: camera)
        selected = nil
        rebuild()
    }

    private func changed() {
        rebuild()
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let root = self.root, let ad = self.ad else { return }
            try? self.scene.save(root: root, ad: ad)
        }
    }

    // MARK: Editing

    func add(_ kind: BlockingScene.Kind, named name: String, model: String? = nil) {
        // beside what is picked, else in the middle
        let near = scene.objects.first { $0.id == selected }
        let o = scene.add(kind, named: name, x: (near?.x ?? -0.8) + 0.8, z: kind == .camera ? 0 : (near?.z ?? 0), model: model)
        selected = o.id
        changed()
    }

    func update(_ id: String, _ change: (inout BlockingScene.Object) -> Void) {
        guard let i = scene.objects.firstIndex(where: { $0.id == id }) else { return }
        change(&scene.objects[i])
        changed()
    }

    func delete(_ id: String) {
        scene.objects.removeAll { $0.id == id }
        if scene.camera == id { scene.camera = scene.cameras.first?.id }
        if selected == id { selected = nil }
        changed()
    }

    func duplicate(_ id: String) {
        guard var copy = scene.objects.first(where: { $0.id == id }) else { return }
        copy.id = Project.newID("o"); copy.x += 0.6; copy.z += 0.4
        scene.objects.append(copy)
        selected = copy.id
        changed()
    }

    func select(_ id: String?) {
        selected = id
        placeRing()
    }

    func look(through id: String) {
        scene.camera = id
        changed()
    }

    var activeCameraNode: SCNNode? { scene.activeCamera.flatMap { nodes[$0.id] } }

    /// The object a node of the scene belongs to (nodes are named "o:<id>").
    func object(of node: SCNNode?) -> String? {
        var n = node
        while let current = n {
            if let name = current.name, name.hasPrefix("o:") { return String(name.dropFirst(2)) }
            n = current.parent
        }
        return nil
    }

    /// A picture from the active camera into the ad's folder; nil when there is none to take.
    func takeShot() -> URL? {
        guard let root, let ad, let camera = scene.activeCamera, let node = activeCameraNode else { return nil }
        // drawn again off screen at the ad's own size, not at the preview's
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scn
        renderer.pointOfView = node
        let image = renderer.snapshot(atTime: 0, with: CGSize(width: 1080, height: 1920), antialiasingMode: .multisampling4X)
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        let dir = BlockingScene.folder(root: root, ad: ad).appending(path: "shots", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = DateFormatter(); stamp.dateFormat = "yyyyMMdd-HHmmss"
        let safe = camera.name.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let url = dir.appending(path: "\(String(safe))-\(stamp.string(from: Date())).png")
        do { try png.write(to: url, options: .atomic); return url } catch { return nil }
    }

    /// The editor's own view of the scene as a picture (for checking the editor without the screen).
    func editorPicture(_ size: CGSize = CGSize(width: 1400, height: 900)) -> NSImage {
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scn
        renderer.pointOfView = editorCamera
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }

    // MARK: Nodes

    private func rebuild() {
        if scn.rootNode.childNode(withName: "floor", recursively: false) == nil || built["floor"] != "\(scene.floor)" {
            scn.rootNode.childNode(withName: "floor", recursively: false)?.removeFromParentNode()
            scn.rootNode.addChildNode(Self.floor(scene.floor))
            built["floor"] = "\(scene.floor)"
        }
        let live = Set(scene.objects.map(\.id))
        for (id, node) in nodes where !live.contains(id) { node.removeFromParentNode(); nodes[id] = nil; built[id] = nil }
        for o in scene.objects {
            let look = "\(o.kind.rawValue)|\(o.w)|\(o.h)|\(o.d)|\(o.color)|\(o.model ?? "")|\(o.skin ?? "")|\(o.hair ?? "")|\(o.name)|\(o.fov ?? 0)|\(scene.camera == o.id)"
            if built[o.id] != look {
                nodes[o.id]?.removeFromParentNode()
                let node = Self.make(o, active: scene.activeCamera?.id == o.id)
                node.name = "o:\(o.id)"
                scn.rootNode.addChildNode(node)
                nodes[o.id] = node; built[o.id] = look
            }
            guard let node = nodes[o.id] else { continue }
            node.position = SCNVector3(o.x, o.y, o.z)
            node.eulerAngles = SCNVector3(o.kind == .camera ? o.tilt * .pi / 180 : 0, -o.turn * .pi / 180, 0)
        }
        placeRing()
        previewView?.pointOfView = activeCameraNode
    }

    private func placeRing() {
        guard let o = scene.objects.first(where: { $0.id == selected }) else { ring.isHidden = true; return }
        ring.isHidden = false
        let radius = o.kind == .camera ? 0.35 : max(0.3, max(o.w, o.d) * 0.62)
        (ring.geometry as? SCNTorus)?.ringRadius = radius
        ring.position = SCNVector3(o.x, 0.012, o.z)
    }

    private static func colour(_ hex: String) -> NSColor {
        var v: UInt64 = 0
        Scanner(string: hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&v)
        return NSColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    private static func floor(_ side: Double) -> SCNNode {
        let node = SCNNode(); node.name = "floor"
        let plane = SCNPlane(width: side, height: side)
        plane.firstMaterial?.diffuse.contents = NSColor(white: 0.24, alpha: 1); plane.firstMaterial?.lightingModel = .lambert
        let ground = SCNNode(geometry: plane); ground.eulerAngles.x = -.pi / 2; ground.categoryBitMask = solid
        node.addChildNode(ground)
        // a line every metre, the middle ones brighter
        var points: [SCNVector3] = [], half = side / 2
        var bright: [SCNVector3] = []
        for k in stride(from: -half, through: half, by: 1) {
            let pair = [SCNVector3(k, 0.004, -half), SCNVector3(k, 0.004, half), SCNVector3(-half, 0.004, k), SCNVector3(half, 0.004, k)]
            if abs(k) < 0.001 { bright += pair } else { points += pair }
        }
        func lines(_ p: [SCNVector3], _ white: CGFloat) -> SCNNode {
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: p)],
                                elements: [SCNGeometryElement(indices: (0..<UInt32(p.count)).map { $0 }, primitiveType: .line)])
            g.firstMaterial?.diffuse.contents = NSColor(white: white, alpha: 1); g.firstMaterial?.lightingModel = .constant
            let n = SCNNode(geometry: g); n.categoryBitMask = helper
            return n
        }
        node.addChildNode(lines(points, 0.36)); node.addChildNode(lines(bright, 0.62))
        half = 0
        return node
    }

    private static func label(_ text: String, colour: NSColor, height: Double) -> SCNNode {
        let shape = SCNText(string: text, extrusionDepth: 0)
        shape.font = NSFont.systemFont(ofSize: 10, weight: .bold); shape.flatness = 0.2
        shape.firstMaterial?.diffuse.contents = colour; shape.firstMaterial?.lightingModel = .constant; shape.firstMaterial?.isDoubleSided = true
        let node = SCNNode(geometry: shape)
        let (lo, hi) = node.boundingBox
        node.pivot = SCNMatrix4MakeTranslation((lo.x + hi.x) / 2, lo.y, 0)
        node.scale = SCNVector3(0.016, 0.016, 0.016)
        let holder = SCNNode(); holder.addChildNode(node)
        holder.position = SCNVector3(0, height + 0.08, 0)
        holder.constraints = [SCNBillboardConstraint()]
        holder.categoryBitMask = helper; node.categoryBitMask = helper
        return holder
    }

    private static func make(_ o: BlockingScene.Object, active: Bool) -> SCNNode {
        let node = SCNNode()
        let tint = colour(o.color)
        func solidNode(_ g: SCNGeometry, y: Double) -> SCNNode {
            g.firstMaterial?.diffuse.contents = tint; g.firstMaterial?.lightingModel = .lambert
            let n = SCNNode(geometry: g); n.position.y = y; n.categoryBitMask = solid
            return n
        }
        switch o.kind {
        case .box, .wall:
            node.addChildNode(solidNode(SCNBox(width: o.w, height: o.h, length: o.d, chamferRadius: min(0.02, o.d / 4)), y: o.h / 2))
        case .cylinder:
            node.addChildNode(solidNode(SCNCylinder(radius: o.w / 2, height: o.h), y: o.h / 2))
        case .sphere:
            node.addChildNode(solidNode(SCNSphere(radius: o.w / 2), y: o.w / 2))
        case .person:
            if let body = person(model: o.model ?? "female", skin: o.skin ?? "light", hair: o.hair ?? "") {
                let (lo, hi) = body.boundingBox
                let tall = max(0.5, Double(hi.y - lo.y))
                body.scale = SCNVector3(o.h / tall, o.h / tall, o.h / tall)
                body.position.y = -Double(lo.y) * o.h / tall
                node.addChildNode(body)
            } else {                                              // the models are missing: a figure of simple shapes
                node.addChildNode(solidNode(SCNCapsule(capRadius: 0.2, height: o.h * 0.86), y: o.h * 0.43))
                node.addChildNode(solidNode(SCNSphere(radius: 0.12), y: o.h * 0.93))
            }
            // which way they face: a small arrow on the floor in front of them
            let arrow = SCNPyramid(width: 0.16, height: 0.2, length: 0.02)
            arrow.firstMaterial?.diffuse.contents = tint; arrow.firstMaterial?.lightingModel = .constant
            let a = SCNNode(geometry: arrow); a.eulerAngles.x = .pi / 2; a.position = SCNVector3(0, 0.01, 0.42); a.categoryBitMask = helper
            node.addChildNode(a)
            node.addChildNode(label(o.name, colour: tint, height: o.h))
        case .camera:
            let camera = SCNCamera()
            camera.fieldOfView = o.fov ?? 40; camera.zNear = 0.05; camera.zFar = 200
            camera.categoryBitMask = solid                         // it sees the scene, not the editor's helpers
            node.camera = camera
            let body = SCNBox(width: 0.22, height: 0.16, length: 0.3, chamferRadius: 0.02)
            body.firstMaterial?.diffuse.contents = active ? tint : NSColor(white: 0.55, alpha: 1); body.firstMaterial?.lightingModel = .lambert
            let b = SCNNode(geometry: body); b.position.z = 0.17; b.categoryBitMask = helper
            let lens = SCNCone(topRadius: 0.05, bottomRadius: 0.1, height: 0.14)
            lens.firstMaterial?.diffuse.contents = NSColor(white: 0.2, alpha: 1); lens.firstMaterial?.lightingModel = .lambert
            let l = SCNNode(geometry: lens); l.eulerAngles.x = .pi / 2; l.position.z = -0.03; l.categoryBitMask = helper
            node.addChildNode(b); node.addChildNode(l)
            node.addChildNode(label(o.name, colour: active ? tint : NSColor(white: 0.7, alpha: 1), height: 0.16))
        }
        return node
    }

    /// A low-poly person (Quaternius, CC0) from the app's resources, with a skin and a hairstyle, standing at ease (the
    /// model's own pose holds its arms straight out). "mannequin": one plain colour instead of the skin's picture.
    private static func person(model: String, skin: String, hair: String) -> SCNNode? {
        guard let folder = Bundle.main.resourceURL?.appending(path: "Models/people") else { return nil }
        let male = model == "male"
        let file = folder.appending(path: male ? "Superhero_Male_FullBody.gltf" : "Superhero_Female_FullBody.gltf")
        let skinFile = male ? (skin == "dark" ? "T_Superhero_Male_Dark.png" : "T_Superhero_Male_Ligh.png")
                            : (skin == "dark" ? "T_Superhero_Female_Dark_BaseColor.png" : "T_Superhero_Female_Light_BaseColor.png")
        guard let body = GLTF.load(file, picture: { name in name.contains("Superhero") ? folder.appending(path: skinFile) : nil }) else { return nil }
        // the model's own hair gives way to the chosen hairstyle (the brows stay)
        body.enumerateHierarchy { n, _ in
            if n.geometry?.firstMaterial?.name?.contains("Hair") == true, n.name?.contains("Eyebrow") != true { n.geometry = nil; n.skinner = nil }
        }
        if skin == "mannequin" {
            body.enumerateHierarchy { n, _ in
                guard let m = n.geometry?.firstMaterial, m.name?.contains("Superhero") == true else { return }
                m.diffuse.contents = NSColor(white: 0.78, alpha: 1)
            }
        }
        // hair follows the head: fixed to its bone, where the hairstyle's file has it
        if !hair.isEmpty, let style = GLTF.load(folder.appending(path: hair + ".gltf")) {
            if let head = body.childNode(withName: "Head", recursively: true) {
                style.transform = SCNMatrix4Invert(head.worldTransform)
                head.addChildNode(style)
            } else { body.addChildNode(style) }
        }
        // arms down: each upper arm turned from where it points towards the floor
        for side in ["l", "r"] {
            guard let upper = body.childNode(withName: "upperarm_\(side)", recursively: true),
                  let lower = body.childNode(withName: "lowerarm_\(side)", recursively: true) else { continue }
            let a = upper.worldPosition, b = lower.worldPosition
            let along = simd_normalize(simd_float3(Float(b.x - a.x), Float(b.y - a.y), Float(b.z - a.z)))
            let down = simd_float3(0, -1, 0)
            let axis = simd_cross(along, down)
            guard simd_length(axis) > 0.001 else { continue }
            let turn = simd_quatf(angle: 72 * .pi / 180, axis: simd_normalize(axis))
            upper.simdWorldOrientation = turn * upper.simdWorldOrientation
        }
        body.enumerateHierarchy { n, _ in n.categoryBitMask = solid }
        return body
    }

    static let hairstyles = ["Hair_Long", "Hair_Buns", "Hair_SimpleParted", "Hair_Buzzed", "Hair_BuzzedFemale", ""]
}

// MARK: - The editor's view

/// The scene seen freely: drag the empty floor to turn the view, scroll to come closer; click a thing to pick it, drag it
/// to move it over the floor.
private struct BlockingCanvas: NSViewRepresentable {
    @ObservedObject var controller: BlockingController

    func makeNSView(context: Context) -> EditorView {
        let view = EditorView(frame: .zero, options: nil)
        view.controller = controller
        view.scene = controller.scn
        view.pointOfView = controller.editorCamera
        view.allowsCameraControl = true
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.target = SCNVector3(0, 0.9, 0)
        view.defaultCameraController.maximumVerticalAngle = 88
        view.defaultCameraController.minimumVerticalAngle = 2
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = NSColor(white: 0.10, alpha: 1)
        return view
    }

    func updateNSView(_ view: EditorView, context: Context) {}

    final class EditorView: SCNView {
        weak var controller: BlockingController?
        private var dragging: (id: String, dx: Double, dz: Double)?
        private var moved = false

        override var acceptsFirstResponder: Bool { true }

        /// Where the pointer's ray meets the floor.
        private func floorPoint(_ event: NSEvent) -> (x: Double, z: Double)? {
            let p = convert(event.locationInWindow, from: nil)
            let near = unprojectPoint(SCNVector3(p.x, p.y, 0)), far = unprojectPoint(SCNVector3(p.x, p.y, 1))
            let dy = Double(far.y - near.y)
            guard abs(dy) > 1e-6 else { return nil }
            let t = -Double(near.y) / dy
            guard t > 0, t < 1 else { return nil }
            return (Double(near.x) + Double(far.x - near.x) * t, Double(near.z) + Double(far.z - near.z) * t)
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            let p = convert(event.locationInWindow, from: nil)
            let hits = hitTest(p, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue, .categoryBitMask: BlockingController.solid | BlockingController.helper])
            moved = false
            if let controller, let id = hits.lazy.compactMap({ controller.object(of: $0.node) }).first,
               let o = controller.scene.objects.first(where: { $0.id == id }) {
                controller.select(id)
                let at = floorPoint(event)
                dragging = (id, o.x - (at?.x ?? o.x), o.z - (at?.z ?? o.z))
                return
            }
            dragging = nil
            super.mouseDown(with: event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragging, let controller else { moved = true; super.mouseDragged(with: event); return }
            guard let at = floorPoint(event) else { return }
            let half = controller.scene.floor / 2
            // to the nearest 5 cm; ⌘ = free
            let step = event.modifierFlags.contains(.command) ? 0.001 : 0.05
            let x = min(half, max(-half, ((at.x + dragging.dx) / step).rounded() * step))
            let z = min(half, max(-half, ((at.z + dragging.dz) / step).rounded() * step))
            controller.update(dragging.id) { $0.x = x; $0.z = z }
        }

        override func mouseUp(with event: NSEvent) {
            if dragging == nil {
                super.mouseUp(with: event)
                if !moved { controller?.select(nil) }                  // a click on nothing lets go of the pick
            }
            dragging = nil
        }

        override func keyDown(with event: NSEvent) {
            guard let controller, let id = controller.selected else { super.keyDown(with: event); return }
            switch event.keyCode {
            case 51, 117: controller.delete(id)                        // delete, forward delete
            case 123: controller.update(id) { $0.turn -= 15 }           // ← →: turn
            case 124: controller.update(id) { $0.turn += 15 }
            default: super.keyDown(with: event)
            }
        }
    }
}

/// The scene through its active camera — what the shot will show.
private struct BlockingCameraView: NSViewRepresentable {
    @ObservedObject var controller: BlockingController

    func makeNSView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero, options: nil)
        view.scene = controller.scn
        view.allowsCameraControl = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = NSColor(white: 0.10, alpha: 1)
        view.pointOfView = controller.activeCameraNode
        controller.previewView = view
        return view
    }

    func updateNSView(_ view: SCNView, context: Context) {
        controller.previewView = view
        if view.pointOfView !== controller.activeCameraNode { view.pointOfView = controller.activeCameraNode }
    }
}

// MARK: - In the timeline's place

/// The 3D editor: what to add along the top, the scene in the middle, the picked thing's settings on the right.
struct BlockingEditor: View {
    @ObservedObject var job: Job
    @ObservedObject var controller: BlockingController

    var body: some View {
        VStack(spacing: 10) {
            toolbar
            HStack(spacing: 12) {
                BlockingCanvas(controller: controller)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
                    .overlay(alignment: .bottomLeading) {
                        Text(job.t("Тяни пустое место — крутить вид · колесо — ближе/дальше · клик — выбрать · тяни объект — двигать · ← → — повернуть · ⌫ — удалить",
                                   "Drag the empty floor to turn the view · scroll to zoom · click to pick · drag a thing to move it · ← → turn · ⌫ delete",
                                   "Glissez le sol vide pour tourner la vue · molette : zoom · clic : choisir · glissez un objet pour le déplacer · ← → tourner · ⌫ supprimer"))
                            .font(.system(size: 11)).foregroundStyle(Theme.muted).padding(8).allowsHitTesting(false)
                    }
                inspector.frame(width: 250)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Theme.cardTop, Theme.cardBottom], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Theme.cardStroke, lineWidth: 1))
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            add("cube", job.t("Куб", "Box", "Cube")) { controller.add(.box, named: job.t("Куб", "Box", "Cube")) }
            add("cylinder", job.t("Цилиндр", "Cylinder", "Cylindre")) { controller.add(.cylinder, named: job.t("Цилиндр", "Cylinder", "Cylindre")) }
            add("circle", job.t("Шар", "Sphere", "Sphère")) { controller.add(.sphere, named: job.t("Шар", "Sphere", "Sphère")) }
            add("rectangle.portrait", job.t("Стена", "Wall", "Mur")) { controller.add(.wall, named: job.t("Стена", "Wall", "Mur")) }
            Rectangle().fill(Theme.rowStroke).frame(width: 1, height: 22)
            add("figure.stand.dress", job.t("Женщина", "Woman", "Femme")) { controller.add(.person, named: job.t("Женщина", "Woman", "Femme"), model: "female") }
            add("figure.stand", job.t("Мужчина", "Man", "Homme")) { controller.add(.person, named: job.t("Мужчина", "Man", "Homme"), model: "male") }
            Rectangle().fill(Theme.rowStroke).frame(width: 1, height: 22)
            add("video", job.t("Камера", "Camera", "Caméra")) { controller.add(.camera, named: job.t("Камера", "Camera", "Caméra")) }
            Spacer(minLength: 0)
            ForEach(controller.scene.cameras) { camera in
                let on = controller.scene.activeCamera?.id == camera.id
                Button { controller.look(through: camera.id); controller.select(camera.id) } label: {
                    Label(camera.name, systemImage: on ? "video.fill" : "video").font(.system(size: 12, weight: .semibold)).lineLimit(1)
                        .padding(.horizontal, 10).frame(height: 30)
                        .foregroundStyle(on ? Color.black : Theme.text)
                        .background(on ? Color.white : Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(BouncyButtonStyle())
                .help(job.t("Предпросмотр смотрит через эту камеру", "The preview looks through this camera", "L’aperçu regarde par cette caméra"))
            }
        }
    }

    private func add(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 15, weight: .semibold))
                Text(title).font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(Theme.text).frame(width: 62, height: 44)
            .background(Theme.rowFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
        }
        .buttonStyle(BouncyButtonStyle())
        .help(job.t("Добавить: \(title)", "Add: \(title)", "Ajouter : \(title)"))
    }

    // MARK: The picked thing

    @ViewBuilder private var inspector: some View {
        if let o = controller.scene.objects.first(where: { $0.id == controller.selected }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    TextField("", text: Binding(get: { o.name }, set: { v in controller.update(o.id) { $0.name = v } }))
                        .textFieldStyle(.plain).font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 10).frame(height: 32)
                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    let half = controller.scene.floor / 2
                    row(job.t("Влево · вправо", "Left · right", "Gauche · droite"), o.x, -half...half, "%.2f м") { v in controller.update(o.id) { $0.x = v } }
                    row(job.t("Дальше · ближе", "Far · near", "Loin · près"), o.z, -half...half, "%.2f м") { v in controller.update(o.id) { $0.z = v } }
                    row(o.kind == .camera ? job.t("Высота камеры", "Camera height", "Hauteur de la caméra") : job.t("Над полом", "Above the floor", "Au-dessus du sol"),
                        o.y, 0...3.5, "%.2f м") { v in controller.update(o.id) { $0.y = v } }
                    row(job.t("Поворот", "Turn", "Rotation"), o.turn, -180...180, "%.0f°") { v in controller.update(o.id) { $0.turn = v.rounded() } }
                    switch o.kind {
                    case .camera:
                        row(job.t("Наклон", "Tilt", "Inclinaison"), o.tilt, -60...60, "%.0f°") { v in controller.update(o.id) { $0.tilt = v.rounded() } }
                        row(job.t("Угол обзора", "Field of view", "Champ de vision"), o.fov ?? 40, 12...90, "%.0f°") { v in controller.update(o.id) { $0.fov = v.rounded() } }
                        if controller.scene.activeCamera?.id != o.id {
                            Pill(job.t("Смотреть из этой камеры", "Look through this camera", "Regarder par cette caméra"), icon: "video.fill", primary: true) { controller.look(through: o.id) }
                        }
                    case .person:
                        row(job.t("Рост", "Height", "Taille"), o.h, 1.2...2.1, "%.2f м") { v in controller.update(o.id) { $0.h = (v * 100).rounded() / 100 } }
                        choice(job.t("Кто", "Who", "Qui"), [("female", job.t("Женщина", "Woman", "Femme")), ("male", job.t("Мужчина", "Man", "Homme"))], o.model ?? "female") { v in
                            controller.update(o.id) { $0.model = v }
                        }
                        choice(job.t("Кожа", "Skin", "Peau"), [("light", job.t("Светлая", "Light", "Claire")), ("dark", job.t("Тёмная", "Dark", "Foncée")),
                                                                 ("mannequin", job.t("Манекен", "Mannequin", "Mannequin"))], o.skin ?? "light") { v in
                            controller.update(o.id) { $0.skin = v }
                        }
                        choice(job.t("Причёска", "Hair", "Coiffure"), BlockingController.hairstyles.map { ($0, hairName($0)) }, o.hair ?? "") { v in
                            controller.update(o.id) { $0.hair = v }
                        }
                        swatches(o)
                    default:
                        row(job.t("Ширина", "Width", "Largeur"), o.w, 0.05...8, "%.2f м") { v in controller.update(o.id) { $0.w = v; if o.kind != .box && o.kind != .wall { $0.d = v } } }
                        if o.kind != .sphere { row(job.t("Высота", "Height", "Hauteur"), o.h, 0.05...4, "%.2f м") { v in controller.update(o.id) { $0.h = v } } }
                        if o.kind == .box || o.kind == .wall { row(job.t("Глубина", "Depth", "Profondeur"), o.d, 0.02...8, "%.2f м") { v in controller.update(o.id) { $0.d = v } } }
                        swatches(o)
                    }
                    HStack(spacing: 8) {
                        Pill(job.t("Копия", "Duplicate", "Dupliquer"), icon: "plus.square.on.square") { controller.duplicate(o.id) }
                        Pill(job.t("Удалить", "Delete", "Supprimer"), icon: "trash", destructive: true) { controller.delete(o.id) }
                    }
                    .padding(.top, 2)
                }
                .padding(12)
            }
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(job.t("В сцене", "In the scene", "Dans la scène")).font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.text)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(controller.scene.objects) { o in
                            Button { controller.select(o.id) } label: {
                                Label(o.name, systemImage: icon(o)).font(.system(size: 12.5)).foregroundStyle(Theme.text)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).frame(height: 28)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Text(job.t("Выбери объект в сцене или в списке — здесь появятся его настройки.", "Pick a thing in the scene or in the list — its settings show here.", "Choisissez un objet dans la scène ou la liste — ses réglages s’affichent ici."))
                    .font(.system(size: 11.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
        }
    }

    private func icon(_ o: BlockingScene.Object) -> String {
        switch o.kind {
        case .box: return "cube"
        case .cylinder: return "cylinder"
        case .sphere: return "circle"
        case .wall: return "rectangle.portrait"
        case .person: return o.model == "male" ? "figure.stand" : "figure.stand.dress"
        case .camera: return "video"
        }
    }

    private func hairName(_ file: String) -> String {
        switch file {
        case "Hair_Long": return job.t("Длинные", "Long", "Longs")
        case "Hair_Buns": return job.t("Пучки", "Buns", "Chignons")
        case "Hair_SimpleParted": return job.t("Пробор", "Parted", "Raie")
        case "Hair_Buzzed": return job.t("Ёжик", "Buzzed", "Ras")
        case "Hair_BuzzedFemale": return job.t("Короткие", "Short", "Courts")
        default: return job.t("Без волос", "None", "Aucune")
        }
    }

    private func row(_ title: String, _ value: Double, _ range: ClosedRange<Double>, _ format: String, set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(title).font(.system(size: 11.5)).foregroundStyle(Theme.muted)
                Spacer()
                Text(String(format: format, value)).font(.system(size: 11.5, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.text)
            }
            Slider(value: Binding(get: { min(range.upperBound, max(range.lowerBound, value)) }, set: set), in: range).controlSize(.small).tint(.white)
        }
    }

    private func choice(_ title: String, _ options: [(String, String)], _ value: String, set: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11.5)).foregroundStyle(Theme.muted)
            FlowRow(spacing: 5) {
                ForEach(options, id: \.0) { option in
                    let on = option.0 == value
                    Button { set(option.0) } label: {
                        Text(option.1).font(.system(size: 11.5, weight: .semibold)).padding(.horizontal, 9).frame(height: 26)
                            .foregroundStyle(on ? Color.black : Theme.text)
                            .background(on ? Color.white : Color.white.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func swatches(_ o: BlockingScene.Object) -> some View {
        let colours = BlockingScene.palette + ["#9AA3AD", "#C9CED4", "#5B6470", "#E8D9C3"]
        return VStack(alignment: .leading, spacing: 4) {
            Text(o.kind == .person ? job.t("Цвет подписи", "Label colour", "Couleur de l’étiquette") : job.t("Цвет", "Colour", "Couleur"))
                .font(.system(size: 11.5)).foregroundStyle(Theme.muted)
            HStack(spacing: 6) {
                ForEach(colours, id: \.self) { hex in
                    Button { controller.update(o.id) { $0.color = hex } } label: {
                        Circle().fill(Color(nsColor: NSColor(hexString: hex))).frame(width: 18, height: 18)
                            .overlay(Circle().stroke(Color.white, lineWidth: o.color == hex ? 2 : 0))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Buttons one after another, wrapping to the next line.
private struct FlowRow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 240
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            x += size.width + spacing; line = max(line, size.height)
        }
        return CGSize(width: width, height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for s in subviews {
            let size = s.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += line + spacing; line = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing; line = max(line, size.height)
        }
    }
}

private extension NSColor {
    convenience init(hexString: String) {
        var v: UInt64 = 0
        Scanner(string: hexString.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&v)
        self.init(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

// MARK: - In the preview

/// The preview while the 3D stage is open: the scene through its active camera, and the button that takes its picture.
struct BlockingPreview: View {
    @ObservedObject var job: Job
    @ObservedObject var controller: BlockingController

    var body: some View {
        ZStack {
            Color.black
            if controller.scene.activeCamera != nil {
                BlockingCameraView(controller: controller)
            } else {
                Text(job.t("Добавь камеру — здесь будет вид из неё", "Add a camera — its view shows here", "Ajoutez une caméra — sa vue s’affiche ici"))
                    .font(.system(size: 14)).foregroundStyle(Theme.muted)
            }
            VStack {
                if let camera = controller.scene.activeCamera {
                    Label(camera.name, systemImage: "video.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 14).frame(height: 34).glassBar(17).padding(.top, 12)
                }
                Spacer()
                if controller.scene.activeCamera != nil {
                    Button {
                        if let url = controller.takeShot() {
                            job.show(job.t("Снимок сохранён: \(url.lastPathComponent)", "Picture saved: \(url.lastPathComponent)", "Image enregistrée : \(url.lastPathComponent)"), isError: false)
                        }
                    } label: {
                        Label(job.t("Снимок из камеры", "Take a picture", "Prendre une image"), systemImage: "camera.fill")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                            .padding(.horizontal, 16).frame(height: 44).glassBar(22)
                    }
                    .buttonStyle(BouncyButtonStyle())
                    .help(job.t("Сохраняет кадр из этой камеры в папку ролика — для промптов сессий", "Saves this camera's frame into the ad's folder — for the sessions' prompts", "Enregistre l’image de cette caméra dans le dossier de la pub — pour les prompts des sessions"))
                    .padding(.bottom, 12)
                }
            }
        }
    }
}
