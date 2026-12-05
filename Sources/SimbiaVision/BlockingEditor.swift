import AppKit
import SceneKit
import SimbiaCore
import SwiftUI

// MARK: - The scene

/// The 3D stage as SceneKit draws it: the picked scene's things, the picked shot's camera at the playhead, the other
/// shots' cameras as marks — kept in step with the file and saved a moment after each change. The plan looks straight
/// down; the preview looks through the shot's camera.
@MainActor
final class BlockingController: ObservableObject {
    enum Pick: Equatable { case object(String), camera }

    @Published var file = BlockingScene()
    @Published var sceneID: String?
    @Published var shotID: String?
    @Published var picked: Pick?
    /// The playhead in the picked shot, seconds.
    @Published var time = 0.0
    @Published var playing = false
    /// The plan from above; off = the scene seen freely.
    @Published var plan = true
    /// Small pictures of the shots, by shot id.
    @Published var thumbs: [String: NSImage] = [:]

    let scn = SCNScene()
    /// The shot's camera: the preview's point of view.
    let cameraNode = SCNNode()
    let planCamera = SCNNode()
    let freeCamera = SCNNode()

    /// Things only the editor shows: the grid, labels, camera bodies, the pick's ring.
    static let helper = 1 << 1
    static let solid = 1 << 0

    private var nodes: [String: SCNNode] = [:]
    private var built: [String: String] = [:]
    private var marks: [String: SCNNode] = [:]
    private var root: URL?
    private var ad: String?
    private var saving: Task<Void, Never>?
    /// The scenes' file as last read or written here.
    private var stamp: Date?
    private var picturing: Task<Void, Never>?
    private var player: Task<Void, Never>?
    private let ring = SCNNode()
    private let rig = SCNNode()
    private let aimHandle = SCNNode()
    private let aimLine = SCNNode()
    /// The circle round the camera its point rides on, and the mark on the person it follows.
    private let pivot = SCNNode()
    private let followed = SCNNode()
    static let pivotRadius = 0.75
    private var wedgeLook = ""

    init() {
        scn.background.contents = NSColor(white: 0.10, alpha: 1)
        let ambient = SCNNode(); ambient.light = SCNLight(); ambient.light?.type = .ambient; ambient.light?.intensity = 650
        let sun = SCNNode(); sun.light = SCNLight(); sun.light?.type = .directional; sun.light?.intensity = 760
        sun.eulerAngles = SCNVector3(-CGFloat.pi / 3, CGFloat.pi / 5, 0)
        scn.rootNode.addChildNode(ambient); scn.rootNode.addChildNode(sun)

        cameraNode.camera = SCNCamera()
        cameraNode.camera?.zNear = 0.05; cameraNode.camera?.zFar = 200
        cameraNode.camera?.categoryBitMask = Self.solid                 // it sees the scene, not the editor's helpers
        scn.rootNode.addChildNode(cameraNode)

        planCamera.camera = SCNCamera()
        planCamera.camera?.usesOrthographicProjection = true
        planCamera.camera?.orthographicScale = 5
        planCamera.camera?.zNear = 0.1; planCamera.camera?.zFar = 200
        planCamera.position = SCNVector3(0, 40, 0)
        planCamera.eulerAngles = SCNVector3(-CGFloat.pi / 2, 0, 0)
        scn.rootNode.addChildNode(planCamera)

        freeCamera.camera = SCNCamera()
        freeCamera.camera?.fieldOfView = 45; freeCamera.camera?.zNear = 0.05; freeCamera.camera?.zFar = 200
        freeCamera.position = SCNVector3(5.5, 4.2, 7.5)
        freeCamera.look(at: SCNVector3(0, 0.9, 0))
        scn.rootNode.addChildNode(freeCamera)

        let torus = SCNTorus(ringRadius: 0.5, pipeRadius: 0.02)
        torus.firstMaterial?.diffuse.contents = NSColor.white; torus.firstMaterial?.lightingModel = .constant
        ring.geometry = torus; ring.categoryBitMask = Self.helper; ring.isHidden = true
        scn.rootNode.addChildNode(ring)

        // the shot's camera on the plan: its body, the wedge it sees, and the point it looks at
        rig.name = "c:rig"; rig.categoryBitMask = Self.helper
        let body = SCNBox(width: 0.26, height: 0.18, length: 0.34, chamferRadius: 0.03)
        body.firstMaterial?.diffuse.contents = Self.cameraColour; body.firstMaterial?.lightingModel = .constant
        let b = SCNNode(geometry: body); b.position.z = 0.12; b.categoryBitMask = Self.helper
        let lens = SCNCone(topRadius: 0.05, bottomRadius: 0.11, height: 0.14)
        lens.firstMaterial?.diffuse.contents = NSColor(white: 0.15, alpha: 1); lens.firstMaterial?.lightingModel = .constant
        let l = SCNNode(geometry: lens); l.eulerAngles.x = .pi / 2; l.position.z = -0.1; l.categoryBitMask = Self.helper
        rig.addChildNode(b); rig.addChildNode(l)
        scn.rootNode.addChildNode(rig)

        let dot = SCNSphere(radius: 0.13)
        dot.firstMaterial?.diffuse.contents = NSColor.white; dot.firstMaterial?.lightingModel = .constant
        aimHandle.geometry = dot; aimHandle.name = "aim"; aimHandle.categoryBitMask = Self.helper
        scn.rootNode.addChildNode(aimHandle)
        aimLine.categoryBitMask = Self.helper
        scn.rootNode.addChildNode(aimLine)

        let circle = SCNTorus(ringRadius: Self.pivotRadius, pipeRadius: 0.012)
        circle.firstMaterial?.diffuse.contents = Self.cameraColour.withAlphaComponent(0.8); circle.firstMaterial?.lightingModel = .constant
        pivot.geometry = circle; pivot.categoryBitMask = Self.helper
        scn.rootNode.addChildNode(pivot)
        let mark = SCNTorus(ringRadius: 0.2, pipeRadius: 0.03)
        mark.firstMaterial?.diffuse.contents = NSColor.white; mark.firstMaterial?.lightingModel = .constant
        followed.geometry = mark; followed.categoryBitMask = Self.helper; followed.isHidden = true
        let core = SCNSphere(radius: 0.07)
        core.firstMaterial?.diffuse.contents = NSColor.white; core.firstMaterial?.lightingModel = .constant
        let c = SCNNode(geometry: core); c.categoryBitMask = Self.helper
        followed.addChildNode(c)
        scn.rootNode.addChildNode(followed)
    }

    static let cameraColour = NSColor(red: 1, green: 0.71, blue: 0.18, alpha: 1)

    /// A camera's facing: tilted about its own side axis, then turned about the vertical.
    static func facing(_ key: BlockingScene.Key) -> simd_quatf {
        simd_quatf(angle: Float(-key.turn * .pi / 180), axis: simd_float3(0, 1, 0)) * simd_quatf(angle: Float(key.tilt * .pi / 180), axis: simd_float3(1, 0, 0))
    }

    // MARK: The picked scene and shot

    var scene: BlockingScene.Scene? { file.scenes.first { $0.id == sceneID } ?? file.scenes.first }
    var shot: BlockingScene.Shot? { scene.flatMap { s in s.shots.first { $0.id == shotID } ?? s.shots.first } }
    private var sceneIndex: Int? { scene.flatMap { s in file.scenes.firstIndex { $0.id == s.id } } }
    private var shotIndex: Int? { guard let i = sceneIndex, let h = shot else { return nil }; return file.scenes[i].shots.firstIndex { $0.id == h.id } }

    /// The shot's camera as it looks now (following its person, framed as asked).
    var view: BlockingScene.Key? { guard let scene, let shot else { return nil }; return BlockingScene.view(shot, in: scene, at: time) }

    // MARK: Files

    private var names = (scene: "S", shot: "Шот", female: "Женщина", male: "Мужчина")

    /// Where the shots drawn for the edit go.
    var animaticFolder: URL? {
        guard let root, let ad else { return nil }
        return BlockingScene.folder(root: root, ad: ad).appending(path: "animatic", directoryHint: .isDirectory)
    }

    /// Opens the ad's scenes (a first one — two people and a shot — when it has none).
    func open(root: URL, ad: String, scene: String, shot: String, female: String, male: String) {
        names = (scene, shot, female, male)
        guard self.root != root || self.ad != ad else { return }
        self.root = root; self.ad = ad
        file = BlockingScene.load(root: root, ad: ad) ?? BlockingScene.starter(scene: scene + "1", shot: shot + " 1", female: female, male: male)
        sceneID = file.scenes.first?.id; shotID = file.scenes.first?.shots.first?.id
        picked = nil; time = 0; thumbs = [:]
        stamp = onDisk
        fitPlan()
        rebuild()
    }

    private func changed() {
        rebuild()
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self, let root = self.root, let ad = self.ad else { return }
            try? self.file.save(root: root, ad: ad)
            self.stamp = self.onDisk
            self.saving = nil
        }
    }

    /// When the scenes' file was last written.
    private var onDisk: Date? {
        guard let root, let ad else { return nil }
        return (try? BlockingScene.folder(root: root, ad: ad).appending(path: "scene.json").resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    /// Looked at twice a second: a session changed the scenes' file (dressed someone, say) — it is read anew, what is
    /// picked stays picked. Not while a change of the person's own waits to be written.
    func checkFile() {
        guard saving == nil, let root, let ad, let now = onDisk, now != stamp else { return }
        stamp = now
        guard let loaded = BlockingScene.load(root: root, ad: ad), loaded != file else { return }
        file = loaded
        if !file.scenes.contains(where: { $0.id == sceneID }) { sceneID = file.scenes.first?.id; shotID = nil; picked = nil }
        if scene?.shots.contains(where: { $0.id == shotID }) != true { shotID = scene?.shots.first?.id }
        rebuild()
    }

    // MARK: Scenes and shots

    func pick(scene id: String) {
        guard id != scene?.id else { return }
        stop()
        sceneID = id; shotID = file.scenes.first { $0.id == id }?.shots.first?.id
        picked = nil; time = 0
        fitPlan()
        rebuild()
    }

    func pick(shot id: String) {
        stop()
        shotID = id; time = 0; picked = .camera
        rebuild()
    }

    func addScene() {
        let scene = BlockingScene.Scene(id: Project.newID("n"), name: "\(names.scene)\(file.scenes.count + 1)",
                                        shots: [BlockingScene.Shot(id: Project.newID("h"), name: "\(names.shot) 1", keys: [BlockingScene.Key(x: 0, y: 1.5, z: 4.5)])])
        file.scenes.append(scene)
        sceneID = scene.id; shotID = scene.shots.first?.id; picked = nil; time = 0
        changed()
    }

    func addShot() {
        guard let i = sceneIndex else { return }
        // from where the picked shot's camera stands, a step aside
        var key = view ?? BlockingScene.Key(x: 0, y: 1.5, z: 4.5)
        key.t = 0; key.x += 0.8
        let shot = BlockingScene.Shot(id: Project.newID("h"), name: "\(names.shot) \(file.scenes[i].shots.count + 1)", keys: [key])
        file.scenes[i].shots.append(shot)
        shotID = shot.id; time = 0; picked = .camera
        changed()
    }

    func deleteShot(_ id: String) {
        guard let i = sceneIndex, file.scenes[i].shots.count > 1 else { return }
        file.scenes[i].shots.removeAll { $0.id == id }
        if shotID == id { shotID = file.scenes[i].shots.first?.id; time = 0 }
        thumbs[id] = nil
        changed()
    }

    func deleteScene(_ id: String) {
        guard file.scenes.count > 1 else { return }
        file.scenes.removeAll { $0.id == id }
        if sceneID == id || scene == nil { sceneID = file.scenes.first?.id; shotID = file.scenes.first?.shots.first?.id; time = 0; picked = nil }
        changed()
    }

    func rename(scene id: String, _ name: String) {
        guard let i = file.scenes.firstIndex(where: { $0.id == id }) else { return }
        file.scenes[i].name = name; changed()
    }

    func updateShot(_ change: (inout BlockingScene.Shot) -> Void) {
        guard let i = sceneIndex, let k = shotIndex else { return }
        change(&file.scenes[i].shots[k])
        file.scenes[i].shots[k].keys.sort { $0.t < $1.t }
        changed()
    }

    // MARK: Things

    func add(_ kind: BlockingScene.Kind, named name: String, model: String? = nil) {
        guard let i = sceneIndex else { return }
        var near: BlockingScene.Object?
        if case .object(let id) = picked { near = file.scenes[i].objects.first { $0.id == id } }
        let o = BlockingScene.object(kind, named: name, in: file.scenes[i], x: (near?.x ?? -0.8) + 0.8, z: near?.z ?? 0, model: model)
        file.scenes[i].objects.append(o)
        picked = .object(o.id)
        changed()
    }

    func update(_ id: String, _ change: (inout BlockingScene.Object) -> Void) {
        guard let i = sceneIndex, let k = file.scenes[i].objects.firstIndex(where: { $0.id == id }) else { return }
        change(&file.scenes[i].objects[k])
        changed()
    }

    func delete(_ id: String) {
        guard let i = sceneIndex else { return }
        file.scenes[i].objects.removeAll { $0.id == id }
        for k in file.scenes[i].shots.indices where file.scenes[i].shots[k].target == id { file.scenes[i].shots[k].target = nil }
        if picked == .object(id) { picked = nil }
        changed()
    }

    func duplicate(_ id: String) {
        guard let i = sceneIndex, var copy = file.scenes[i].objects.first(where: { $0.id == id }) else { return }
        copy.id = Project.newID("o"); copy.x += 0.6; copy.z += 0.4
        file.scenes[i].objects.append(copy)
        picked = .object(copy.id)
        changed()
    }

    func select(_ pick: Pick?) {
        picked = pick
        for (id, node) in nodes { node.childNode(withName: "r:\(id)", recursively: false)?.isHidden = pick != .object(id) }
        placeHelpers()
    }

    // MARK: The camera

    /// The key the camera's moves go to: the one at the playhead, else a new one there — so moving the camera at another
    /// moment of the shot is what makes it move.
    private func editKey(_ change: (inout BlockingScene.Key) -> Void) {
        updateShot { shot in
            if let k = shot.key(at: time) {
                change(&shot.keys[k])
            } else {
                var key = shot.camera(at: time)
                key.t = (time * 30).rounded() / 30
                change(&key)
                shot.keys.append(key)
            }
        }
    }

    func moveCamera(x: Double, z: Double) { editKey { $0.x = x; $0.z = z } }
    func setCamera(_ change: @escaping (inout BlockingScene.Key) -> Void) { editKey(change) }

    /// The point the camera looks at, dragged on the plan: over a person (within reach) the camera follows them; in the
    /// open it just looks that way.
    func aim(x: Double, z: Double) {
        guard let scene else { return }
        if let person = scene.people.min(by: { hypot($0.x - x, $0.z - z) < hypot($1.x - x, $1.z - z) }), hypot(person.x - x, person.z - z) < 0.7 {
            // onto a person: the camera holds on their head, in the middle of the frame
            if shot?.target != person.id { updateShot { $0.target = person.id; $0.lookX = 0; $0.lookY = 0 } }
        } else {
            if shot?.target != nil { updateShot { $0.target = nil; $0.framing = .free; $0.lookX = 0; $0.lookY = 0 } }
            editKey { k in k.turn = (atan2(x - k.x, -(z - k.z)) * 180 / .pi).rounded() }
        }
    }

    /// The camera's point drawn over one person and on to another without letting go: a look over the first one's
    /// shoulder at the second — the camera goes behind them, at their head's height, a little to the side.
    func overShoulder(of near: String, at far: String) {
        guard let scene, let a = scene.objects.first(where: { $0.id == near }), let b = scene.objects.first(where: { $0.id == far }), near != far else { return }
        let dx = a.x - b.x, dz = a.z - b.z, length = max(0.001, hypot(dx, dz))
        let ux = dx / length, uz = dz / length                    // from the far one through the near one
        let back = 0.85, side = 0.34
        // to the side the camera is already on, so it does not jump across the two of them
        let now = view ?? BlockingScene.Key()
        let cross = (now.x - a.x) * uz - (now.z - a.z) * ux
        let sign: Double = cross >= 0 ? 1 : -1
        let x = a.x + ux * back + uz * side * sign, z = a.z + uz * back - ux * side * sign
        updateShot { shot in shot.target = far; shot.framing = .free; shot.lookX = -6 * sign; shot.lookY = 0 }
        editKey { k in k.x = (x * 100).rounded() / 100; k.z = (z * 100).rounded() / 100; k.y = ((a.y + a.h * 0.95) * 100).rounded() / 100; k.fov = 38 }
    }

    /// The person under a point of the plan, if the point is on one.
    func person(atX x: Double, z: Double) -> String? {
        scene?.people.filter { hypot($0.x - x, $0.z - z) < 0.55 }.min { hypot($0.x - x, $0.z - z) < hypot($1.x - x, $1.z - z) }?.id
    }

    /// How tight the shot is. A framing needs someone to frame: with nobody followed, the person nearest the middle of the
    /// camera's view is taken.
    func setFraming(_ framing: BlockingScene.Framing) {
        guard let scene, let view else { return }
        var target = shot?.target
        if framing != .free, target == nil {
            let a = view.turn * .pi / 180, fx = sin(a), fz = -cos(a)
            target = scene.people.max(by: { p, q in
                func facing(_ o: BlockingScene.Object) -> Double { let dx = o.x - view.x, dz = o.z - view.z; return (dx * fx + dz * fz) / max(0.01, hypot(dx, dz)) }
                return facing(p) < facing(q)
            })?.id
        }
        updateShot { $0.framing = framing; $0.target = target }
    }

    /// The camera turned by a drag on the preview, degrees: a free camera looks elsewhere; one that follows a person keeps
    /// following and holds them off the middle of the frame.
    func look(dx: Double, dy: Double) {
        guard let shot else { return }
        if shot.target != nil {
            updateShot { $0.lookX = min(40, max(-40, $0.lookX + dx)); $0.lookY = min(30, max(-30, $0.lookY + dy)) }
        } else {
            editKey { $0.turn += dx; $0.tilt = min(80, max(-80, $0.tilt + dy)) }
        }
    }

    /// What the camera goes round and towards on the plan: the person it follows, or the point it looks at ahead of it.
    private var around: (x: Double, z: Double)? {
        guard let scene, let shot, let view else { return nil }
        if let person = shot.target.flatMap({ id in scene.objects.first { $0.id == id } }) {
            let head = BlockingScene.anchor(of: person, share: 0.925)
            return (head.x, head.z)
        }
        // a free camera: the point on its line of sight beside whoever stands nearest to that line
        let turn = view.turn * .pi / 180, fx = sin(turn), fz = -cos(turn)
        let ahead = scene.people.compactMap { p -> (off: Double, along: Double)? in
            let along = (p.x - view.x) * fx + (p.z - view.z) * fz
            return along > 0.4 ? (abs((p.x - view.x) * fz - (p.z - view.z) * fx), along) : nil
        }.min { $0.off < $1.off }
        return BlockingScene.aim(of: view, reach: ahead?.along ?? 2.5)
    }

    /// The camera goes round what it looks at, degrees (a sideways scroll over the preview), at the same distance and
    /// height, still looking at it.
    func orbit(_ degrees: Double) {
        guard let pivot = around, let shot, degrees != 0 else { return }
        let a = degrees * .pi / 180, free = shot.target == nil
        editKey { k in
            let vx = k.x - pivot.x, vz = k.z - pivot.z
            k.x = pivot.x + vx * cos(a) - vz * sin(a)
            k.z = pivot.z + vx * sin(a) + vz * cos(a)
            if free { k.turn += degrees }
        }
    }

    /// The camera comes nearer to what it looks at (`factor` under 1) or goes back (an up-and-down scroll over the
    /// preview). A shot framed by its type would only change its lens with the distance, so its framing lets go: the
    /// picture grows and shrinks as the camera moves.
    func dolly(_ factor: Double) {
        guard let pivot = around, let shot, let view, factor > 0, factor != 1 else { return }
        if shot.framing != .free {
            let lens = view.fov
            updateShot { $0.framing = .free }
            editKey { $0.fov = lens }
        }
        editKey { k in
            let vx = k.x - pivot.x, vz = k.z - pivot.z, far = max(0.001, hypot(vx, vz))
            let to = min(30, max(0.35, far * factor))
            if shot.target == nil {
                // a free camera goes along its look, and what it looks at stays ahead of it
                let step = far - to, a = k.turn * .pi / 180
                k.x += sin(a) * step; k.z -= cos(a) * step
            } else {
                k.x = pivot.x + vx / far * to; k.z = pivot.z + vz / far * to
            }
        }
    }

    /// The followed person back in the middle of the frame.
    func centre() { updateShot { $0.lookX = 0; $0.lookY = 0 } }

    func addKey() {
        updateShot { shot in
            guard shot.key(at: time) == nil else { return }
            var key = shot.camera(at: time)
            key.t = (time * 30).rounded() / 30
            shot.keys.append(key)
        }
    }

    func removeKey() {
        updateShot { shot in
            guard shot.keys.count > 1, let k = shot.key(at: time) else { return }
            shot.keys.remove(at: k)
        }
    }

    func moveKey(_ index: Int, to t: Double) {
        updateShot { shot in
            guard shot.keys.indices.contains(index) else { return }
            shot.keys[index].t = min(shot.duration, max(0, (t * 30).rounded() / 30))
        }
    }

    func seek(_ t: Double) {
        time = min(shot?.duration ?? 0, max(0, t))
        placeCamera(); placeHelpers()
    }

    func togglePlay() {
        if playing { stop(); return }
        guard let shot else { return }
        if time >= shot.duration - 0.02 { time = 0 }
        playing = true
        let started = Date(), from = time
        player = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard let self, self.playing, let duration = self.shot?.duration else { return }
                let t = from + Date().timeIntervalSince(started)
                if t >= duration { self.time = duration; self.placeCamera(); self.placeHelpers(); self.playing = false; return }
                self.time = t
                self.placeCamera(); self.placeHelpers()
            }
        }
    }

    func stop() { playing = false; player?.cancel(); player = nil }

    // MARK: The plan's own camera

    /// The whole floor in the plan.
    func fitPlan() {
        let side = scene?.floor ?? 12
        planCamera.position = SCNVector3(0, 40, 0)
        planCamera.camera?.orthographicScale = side / 2 * 0.62
    }

    func panPlan(dx: Double, dz: Double) {
        planCamera.position.x -= CGFloat(dx); planCamera.position.z -= CGFloat(dz)
    }

    func zoomPlan(_ factor: Double) {
        guard let camera = planCamera.camera else { return }
        camera.orthographicScale = min(30, max(0.8, camera.orthographicScale * factor))
    }

    // MARK: Pictures

    private func render(_ key: BlockingScene.Key, size: CGSize) -> NSImage {
        let eye = SCNNode()
        eye.camera = SCNCamera()
        eye.camera?.fieldOfView = key.fov; eye.camera?.zNear = 0.05; eye.camera?.zFar = 200; eye.camera?.categoryBitMask = Self.solid
        eye.position = SCNVector3(key.x, key.y, key.z)
        eye.simdOrientation = Self.facing(key)
        scn.rootNode.addChildNode(eye)
        defer { eye.removeFromParentNode() }
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scn
        renderer.pointOfView = eye
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }

    /// A picture from the shot's camera at the playhead into the ad's folder, at the ad's own size.
    func takeShot() -> URL? {
        guard let root, let ad, let scene, let shot, let view else { return nil }
        let image = render(view, size: CGSize(width: 1080, height: 1920))
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
        let dir = BlockingScene.folder(root: root, ad: ad).appending(path: "shots", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func safe(_ s: String) -> String { String(s.map { $0.isLetter || $0.isNumber ? $0 : "-" }) }
        let url = dir.appending(path: "\(safe(scene.name))_\(safe(shot.name))_\(String(format: "%.1f", time))s.png")
        do { try png.write(to: url, options: .atomic); return url } catch { return nil }
    }

    /// The editor's own view (the plan or the free one) as a picture — for checking it without the screen.
    func editorPicture(_ size: CGSize = CGSize(width: 1400, height: 900)) -> NSImage {
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scn
        renderer.pointOfView = plan ? planCamera : freeCamera
        return renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
    }

    /// The shots' small pictures, drawn again a moment after the scene settles.
    private func picture() {
        picturing?.cancel()
        picturing = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, let scene = self.scene else { return }
            for shot in scene.shots {
                self.thumbs[shot.id] = self.render(BlockingScene.view(shot, in: scene, at: 0), size: CGSize(width: 180, height: 320))
            }
        }
    }

    // MARK: Nodes

    private func rebuild() {
        guard let scene else { return }
        if built["floor"] != "\(scene.id)|\(scene.floor)" {
            scn.rootNode.childNode(withName: "floor", recursively: false)?.removeFromParentNode()
            scn.rootNode.addChildNode(Self.floor(scene.floor))
            built["floor"] = "\(scene.id)|\(scene.floor)"
        }
        let live = Set(scene.objects.map(\.id))
        for (id, node) in nodes where !live.contains(id) { node.removeFromParentNode(); nodes[id] = nil; built[id] = nil }
        for o in scene.objects {
            let look = "\(o.kind.rawValue)|\(o.w)|\(o.h)|\(o.d)|\(o.color)|\(o.model ?? "")|\(o.skin ?? "")|\(o.hair ?? "")|\(o.hairColor ?? "")|\(o.name)|\(o.pose?.rawValue ?? "")|\(o.clothes?.hashValue ?? 0)"
            if built[o.id] != look {
                nodes[o.id]?.removeFromParentNode()
                let node = Self.make(o)
                node.name = "o:\(o.id)"
                scn.rootNode.addChildNode(node)
                nodes[o.id] = node; built[o.id] = look
            }
            guard let node = nodes[o.id] else { continue }
            node.position = SCNVector3(o.x, o.y, o.z)
            node.eulerAngles = SCNVector3(0, -o.turn * .pi / 180, 0)
            node.childNode(withName: "r:\(o.id)", recursively: false)?.isHidden = picked != .object(o.id)
        }
        // the scene's other shots: small marks to click
        for (_, node) in marks { node.removeFromParentNode() }
        marks = [:]
        for other in scene.shots where other.id != shot?.id {
            let k = BlockingScene.view(other, in: scene, at: 0)
            let body = SCNBox(width: 0.2, height: 0.14, length: 0.26, chamferRadius: 0.02)
            body.firstMaterial?.diffuse.contents = NSColor(white: 0.55, alpha: 1); body.firstMaterial?.lightingModel = .constant
            let node = SCNNode(geometry: body)
            node.name = "s:\(other.id)"; node.categoryBitMask = Self.helper
            node.position = SCNVector3(k.x, k.y, k.z)
            node.eulerAngles = SCNVector3(0, -k.turn * .pi / 180, 0)
            node.addChildNode(Self.label(other.name, colour: NSColor(white: 0.7, alpha: 1), height: 0.12))
            scn.rootNode.addChildNode(node)
            marks[other.id] = node
        }
        placeCamera()
        placeHelpers()
        picture()
    }

    /// The shot's camera where the playhead has it.
    private func placeCamera() {
        guard let view else { rig.isHidden = true; return }
        cameraNode.position = SCNVector3(view.x, view.y, view.z)
        cameraNode.simdOrientation = Self.facing(view)
        cameraNode.camera?.fieldOfView = view.fov
        rig.isHidden = false
        rig.position = cameraNode.position
        rig.eulerAngles = SCNVector3(0, -view.turn * .pi / 180, 0)
        // what it sees, as a wedge on the floor (the frame is 9 : 16, so it is narrower than it is tall)
        let half = atan(tan(view.fov * .pi / 360) * 9 / 16)
        let look = String(format: "%.3f", half)
        if look != wedgeLook {
            wedgeLook = look
            rig.childNode(withName: "wedge", recursively: false)?.removeFromParentNode()
            let reach = 3.2, side = tan(half) * reach
            let g = SCNGeometry(sources: [SCNGeometrySource(vertices: [SCNVector3(0, 0, 0), SCNVector3(-side, 0, -reach), SCNVector3(side, 0, -reach)])],
                                elements: [SCNGeometryElement(indices: [UInt32(0), 1, 2], primitiveType: .triangles)])
            g.firstMaterial?.diffuse.contents = Self.cameraColour.withAlphaComponent(0.22)
            g.firstMaterial?.lightingModel = .constant; g.firstMaterial?.isDoubleSided = true
            g.firstMaterial?.blendMode = .alpha; g.firstMaterial?.writesToDepthBuffer = false
            let wedge = SCNNode(geometry: g); wedge.name = "wedge"; wedge.categoryBitMask = Self.helper
            rig.addChildNode(wedge)
        }
        rig.childNode(withName: "wedge", recursively: false)?.position.y = CGFloat(0.02 - view.y)   // flat on the floor
    }

    /// The pick's ring, and — for the camera — the point it looks at with the line to it.
    private func placeHelpers() {
        guard let scene else { return }
        var showAim = false
        switch picked {
        case .object(let id):
            if let o = scene.objects.first(where: { $0.id == id }) {
                ring.isHidden = false
                (ring.geometry as? SCNTorus)?.ringRadius = max(0.32, max(o.w, o.d) * 0.62)
                ring.position = SCNVector3(o.x, 0.014, o.z)
            } else { ring.isHidden = true }
        case .camera:
            if let view {
                ring.isHidden = false
                (ring.geometry as? SCNTorus)?.ringRadius = 0.36
                ring.position = SCNVector3(view.x, 0.014, view.z)
                showAim = true
            }
        case nil:
            ring.isHidden = true
        }
        _ = showAim
        guard let view, let shot else { aimHandle.isHidden = true; aimLine.isHidden = true; pivot.isHidden = true; followed.isHidden = true; return }
        aimHandle.isHidden = false; aimLine.isHidden = false
        let target = shot.target.flatMap { id in scene.objects.first { $0.id == id } }
        // the point rides the circle round the camera, the way the camera looks; the person it follows carries a mark
        pivot.isHidden = false
        pivot.position = SCNVector3(view.x, 0.02, view.z)
        var facing = view.turn
        var end = BlockingScene.aim(of: view, reach: 2.2)
        if let target {
            facing = atan2(target.x - view.x, -(target.z - view.z)) * 180 / .pi
            end = (target.x, target.z)
            followed.isHidden = false
            followed.position = SCNVector3(target.x, target.y + target.h + 0.32, target.z)
            let tint = Self.colour(target.color)
            followed.geometry?.firstMaterial?.diffuse.contents = tint
        } else {
            followed.isHidden = true
        }
        let ride = facing * .pi / 180
        let at = (view.x + sin(ride) * Self.pivotRadius, view.z - cos(ride) * Self.pivotRadius)
        let colour = target.map { Self.colour($0.color) } ?? NSColor.white
        aimHandle.position = SCNVector3(at.0, 0.16, at.1)
        aimHandle.geometry?.firstMaterial?.diffuse.contents = colour
        let line = SCNGeometry(sources: [SCNGeometrySource(vertices: [SCNVector3(view.x, 0.03, view.z), SCNVector3(end.0, 0.03, end.1)])],
                               elements: [SCNGeometryElement(indices: [UInt32(0), 1], primitiveType: .line)])
        line.firstMaterial?.diffuse.contents = colour; line.firstMaterial?.lightingModel = .constant
        aimLine.geometry = line
    }

    /// What a node of the scene is: a thing ("o:"), the shot's camera, the point it looks at, or another shot's mark ("s:").
    func hit(_ node: SCNNode?) -> (kind: String, id: String)? {
        var n = node
        while let current = n {
            if let name = current.name {
                if name == "aim" { return ("aim", "") }
                if name == "c:rig" { return ("camera", "") }
                if name.hasPrefix("r:") { return ("turn", String(name.dropFirst(2))) }
                if name.hasPrefix("o:") { return ("object", String(name.dropFirst(2))) }
                if name.hasPrefix("s:") { return ("shot", String(name.dropFirst(2))) }
            }
            n = current.parent
        }
        return nil
    }

    static func colour(_ hex: String) -> NSColor {
        var v: UInt64 = 0
        Scanner(string: hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&v)
        return NSColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    /// A colour as "#RRGGBB".
    static func hex(_ colour: Color) -> String {
        let c = NSColor(colour).usingColorSpace(.sRGB) ?? .white
        return String(format: "#%02X%02X%02X", Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
    }

    private static func floor(_ side: Double) -> SCNNode {
        let node = SCNNode(); node.name = "floor"
        let plane = SCNPlane(width: side, height: side)
        plane.firstMaterial?.diffuse.contents = NSColor(white: 0.24, alpha: 1); plane.firstMaterial?.lightingModel = .lambert
        let ground = SCNNode(geometry: plane); ground.eulerAngles.x = -.pi / 2; ground.categoryBitMask = solid
        node.addChildNode(ground)
        // a line every metre, the middle ones brighter
        let half = side / 2
        var points: [SCNVector3] = [], bright: [SCNVector3] = []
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
        return node
    }

    private static func label(_ text: String, colour: NSColor, height: Double) -> SCNNode {
        let shape = SCNText(string: text, extrusionDepth: 0)
        shape.font = NSFont.systemFont(ofSize: 10, weight: .bold); shape.flatness = 0.2
        shape.firstMaterial?.diffuse.contents = colour; shape.firstMaterial?.lightingModel = .constant; shape.firstMaterial?.isDoubleSided = true
        shape.firstMaterial?.readsFromDepthBuffer = false
        let node = SCNNode(geometry: shape)
        let (lo, hi) = node.boundingBox
        node.pivot = SCNMatrix4MakeTranslation((lo.x + hi.x) / 2, lo.y, 0)
        node.scale = SCNVector3(0.02, 0.02, 0.02)
        node.renderingOrder = 10
        let holder = SCNNode(); holder.addChildNode(node)
        holder.position = SCNVector3(0, height + 0.1, 0)
        holder.constraints = [SCNBillboardConstraint()]
        holder.categoryBitMask = helper; node.categoryBitMask = helper
        return holder
    }

    private static func make(_ o: BlockingScene.Object) -> SCNNode {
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
        case .person, .camera:
            if let (body, drop) = person(model: o.model ?? "female", skin: o.skin ?? "light", hair: o.hair ?? "", hairColour: o.hairColor, pose: o.pose ?? .stand,
                                         wear: o.clothes) {
                // the models' own heights, soles on the floor (their boxes would count the hair in, and a tall hairstyle
                // would shrink the person)
                let tall = o.model == "male" ? 1.81 : 1.77
                body.scale = SCNVector3(o.h / tall, o.h / tall, o.h / tall)
                if o.pose == .lie {
                    // on their back along the floor, the head away from where they «face»
                    body.eulerAngles.x = -.pi / 2
                    body.position.y = 0.13 * o.h / tall
                } else {
                    body.position.y = -drop * o.h / tall                 // seated: the hips come down, the feet stay on the floor
                }
                node.addChildNode(body)
            } else {                                              // the models are missing: a figure of simple shapes
                node.addChildNode(solidNode(SCNCapsule(capRadius: 0.2, height: o.h * 0.86), y: o.h * 0.43))
                node.addChildNode(solidNode(SCNSphere(radius: 0.12), y: o.h * 0.93))
            }
            // on the plan: a disc in their colour under them and an arrow the way they face
            let disc = SCNCylinder(radius: 0.3, height: 0.01)
            disc.firstMaterial?.diffuse.contents = tint.withAlphaComponent(0.55); disc.firstMaterial?.lightingModel = .constant
            let d = SCNNode(geometry: disc); d.position.y = 0.008; d.categoryBitMask = helper
            node.addChildNode(d)
            let arrow = SCNPyramid(width: 0.22, height: 0.26, length: 0.02)
            arrow.firstMaterial?.diffuse.contents = tint; arrow.firstMaterial?.lightingModel = .constant
            let a = SCNNode(geometry: arrow); a.eulerAngles.x = .pi / 2; a.position = SCNVector3(0, 0.012, 0.36); a.categoryBitMask = helper
            node.addChildNode(a)
            // the handle that turns them: at the arrow's tip, dragged round them on the plan
            let knob = SCNSphere(radius: 0.1)
            knob.firstMaterial?.diffuse.contents = NSColor.white; knob.firstMaterial?.lightingModel = .constant
            let k = SCNNode(geometry: knob); k.name = "r:\(o.id)"; k.position = SCNVector3(0, 0.05, 0.66); k.categoryBitMask = helper
            let ringShape = SCNTorus(ringRadius: 0.1, pipeRadius: 0.022)
            ringShape.firstMaterial?.diffuse.contents = tint; ringShape.firstMaterial?.lightingModel = .constant
            let rim = SCNNode(geometry: ringShape); rim.categoryBitMask = helper
            k.addChildNode(rim)
            node.addChildNode(k)
            node.addChildNode(label(o.name, colour: tint, height: o.h))
        }
        return node
    }

    /// A low-poly person (Quaternius, CC0) from the app's resources, with a skin and a hairstyle, standing at ease (the
    /// model's own pose holds its arms straight out). "mannequin": one plain colour instead of the skin's picture.
    private static func person(model: String, skin: String, hair: String, hairColour: String?, pose: BlockingScene.Pose, wear: BlockingScene.Wear?) -> (SCNNode, Double)? {
        guard let folder = Bundle.main.resourceURL?.appending(path: "Models/people") else { return nil }
        let male = model == "male"
        let file = folder.appending(path: male ? "Superhero_Male_FullBody.gltf" : "Superhero_Female_FullBody.gltf")
        let skinFile = male ? (skin == "dark" ? "T_Superhero_Male_Dark.png" : "T_Superhero_Male_Ligh.png")
                            : (skin == "dark" ? "T_Superhero_Female_Dark_BaseColor.png" : "T_Superhero_Female_Light_BaseColor.png")
        var surface: GLTF.Surface?
        guard let body = GLTF.load(file, picture: { name in name.contains("Superhero") ? folder.appending(path: skinFile) : nil },
                                   inspect: { if $0.material.contains("Superhero") { surface = $0 } }) else { return nil }
        // the model's own hair gives way to the chosen hairstyle (the brows stay)
        body.enumerateHierarchy { n, _ in
            if n.geometry?.firstMaterial?.name?.contains("Hair") == true, n.name?.contains("Eyebrow") != true { n.geometry = nil; n.skinner = nil }
        }
        // a skirt and a long layer hang as their own shapes only on someone upright: seated or lying, the cloth is on the
        // thighs instead
        let upright = pose != .sit && pose != .lie
        // a skin of any colour is the light one brought to that colour
        let base: NSImage? = skin == "mannequin" ? nil
            : skin.hasPrefix("#") ? Clothing.tinted(folder.appending(path: skinFile), to: colour(skin), skin: true) : NSImage(contentsOf: folder.appending(path: skinFile))
        // the clothes are painted on the body's picture (a mannequin's body is one plain colour under them)
        let dressed: NSImage? = wear.flatMap { wear in
            surface.flatMap { s in
                Clothing.picture(key: "\(model)|\(skin)|\(wear.hashValue)|\(upright)", base: base,
                                 surface: s, height: male ? 1.81 : 1.77, wear: wear, collar: male ? 0.858 : 0.838, cone: upright)
            }
        }
        if skin == "mannequin" || skin.hasPrefix("#") || dressed != nil {
            body.enumerateHierarchy { n, _ in
                guard let m = n.geometry?.firstMaterial, m.name?.contains("Superhero") == true else { return }
                m.diffuse.contents = dressed ?? base ?? NSColor(white: 0.78, alpha: 1)
            }
        }
        /// Hair (the brows too) of the chosen colour.
        func dye(_ node: SCNNode) {
            guard let hairColour else { return }
            node.enumerateHierarchy { n, _ in
                guard let m = n.geometry?.firstMaterial, let name = m.name, name.contains("Hair") else { return }
                let file = folder.appending(path: name.contains("Hair_2") ? "T_Hair_2_BaseColor.png" : "T_Hair_1_BaseColor.png")
                m.diffuse.contents = Clothing.tinted(file, to: colour(hairColour), skin: false) ?? colour(hairColour)
            }
        }
        dye(body)
        // hair follows the head: fixed to its bone, where the hairstyle's file has it
        if !hair.isEmpty, let style = GLTF.load(folder.appending(path: hair + ".gltf")) {
            dye(style)
            // each hairstyle is drawn for one of the two heads, and they are not at the same height: on the other
            // model it goes up or down by the difference
            let top = ["female": 1.77, "male": 1.81]
            let drawnFor = ["Hair_SimpleParted", "Hair_Buzzed"].contains(hair) ? "male" : "female"
            let lift = (top[male ? "male" : "female"] ?? 1.77) - (top[drawnFor] ?? 1.77)
            // …and the man's head is the larger one: the hairstyle grows or shrinks about the middle of the head it was drawn on
            let size: CGFloat = (male ? "male" : "female") == drawnFor ? 1 : (male ? 1.075 : 0.94)
            let middle = SCNVector3(0, CGFloat((top[drawnFor] ?? 1.77) - 0.11), -0.01)
            let sized = SCNNode()
            sized.transform = SCNMatrix4Mult(SCNMatrix4Mult(SCNMatrix4MakeTranslation(-middle.x, -middle.y, -middle.z), SCNMatrix4MakeScale(size, size, size)),
                                             SCNMatrix4MakeTranslation(middle.x, middle.y, middle.z))
            sized.addChildNode(style)
            let fitted = SCNNode()
            fitted.addChildNode(sized)
            if let head = body.childNode(withName: "Head", recursively: true) {
                // fixed to the head's bone where it sits now (SceneKit's matrices go right to left: up first, then into the bone)
                fitted.transform = SCNMatrix4Mult(SCNMatrix4MakeTranslation(0, CGFloat(lift), 0), SCNMatrix4Invert(head.worldTransform))
                head.addChildNode(fitted)
            } else {
                fitted.position.y = CGFloat(lift)
                body.addChildNode(fitted)
            }
        }
        // a skirt and a long layer are shapes of their own, on the hips' bone
        if upright, let wear, let hips = body.childNode(withName: "pelvis", recursively: true) {
            let tall = male ? 1.81 : 1.77
            for shape in [Clothing.skirt(wear, tall: tall), Clothing.coat(wear, tall: tall)].compactMap({ $0 }) {
                let hung = SCNNode(geometry: shape)
                // (matrices go right to left: flattened front to back, set a little back, then into the bone)
                let placed = SCNMatrix4Mult(SCNMatrix4MakeScale(1, 1, 0.72), SCNMatrix4MakeTranslation(0, 0, -0.01))
                hung.transform = SCNMatrix4Mult(placed, SCNMatrix4Invert(hips.worldTransform))
                hips.addChildNode(hung)
            }
        }
        let drop = Self.pose(body, pose)
        body.enumerateHierarchy { n, _ in n.categoryBitMask = solid }
        return (body, drop)
    }

    /// Puts the figure's bones into a pose (the model itself stands with its arms straight out): each limb's bone is turned
    /// to point where the pose has it. Directions are the figure's own — x out to that side, y up, z the way they face.
    /// Returns how far the hips come down (seated), in the model's own metres.
    private static func pose(_ body: SCNNode, _ pose: BlockingScene.Pose) -> Double {
        func bone(_ name: String) -> SCNNode? { body.childNode(withName: name, recursively: true) }
        /// Turns `from` so that the line to its child `to` points along `d`.
        func point(_ from: String, _ to: String, _ d: simd_float3) {
            guard let a = bone(from), let b = bone(to) else { return }
            let p = a.simdWorldPosition, q = b.simdWorldPosition
            guard simd_length(q - p) > 0.0001, simd_length(d) > 0.0001 else { return }
            let now = simd_normalize(q - p), want = simd_normalize(d)
            let axis = simd_cross(now, want), cosine = min(1, max(-1, simd_dot(now, want)))
            guard simd_length(axis) > 0.0001 else { return }
            a.simdWorldOrientation = simd_quatf(angle: acos(cosine), axis: simd_normalize(axis)) * a.simdWorldOrientation
        }
        /// An arm or a leg of one side: the upper bone, then the lower. `side`: "l" or "r"; x is mirrored for it.
        func limb(_ upper: String, _ lower: String, _ end: String, _ side: String, _ u: simd_float3, _ l: simd_float3) {
            let out: Float = (bone("upperarm_\(side)")?.simdWorldPosition.x ?? 1) >= 0 ? 1 : -1
            point("\(upper)_\(side)", "\(lower)_\(side)", simd_float3(u.x * out, u.y, u.z))
            point("\(lower)_\(side)", "\(end)_\(side)", simd_float3(l.x * out, l.y, l.z))
        }
        func arm(_ side: String, _ u: simd_float3, _ l: simd_float3) { limb("upperarm", "lowerarm", "hand", side, u, l) }
        func leg(_ side: String, _ u: simd_float3, _ l: simd_float3) { limb("thigh", "calf", "foot", side, u, l) }
        let down = (simd_float3(0.16, -1, 0.02), simd_float3(0.08, -1, 0.12))                 // an arm hanging at ease
        var drop = 0.0
        switch pose {
        case .stand, .lie:
            for side in ["l", "r"] { arm(side, down.0, down.1) }
        case .sit:
            // thighs forward, shins down, hands on the knees
            if let thigh = bone("thigh_l"), let calf = bone("calf_l") { drop = Double(simd_length(calf.simdWorldPosition - thigh.simdWorldPosition)) * 0.97 }
            for side in ["l", "r"] {
                leg(side, simd_float3(0.1, -0.06, 1), simd_float3(0, -1, 0.04))
                arm(side, simd_float3(0.14, -1, 0.3), simd_float3(-0.05, -0.45, 1))
            }
        case .walk:
            // a stride: one leg forward, the other pushing off; the arms swing against the legs
            leg("l", simd_float3(0, -1, 0.42), simd_float3(0, -1, 0.02))
            leg("r", simd_float3(0, -1, -0.3), simd_float3(0, -0.85, -0.55))
            arm("l", simd_float3(0.14, -1, -0.36), simd_float3(0.06, -1, 0.02))
            arm("r", simd_float3(0.14, -1, 0.38), simd_float3(0, -0.75, 0.7))
        case .crossed:
            for side in ["l", "r"] { arm(side, simd_float3(0.22, -1, 0.34), simd_float3(-1, 0.1, 0.42)) }
        case .toFace:
            // a hand up to the lips — putting lipstick on
            arm("l", down.0, down.1)
            arm("r", simd_float3(0.3, -1, 0.95), simd_float3(-0.5, 1, -0.16))
        case .holdOut:
            // an arm held out in front — showing something to the camera
            arm("l", down.0, down.1)
            arm("r", simd_float3(0.2, -0.5, 1), simd_float3(0, 0.22, 1))
        case .phone:
            // a phone held up in front of the chest
            arm("l", down.0, down.1)
            arm("r", simd_float3(0.12, -1, 0.5), simd_float3(-0.4, 0.55, 0.8))
        }
        return drop
    }

    static let hairstyles = ["Hair_Long", "Hair_Buns", "Hair_SimpleParted", "Hair_Buzzed", "Hair_BuzzedFemale", ""]
}

// MARK: - The plan

/// The scene from above (or freely, in 3D): click a thing to pick it, drag it to move it over the floor; drag the camera's
/// point onto a person and the camera follows them. Dragging the empty floor moves the plan, the wheel brings it closer.
private struct BlockingCanvas: NSViewRepresentable {
    @ObservedObject var controller: BlockingController

    func makeNSView(context: Context) -> EditorView {
        let view = EditorView(frame: .zero, options: nil)
        view.controller = controller
        view.scene = controller.scn
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = NSColor(white: 0.10, alpha: 1)
        view.defaultCameraController.interactionMode = .orbitTurntable
        view.defaultCameraController.target = SCNVector3(0, 0.9, 0)
        view.defaultCameraController.maximumVerticalAngle = 88
        view.defaultCameraController.minimumVerticalAngle = 2
        apply(view)
        return view
    }

    func updateNSView(_ view: EditorView, context: Context) { apply(view) }

    private func apply(_ view: EditorView) {
        let want = controller.plan ? controller.planCamera : controller.freeCamera
        if view.pointOfView !== want { view.pointOfView = want }
        view.allowsCameraControl = !controller.plan
    }

    final class EditorView: SCNView {
        weak var controller: BlockingController?
        private enum Drag { case object(String, Double, Double), camera(Double, Double), aim, turn(String), pan(NSPoint) }
        /// While the camera's point is dragged: the first person it was drawn over.
        private var crossed: String?
        private var drag: Drag?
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
            guard let controller else { return }
            let p = convert(event.locationInWindow, from: nil)
            let hits = hitTest(p, options: [.searchMode: SCNHitTestSearchMode.all.rawValue, .categoryBitMask: BlockingController.solid | BlockingController.helper])
            moved = false
            let found = hits.compactMap { controller.hit($0.node) }
            let at = floorPoint(event)
            // the camera's point first (it lies on a person when it follows them), then the camera, then things
            if found.contains(where: { $0.kind == "aim" }) { drag = .aim; crossed = nil; return }
            if let knob = found.first(where: { $0.kind == "turn" }) { controller.select(.object(knob.id)); drag = .turn(knob.id); return }
            if found.contains(where: { $0.kind == "camera" }), let view = controller.view {
                controller.select(.camera)
                drag = .camera(view.x - (at?.x ?? view.x), view.z - (at?.z ?? view.z)); return
            }
            if let other = found.first(where: { $0.kind == "shot" }) { controller.pick(shot: other.id); drag = nil; return }
            if let thing = found.first(where: { $0.kind == "object" }), let o = controller.scene?.objects.first(where: { $0.id == thing.id }) {
                controller.select(.object(o.id))
                drag = .object(o.id, o.x - (at?.x ?? o.x), o.z - (at?.z ?? o.z)); return
            }
            if controller.plan { drag = .pan(p) } else { drag = nil; super.mouseDown(with: event) }
        }

        override func mouseDragged(with event: NSEvent) {
            guard let controller, let drag else { moved = true; super.mouseDragged(with: event); return }
            moved = true
            let half = (controller.scene?.floor ?? 12) / 2
            // to the nearest 5 cm; ⌘ = free
            let step = event.modifierFlags.contains(.command) ? 0.001 : 0.05
            func snapped(_ v: Double) -> Double { min(half, max(-half, (v / step).rounded() * step)) }
            switch drag {
            case .object(let id, let dx, let dz):
                guard let at = floorPoint(event) else { return }
                controller.update(id) { $0.x = snapped(at.x + dx); $0.z = snapped(at.z + dz) }
            case .camera(let dx, let dz):
                guard let at = floorPoint(event) else { return }
                controller.moveCamera(x: snapped(at.x + dx), z: snapped(at.z + dz))
            case .aim:
                guard let at = floorPoint(event) else { return }
                // over one person and on to another: over the first one's shoulder at the second
                if let under = controller.person(atX: at.x, z: at.z) {
                    if let first = crossed, first != under { controller.overShoulder(of: first, at: under); return }
                    if crossed == nil { crossed = under }
                }
                if crossed == nil || controller.person(atX: at.x, z: at.z) == crossed { controller.aim(x: at.x, z: at.z) }
            case .turn(let id):
                // they face where the handle is pulled; to the nearest 15°, ⌘ = free
                guard let at = floorPoint(event), let o = controller.scene?.objects.first(where: { $0.id == id }), hypot(at.x - o.x, at.z - o.z) > 0.08 else { return }
                let angle = atan2(-(at.x - o.x), at.z - o.z) * 180 / .pi
                let turn = event.modifierFlags.contains(.command) ? angle.rounded() : (angle / 15).rounded() * 15
                if turn != o.turn { controller.update(id) { $0.turn = turn } }
            case .pan(let last):
                let p = convert(event.locationInWindow, from: nil)
                let metres = 2 * (controller.planCamera.camera?.orthographicScale ?? 5) / Double(max(1, bounds.height))
                controller.panPlan(dx: Double(p.x - last.x) * metres, dz: -Double(p.y - last.y) * metres)
                self.drag = .pan(p)
            }
        }

        override func mouseUp(with event: NSEvent) {
            if case .pan = drag, !moved { controller?.select(nil) }        // a click on nothing lets go of the pick
            if drag == nil { super.mouseUp(with: event) }
            drag = nil
        }

        override func scrollWheel(with event: NSEvent) {
            guard let controller, controller.plan else { super.scrollWheel(with: event); return }
            controller.zoomPlan(exp(-Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04)))
        }

        override func magnify(with event: NSEvent) {
            guard let controller, controller.plan else { super.magnify(with: event); return }
            controller.zoomPlan(1 / (1 + Double(event.magnification)))
        }

        override func keyDown(with event: NSEvent) {
            guard let controller else { super.keyDown(with: event); return }
            if event.keyCode == 49 { controller.togglePlay(); return }           // space: play the shot
            guard case .object(let id) = controller.picked else { super.keyDown(with: event); return }
            switch event.keyCode {
            case 51, 117: controller.delete(id)                                  // delete, forward delete
            case 123: controller.update(id) { $0.turn -= 15 }                     // ← →: turn
            case 124: controller.update(id) { $0.turn += 15 }
            default: super.keyDown(with: event)
            }
        }
    }
}

/// The scene through the shot's camera — what the shot will show. A drag turns the camera to look elsewhere (the picture
/// follows the pointer); a double click puts a followed person back in the middle.
private struct BlockingCameraView: NSViewRepresentable {
    @ObservedObject var controller: BlockingController

    func makeNSView(context: Context) -> LookView {
        let view = LookView(frame: .zero, options: nil)
        view.controller = controller
        view.scene = controller.scn
        view.allowsCameraControl = false
        view.antialiasingMode = .multisampling4X
        view.backgroundColor = NSColor(white: 0.10, alpha: 1)
        view.pointOfView = controller.cameraNode
        return view
    }

    func updateNSView(_ view: LookView, context: Context) {
        if view.pointOfView !== controller.cameraNode { view.pointOfView = controller.cameraNode }
    }

    final class LookView: SCNView {
        weak var controller: BlockingController?
        private var last: NSPoint?

        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { controller?.centre(); last = nil; return }
            last = convert(event.locationInWindow, from: nil)
            NSCursor.closedHand.push()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let controller, let from = last, let fov = controller.view?.fov else { return }
            let p = convert(event.locationInWindow, from: nil)
            // the picture goes with the pointer: so many degrees a point of the view's height
            let perPoint = fov / Double(max(1, bounds.height))
            controller.look(dx: -Double(p.x - from.x) * perPoint, dy: -Double(p.y - from.y) * perPoint)
            last = p
        }

        override func mouseUp(with event: NSEvent) {
            if last != nil { NSCursor.pop() }
            last = nil
        }

        /// Sideways: round what the camera looks at. Up and down: nearer and further.
        override func scrollWheel(with event: NSEvent) {
            guard let controller else { return }
            let fine = event.hasPreciseScrollingDeltas                  // a trackpad's points, or a wheel's clicks
            let dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
            if abs(dx) > abs(dy) {
                controller.orbit(-dx * (fine ? 0.3 : 3))
            } else if dy != 0 {
                controller.dolly(exp(-dy * (fine ? 0.004 : 0.05)))
            }
        }
    }
}

// MARK: - In the timeline's place

/// The 3D editor: what to add along the top; the plan with the picked thing's settings over its corner; the scenes and
/// their shots as cards down the right edge; the shot's little timeline with the camera's keys along the bottom.
struct BlockingEditor: View {
    @ObservedObject var job: Job
    @ObservedObject var controller: BlockingController
    /// The pieces of clothing whose measures are on show.
    @State private var openPieces: Set<String> = []

    var body: some View {
        VStack(spacing: 10) {
            toolbar
            HStack(spacing: 12) {
                BlockingCanvas(controller: controller)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
                    .overlay(alignment: .bottomLeading) {
                        Text(controller.plan
                             ? job.t("Тяни персонажа или камеру — двигать · кружок у стрелки — повернуть человека · белую точку камеры — на персонажа, чтобы камера следила за его головой · пустое место — двигать план · колесо — ближе",
                                     "Drag a person or the camera to move them · the camera's white point onto a person to follow them · the empty floor to move the plan · scroll to zoom",
                                     "Glissez une personne ou la caméra pour les déplacer · le point blanc de la caméra sur une personne pour la suivre · le sol vide pour déplacer le plan · molette : zoom")
                             : job.t("Тяни пустое место — крутить вид · колесо — ближе · тяни объект — двигать", "Drag the empty floor to turn the view · scroll to zoom · drag a thing to move it",
                                     "Glissez le sol vide pour tourner la vue · molette : zoom · glissez un objet pour le déplacer"))
                            .font(.system(size: 11)).foregroundStyle(Theme.muted).padding(8).allowsHitTesting(false)
                    }
                    .overlay(alignment: .topTrailing) { inspector.frame(width: 236).padding(10) }
                cards.frame(width: 158)
            }
            ShotTimeline(job: job, controller: controller).frame(height: 52)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [Theme.cardTop, Theme.cardBottom], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Theme.cardStroke, lineWidth: 1))
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            add("figure.stand.dress", job.t("Женщина", "Woman", "Femme")) { controller.add(.person, named: job.t("Женщина", "Woman", "Femme"), model: "female") }
            add("figure.stand", job.t("Мужчина", "Man", "Homme")) { controller.add(.person, named: job.t("Мужчина", "Man", "Homme"), model: "male") }
            Rectangle().fill(Theme.rowStroke).frame(width: 1, height: 22)
            add("cube", job.t("Куб", "Box", "Cube")) { controller.add(.box, named: job.t("Куб", "Box", "Cube")) }
            add("cylinder", job.t("Цилиндр", "Cylinder", "Cylindre")) { controller.add(.cylinder, named: job.t("Цилиндр", "Cylinder", "Cylindre")) }
            add("circle", job.t("Шар", "Sphere", "Sphère")) { controller.add(.sphere, named: job.t("Шар", "Sphere", "Sphère")) }
            add("rectangle.portrait", job.t("Стена", "Wall", "Mur")) { controller.add(.wall, named: job.t("Стена", "Wall", "Mur")) }
            Spacer(minLength: 0)
            Pill(job.t("Собрать монтаж из 3D", "Make the edit from 3D", "Faire le montage depuis la 3D"), icon: "film.stack", primary: true) { job.buildAnimatic() }
                .help(job.t("Все шоты всех сцен по порядку встают на таймлайн «Монтажа» с репликами-субтитрами — чтобы утвердить ролик до генерации. Потом видео заменяют 3D-шоты.",
                            "Every shot of every scene goes onto the Edit's timeline in order, with its lines as captions — to approve the ad before anything is generated. The clips then take the 3D shots' places.",
                            "Tous les plans de toutes les scènes vont sur la timeline du Montage, avec leurs répliques en sous-titres — pour valider avant de générer. Les clips remplacent ensuite les plans 3D."))
                .disabled(job.busy)
            HStack(spacing: 2) {
                mode(job.t("План", "Plan", "Plan"), "square.grid.3x3", on: controller.plan) { controller.plan = true }
                mode("3D", "rotate.3d", on: !controller.plan) { controller.plan = false }
            }
            .padding(3).background(Color.white.opacity(0.08), in: Capsule())
        }
    }

    private func mode(_ title: String, _ icon: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 12).frame(height: 28)
                .foregroundStyle(on ? Color.black : Theme.text)
                .background { if on { Capsule().fill(Color.white) } }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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

    // MARK: Scenes and shots

    private var cards: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) {
                header(job.t("Сцены", "Scenes", "Scènes")) { controller.addScene() }
                ForEach(controller.file.scenes) { scene in
                    let on = scene.id == controller.scene?.id
                    Button { controller.pick(scene: scene.id) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(scene.name).font(.system(size: 13, weight: .bold)).foregroundStyle(on ? Color.black : Theme.text).lineLimit(1)
                            Text(job.t("шотов: \(scene.shots.count) · людей: \(scene.people.count)", "\(scene.shots.count) shot(s) · \(scene.people.count) people", "\(scene.shots.count) plan(s) · \(scene.people.count) pers."))
                                .font(.system(size: 10.5)).foregroundStyle(on ? Color.black.opacity(0.6) : Theme.muted).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10).padding(.vertical, 7)
                        .background(on ? Color.white : Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(BouncyButtonStyle())
                    .contextMenu {
                        Button(job.t("Удалить сцену", "Delete the scene", "Supprimer la scène"), role: .destructive) { controller.deleteScene(scene.id) }
                            .disabled(controller.file.scenes.count < 2)
                    }
                }
                header(job.t("Шоты", "Shots", "Plans")) { controller.addShot() }.padding(.top, 6)
                ForEach(controller.scene?.shots ?? []) { shot in
                    let on = shot.id == controller.shot?.id
                    Button { controller.pick(shot: shot.id) } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Color.black.aspectRatio(9.0 / 16, contentMode: .fit)
                                .overlay { if let image = controller.thumbs[shot.id] { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) } }
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            Text(shot.name).font(.system(size: 12.5, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1)
                            Text(framing(shot.framing) + String(format: " · %.1f с", shot.duration) + (shot.keys.count > 1 ? " · ◆\(shot.keys.count)" : ""))
                                .font(.system(size: 10.5)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                        .padding(7)
                        .background(on ? Color.white.opacity(0.16) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(on ? Color.white.opacity(0.85) : Theme.rowStroke, lineWidth: on ? 2 : 1))
                    }
                    .buttonStyle(BouncyButtonStyle())
                    .contextMenu {
                        Button(job.t("Удалить шот", "Delete the shot", "Supprimer le plan"), role: .destructive) { controller.deleteShot(shot.id) }
                            .disabled((controller.scene?.shots.count ?? 0) < 2)
                    }
                }
            }
        }
    }

    private func header(_ title: String, add: @escaping () -> Void) -> some View {
        HStack {
            Text(title).font(.system(size: 11.5, weight: .bold)).foregroundStyle(Theme.muted)
            Spacer()
            Button(action: add) {
                Image(systemName: "plus").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.text)
                    .frame(width: 24, height: 24).background(Color.white.opacity(0.12), in: Circle())
            }
            .buttonStyle(BouncyButtonStyle())
        }
    }

    func framing(_ f: BlockingScene.Framing) -> String { BlockingPreview.title(f, job) }

    // MARK: The picked thing

    @ViewBuilder private var inspector: some View {
        switch controller.picked {
        case .object(let id):
            if let o = controller.scene?.objects.first(where: { $0.id == id }) { panel { thing(o) } }
        case .camera:
            if let shot = controller.shot, let view = controller.view { panel { camera(shot, view) } }
        case nil:
            EmptyView()
        }
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 8) { content() }.padding(11)
        }
        .frame(maxHeight: 440)
        .fixedSize(horizontal: false, vertical: true)
        .glassBar(16)
    }

    private func name(_ text: String, set: @escaping (String) -> Void) -> some View {
        TextField("", text: Binding(get: { text }, set: set))
            .textFieldStyle(.plain).font(.system(size: 13.5, weight: .bold)).foregroundStyle(Theme.text)
            .padding(.horizontal, 9).frame(height: 30)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder private func camera(_ shot: BlockingScene.Shot, _ view: BlockingScene.Key) -> some View {
        name(shot.name) { v in controller.updateShot { $0.name = v } }
        if let target = shot.target.flatMap({ id in controller.scene?.objects.first { $0.id == id } }) {
            HStack(spacing: 6) {
                Image(systemName: "scope").foregroundStyle(Color(nsColor: BlockingController.colour(target.color)))
                Text(job.t("Следит за: \(target.name)", "Follows: \(target.name)", "Suit : \(target.name)")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 0)
                Button { controller.updateShot { $0.target = nil; $0.framing = .free } } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.text).frame(width: 20, height: 20).background(Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain).help(job.t("Отвязать камеру", "Let go of them", "Détacher la caméra"))
            }
        } else {
            Text(job.t("Потяни белую точку на персонажа — камера будет следить за ним.", "Drag the white point onto a person and the camera follows them.", "Glissez le point blanc sur une personne : la caméra la suivra."))
                .font(.system(size: 11)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
        row(job.t("Высота камеры", "Camera height", "Hauteur de la caméra"), view.y, 0.1...3.5, "%.2f м") { v in controller.setCamera { $0.y = (v * 100).rounded() / 100 } }
        lines(shot)
        if shot.target == nil {
            row(job.t("Поворот", "Turn", "Rotation"), view.turn, -180...180, "%.0f°") { v in controller.setCamera { $0.turn = v.rounded() } }
            row(job.t("Наклон", "Tilt", "Inclinaison"), view.tilt, -60...60, "%.0f°") { v in controller.setCamera { $0.tilt = v.rounded() } }
        }
        if shot.framing == .free || shot.target == nil {
            row(job.t("Угол обзора", "Field of view", "Champ de vision"), view.fov, 8...90, "%.0f°") { v in controller.setCamera { $0.fov = v.rounded() } }
        }
    }

    /// What is said in the shot: who and what — the captions of the edit made from the 3D shots.
    @ViewBuilder private func lines(_ shot: BlockingScene.Shot) -> some View {
        let people = controller.scene?.people ?? []
        Text(job.t("Реплики", "Lines", "Répliques")).font(.system(size: 11.5, weight: .bold)).foregroundStyle(Theme.muted).padding(.top, 2)
        ForEach(shot.lines) { line in
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Menu {
                        ForEach(people) { p in Button(p.name) { controller.updateShot { s in if let i = s.lines.firstIndex(where: { $0.id == line.id }) { s.lines[i].who = p.id } } } }
                        Button(job.t("Диктор", "Narrator", "Narrateur")) { controller.updateShot { s in if let i = s.lines.firstIndex(where: { $0.id == line.id }) { s.lines[i].who = nil } } }
                    } label: {
                        let who = people.first { $0.id == line.who }
                        Text(who?.name ?? job.t("Диктор", "Narrator", "Narrateur")).font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(who.map { Color(nsColor: BlockingController.colour($0.color)) } ?? Theme.text)
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    Spacer(minLength: 0)
                    Button { controller.updateShot { $0.lines.removeAll { $0.id == line.id } } } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.muted).frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                }
                TextField("", text: Binding(get: { line.text }, set: { v in controller.updateShot { s in if let i = s.lines.firstIndex(where: { $0.id == line.id }) { s.lines[i].text = v } } }),
                          prompt: Text(job.t("Что говорит", "What they say", "Ce qui est dit")).foregroundStyle(Color.white.opacity(0.4)), axis: .vertical)
                    .textFieldStyle(.plain).font(.system(size: 12)).foregroundStyle(Theme.text).lineLimit(1...4)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        HStack(spacing: 8) {
            Pill(job.t("Реплика", "Line", "Réplique"), icon: "plus") {
                controller.updateShot { $0.lines.append(BlockingScene.Line(who: $0.lines.last?.who ?? $0.target ?? people.first?.id)) }
            }
            if shot.speech > shot.duration + 0.05 {
                Pill(String(format: job.t("Длина %.1f с", "Make it %.1f s", "Durée %.1f s"), (shot.speech * 2).rounded(.up) / 2), icon: "arrow.left.and.right") {
                    controller.updateShot { $0.duration = ($0.speech * 2).rounded(.up) / 2 }
                }
                .help(job.t("Реплики не помещаются в длину шота — удлинить шот под текст", "The lines don't fit the shot — lengthen it to the text", "Les répliques dépassent le plan — l’allonger au texte"))
            }
        }
    }

    @ViewBuilder private func thing(_ o: BlockingScene.Object) -> some View {
        name(o.name) { v in controller.update(o.id) { $0.name = v } }
        row(job.t("Поворот", "Turn", "Rotation"), o.turn, -180...180, "%.0f°") { v in controller.update(o.id) { $0.turn = v.rounded() } }
        if o.kind == .person {
            choice(job.t("Поза", "Pose", "Pose"), BlockingScene.Pose.allCases.map { ($0.rawValue, poseName($0)) }, (o.pose ?? .stand).rawValue) { v in
                controller.update(o.id) { $0.pose = BlockingScene.Pose(rawValue: v) }
            }
            clothes(o)
            row(job.t("Рост", "Height", "Taille"), o.h, 1.2...2.1, "%.2f м") { v in controller.update(o.id) { $0.h = (v * 100).rounded() / 100 } }
            choice(job.t("Кто", "Who", "Qui"), [("female", job.t("Женщина", "Woman", "Femme")), ("male", job.t("Мужчина", "Man", "Homme"))], o.model ?? "female") { v in
                controller.update(o.id) { $0.model = v }
            }
            choice(job.t("Кожа", "Skin", "Peau"), [("light", job.t("Светлая", "Light", "Claire")), ("dark", job.t("Тёмная", "Dark", "Foncée")),
                                                     ("mannequin", job.t("Манекен", "Mannequin", "Mannequin"))], o.skin ?? "light") { v in
                controller.update(o.id) { $0.skin = v }
            }
            tones(["#F6DCC8", "#EBC4A4", "#DDAA82", "#C68E63", "#A66E48", "#7F5133", "#5A3823", "#3B2416"],
                  (o.skin ?? "").hasPrefix("#") ? o.skin! : (o.skin == "dark" ? "#A66E48" : "#DDAA82")) { v in controller.update(o.id) { $0.skin = v } }
            choice(job.t("Причёска", "Hair", "Coiffure"), BlockingController.hairstyles.map { ($0, hairName($0)) }, o.hair ?? "") { v in
                controller.update(o.id) { $0.hair = v }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(job.t("Цвет волос", "Hair colour", "Couleur des cheveux")).font(.system(size: 11.5)).foregroundStyle(Theme.muted)
                tones(["#F1E6C8", "#D9B36A", "#A8703A", "#6B4423", "#2E2019", "#111111", "#A4402A", "#C9CCD1"], o.hairColor ?? "") { v in
                    controller.update(o.id) { $0.hairColor = v }
                }
            }
        } else {
            row(job.t("Над полом", "Above the floor", "Au-dessus du sol"), o.y, 0...3.5, "%.2f м") { v in controller.update(o.id) { $0.y = v } }
            row(job.t("Ширина", "Width", "Largeur"), o.w, 0.05...8, "%.2f м") { v in controller.update(o.id) { $0.w = v; if o.kind != .box && o.kind != .wall { $0.d = v } } }
            if o.kind != .sphere { row(job.t("Высота", "Height", "Hauteur"), o.h, 0.05...4, "%.2f м") { v in controller.update(o.id) { $0.h = v } } }
            if o.kind == .box || o.kind == .wall { row(job.t("Глубина", "Depth", "Profondeur"), o.d, 0.02...8, "%.2f м") { v in controller.update(o.id) { $0.d = v } } }
        }
        swatches(o)
        HStack(spacing: 8) {
            Pill(job.t("Копия", "Duplicate", "Dupliquer"), icon: "plus.square.on.square") { controller.duplicate(o.id) }
            Pill(job.t("Удалить", "Delete", "Supprimer"), icon: "trash", destructive: true) { controller.delete(o.id) }
        }
    }

    // MARK: Clothes by measures

    /// A person's clothes: ready outfits to start from, then each piece with its own measures.
    @ViewBuilder private func clothes(_ o: BlockingScene.Object) -> some View {
        let wear = o.clothes ?? BlockingScene.Wear()
        let set: ((inout BlockingScene.Wear) -> Void) -> Void = { change in
            var w = wear
            change(&w)
            controller.update(o.id) { $0.wear = w; $0.outfit = nil }
        }
        let current = BlockingScene.Wear.presets.first { $0.wear == wear }?.id ?? (wear.isEmpty ? "none" : "")
        choice(job.t("Одежда", "Clothes", "Vêtements"), BlockingScene.Wear.presets.map { ($0.id, presetName($0.id)) } + [("none", job.t("Без одежды", "None", "Aucun"))], current) { id in
            let preset = BlockingScene.Wear.presets.first { $0.id == id }?.wear ?? BlockingScene.Wear()
            controller.update(o.id) { $0.wear = preset; $0.outfit = nil }
        }
        piece("top", job.t("Верх", "Top", "Haut"), wear.top != nil) { on in set { $0.top = on ? BlockingScene.Wear.Top() : nil } } content: {
            if let t = wear.top {
                cloth(t.color) { v in set { $0.top?.color = v } }
                measure(job.t("Рукав", "Sleeve", "Manche"), t.sleeve, sleeveName(t.sleeve)) { v in set { $0.top?.sleeve = v } }
                measure(job.t("Вырез", "Neck", "Col"), t.neck, t.neck < 0.12 ? job.t("под горло", "high", "montant") : t.neck < 0.38 ? job.t("круглый", "round", "rond")
                        : t.neck < 0.7 ? job.t("открытый", "open", "ouvert") : job.t("глубокий", "deep", "profond")) { v in set { $0.top?.neck = v } }
                if t.neck > 0.3 {
                    choice("", [("0", job.t("Округлый", "Scoop", "Arrondi")), ("1", job.t("V-образный", "V neck", "En V"))], t.vee ? "1" : "0") { v in set { $0.top?.vee = v == "1" } }
                }
                measure(job.t("Длина", "Length", "Longueur"), t.length, t.length < 0.25 ? job.t("короткий", "cropped", "court") : t.length < 0.6 ? job.t("до талии", "to the waist", "à la taille")
                        : job.t("на бёдра", "over the hips", "sur les hanches")) { v in set { $0.top?.length = v } }
            }
        }
        piece("bottom", job.t("Низ", "Bottom", "Bas"), wear.bottom != nil) { on in set { $0.bottom = on ? BlockingScene.Wear.Bottom() : nil } } content: {
            if let b = wear.bottom {
                choice("", [("0", job.t("Брюки", "Trousers", "Pantalon")), ("1", job.t("Юбка", "Skirt", "Jupe"))], b.skirt ? "1" : "0") { v in
                    set { $0.bottom?.skirt = v == "1"; $0.bottom?.length = v == "1" ? 0.32 : 1 }
                }
                cloth(b.color) { v in set { $0.bottom?.color = v } }
                measure(job.t("Длина", "Length", "Longueur"), b.length, b.skirt
                        ? (b.length < 0.2 ? job.t("мини", "mini", "mini") : b.length < 0.42 ? job.t("до колена", "to the knee", "au genou") : b.length < 0.8 ? job.t("миди", "midi", "midi") : job.t("в пол", "to the floor", "longue"))
                        : (b.length < 0.08 ? job.t("трусы", "briefs", "slip") : b.length < 0.32 ? job.t("шорты", "shorts", "short") : b.length < 0.6 ? job.t("до колена", "to the knee", "au genou")
                           : b.length < 0.9 ? job.t("капри", "capri", "corsaire") : job.t("до щиколотки", "to the ankle", "à la cheville"))) { v in set { $0.bottom?.length = v } }
                measure(job.t("Посадка", "Rise", "Taille"), b.rise, b.rise < 0.3 ? job.t("низкая", "low", "basse") : b.rise < 0.7 ? job.t("на талии", "at the waist", "à la taille")
                        : job.t("высокая", "high", "haute")) { v in set { $0.bottom?.rise = v } }
                if b.skirt {
                    measure(job.t("Ширина", "Width", "Ampleur"), b.flare, b.flare < 0.25 ? job.t("прямая", "straight", "droite") : b.flare < 0.7 ? job.t("трапеция", "A-line", "trapèze")
                            : job.t("пышная", "full", "ample")) { v in set { $0.bottom?.flare = v } }
                }
            }
        }
        piece("layer", job.t("Накидка", "Layer", "Par-dessus"), wear.layer != nil) { on in set { $0.layer = on ? BlockingScene.Wear.Layer() : nil } } content: {
            if let l = wear.layer {
                cloth(l.color) { v in set { $0.layer?.color = v } }
                measure(job.t("Рукав", "Sleeve", "Manche"), l.sleeve, sleeveName(l.sleeve)) { v in set { $0.layer?.sleeve = v } }
                measure(job.t("Длина", "Length", "Longueur"), l.length, l.length < 0.1 ? job.t("до талии", "to the waist", "à la taille") : l.length < 0.3 ? job.t("на бёдра", "over the hips", "sur les hanches")
                        : l.length < 0.52 ? job.t("до середины бедра", "mid-thigh", "mi-cuisse") : l.length < 0.75 ? job.t("до колена", "to the knee", "au genou")
                        : l.length < 0.92 ? job.t("до икр", "to the calf", "au mollet") : job.t("в пол", "to the ankle", "à la cheville")) { v in set { $0.layer?.length = v } }
                measure(job.t("Распах", "Open", "Ouverture"), l.open, l.open < 0.05 ? job.t("застёгнута", "closed", "fermé") : l.open < 0.6 ? job.t("приоткрыта", "a little", "entrouvert")
                        : job.t("нараспашку", "wide", "grand ouvert")) { v in set { $0.layer?.open = v } }
            }
        }
        piece("shoes", job.t("Обувь", "Shoes", "Chaussures"), wear.shoes != nil) { on in set { $0.shoes = on ? BlockingScene.Wear.Shoes() : nil } } content: {
            if let sh = wear.shoes {
                cloth(sh.color) { v in set { $0.shoes?.color = v } }
                measure(job.t("Высота", "Height", "Hauteur"), sh.height, sh.height < 0.15 ? job.t("туфли", "shoes", "chaussures") : sh.height < 0.6 ? job.t("ботинки", "ankle boots", "bottines")
                        : job.t("сапоги", "boots", "bottes")) { v in set { $0.shoes?.height = v } }
            }
        }
    }

    private func sleeveName(_ v: Double) -> String {
        v < 0.04 ? job.t("без рукавов", "none", "sans") : v < 0.38 ? job.t("короткий", "short", "courte") : v < 0.62 ? job.t("до локтя", "to the elbow", "au coude")
            : v < 0.9 ? job.t("три четверти", "three-quarter", "trois-quarts") : job.t("длинный", "long", "longue")
    }

    private func presetName(_ id: String) -> String {
        switch id {
        case "tee": return job.t("Футболка", "Tee", "T-shirt")
        case "shirt": return job.t("Длинный рукав", "Long sleeves", "Manches longues")
        case "tank": return job.t("Майка", "Tank", "Débardeur")
        case "sweater": return job.t("Свитер", "Sweater", "Pull")
        case "blouse": return job.t("Блузка и юбка", "Blouse and skirt", "Chemisier et jupe")
        case "dress": return job.t("Платье", "Dress", "Robe")
        case "cardigan": return job.t("Кардиган", "Cardigan", "Gilet")
        case "jacket": return job.t("Пиджак", "Jacket", "Veste")
        case "robe": return job.t("Халат", "Robe", "Peignoir")
        case "coat": return job.t("Пальто", "Coat", "Manteau")
        default: return job.t("Шорты", "Shorts", "Short")
        }
    }

    /// One piece of clothing: its name, whether it is worn, and (opened) its measures.
    @ViewBuilder private func piece<Content: View>(_ id: String, _ title: String, _ worn: Bool, wear: @escaping (Bool) -> Void, @ViewBuilder content: () -> Content) -> some View {
        let open = worn && openPieces.contains(id)
        HStack(spacing: 6) {
            Button {
                if !worn { wear(true); openPieces.insert(id) } else if open { openPieces.remove(id) } else { openPieces.insert(id) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).frame(width: 10)
                    Text(title).font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(worn ? Theme.text : Theme.muted).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("", isOn: Binding(get: { worn }, set: { on in wear(on); if on { openPieces.insert(id) } })).labelsHidden().toggleStyle(.switch).controlSize(.mini)
        }
        .padding(.top, 3)
        if open {
            VStack(alignment: .leading, spacing: 7) { content() }
                .padding(.leading, 9).padding(.bottom, 2)
        }
    }

    /// A measure from 0 to 1 with its plain name ("три четверти") beside it.
    private func measure(_ title: String, _ value: Double, _ word: String, set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(title).font(.system(size: 11.5)).foregroundStyle(Theme.muted)
                Spacer()
                Text(word).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.text)
            }
            Slider(value: Binding(get: { min(1, max(0, value)) }, set: { set(($0 * 100).rounded() / 100) }), in: 0...1).controlSize(.small).tint(.white)
        }
    }

    /// A row of cloth colours and, at its end, any colour at all.
    private func cloth(_ value: String, set: @escaping (String) -> Void) -> some View {
        tones(["#FFFFFF", "#E9E2D7", "#1F1F24", "#2F3B52", "#3F5F7F", "#7A8B6F", "#B5533C", "#C9A26B"], value, set: set)
    }

    /// A row of ready colours and, at its end, any colour at all.
    private func tones(_ colours: [String], _ value: String, set: @escaping (String) -> Void) -> some View {
        HStack(spacing: 5) {
            ForEach(colours, id: \.self) { hex in
                Button { set(hex) } label: {
                    Circle().fill(Color(nsColor: BlockingController.colour(hex))).frame(width: 17, height: 17)
                        .overlay(Circle().stroke(Color.white, lineWidth: value.uppercased() == hex ? 2 : 0.5).opacity(value.uppercased() == hex ? 1 : 0.4))
                }
                .buttonStyle(.plain)
            }
            ColorPicker("", selection: Binding(get: { Color(nsColor: BlockingController.colour(value)) }, set: { set(BlockingController.hex($0)) }), supportsOpacity: false)
                .labelsHidden().frame(width: 26, height: 18)
                .help(job.t("Любой цвет", "Any colour", "Toute couleur"))
        }
    }

    private func poseName(_ pose: BlockingScene.Pose) -> String {
        switch pose {
        case .stand: return job.t("Стоит", "Standing", "Debout")
        case .sit: return job.t("Сидит", "Sitting", "Assis")
        case .walk: return job.t("Идёт", "Walking", "Marche")
        case .crossed: return job.t("Руки на груди", "Arms crossed", "Bras croisés")
        case .toFace: return job.t("Рука к губам", "Hand to lips", "Main aux lèvres")
        case .holdOut: return job.t("Протягивает руку", "Holding out", "Tend la main")
        case .phone: return job.t("С телефоном", "With a phone", "Au téléphone")
        case .lie: return job.t("Лежит", "Lying", "Allongé")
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
            if !title.isEmpty { Text(title).font(.system(size: 11.5)).foregroundStyle(Theme.muted) }
            FlowRow(spacing: 5) {
                ForEach(options, id: \.0) { option in
                    let on = option.0 == value
                    Button { set(option.0) } label: {
                        Text(option.1).font(.system(size: 11.5, weight: .semibold)).padding(.horizontal, 9).frame(height: 26)
                            .foregroundStyle(on ? Color.black : Theme.text)
                            .background(on ? Color.white : Color.white.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func swatches(_ o: BlockingScene.Object) -> some View {
        let colours = BlockingScene.palette + ["#9AA3AD", "#C9CED4", "#5B6470", "#E8D9C3"]
        return HStack(spacing: 6) {
            ForEach(colours, id: \.self) { hex in
                Button { controller.update(o.id) { $0.color = hex } } label: {
                    Circle().fill(Color(nsColor: BlockingController.colour(hex))).frame(width: 17, height: 17)
                        .overlay(Circle().stroke(Color.white, lineWidth: o.color == hex ? 2 : 0))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - The shot's little timeline

/// Along the bottom of the 3D editor: play the shot, drag the playhead, and the camera's keys as diamonds — add one where
/// the playhead stands (or just move the camera there), drag one to another moment, take one away.
private struct ShotTimeline: View {
    @ObservedObject var job: Job
    @ObservedObject var controller: BlockingController

    var body: some View {
        let shot = controller.shot
        let duration = max(0.5, shot?.duration ?? 4)
        HStack(spacing: 10) {
            Button { controller.togglePlay() } label: {
                Image(systemName: controller.playing ? "pause.fill" : "play.fill").font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.black).frame(width: 38, height: 38).background(Color.white, in: Circle())
            }
            .buttonStyle(BouncyButtonStyle())
            .help(job.t("Проиграть движение камеры (пробел)", "Play the camera's move (space)", "Lire le mouvement de la caméra (espace)"))
            Text(String(format: "%.1f / %.1f с", controller.time, duration)).font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(Theme.text).frame(width: 84, alignment: .leading)
            GeometryReader { proxy in
                let w = max(1, proxy.size.width - 16)
                let x: (Double) -> CGFloat = { t in 8 + CGFloat(t / duration) * w }
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.07))
                    ForEach(0...Int(duration.rounded(.down)), id: \.self) { s in
                        Rectangle().fill(Color.white.opacity(0.25)).frame(width: 1, height: 9).offset(x: x(Double(s)), y: 0)
                        Text("\(s)").font(.system(size: 9.5).monospacedDigit()).foregroundStyle(Theme.muted).offset(x: x(Double(s)) + 3, y: 1)
                    }
                    // the stretch the camera moves over
                    if let keys = shot?.keys, keys.count > 1, let a = keys.first, let b = keys.last {
                        Capsule().fill(Color(nsColor: BlockingController.cameraColour).opacity(0.35))
                            .frame(width: max(2, x(b.t) - x(a.t)), height: 4).offset(x: x(a.t), y: proxy.size.height - 17)
                    }
                    Rectangle().fill(Color.white).frame(width: 2, height: proxy.size.height).offset(x: x(controller.time) - 1)
                    ForEach(Array((shot?.keys ?? []).enumerated()), id: \.offset) { k, key in
                        let on = abs(key.t - controller.time) < 0.04
                        Rectangle().fill(Color(nsColor: BlockingController.cameraColour))
                            .frame(width: 11, height: 11).rotationEffect(.degrees(45))
                            .overlay(Rectangle().stroke(Color.white, lineWidth: on ? 2 : 0).rotationEffect(.degrees(45)))
                            .contentShape(Rectangle().inset(by: -6))
                            .offset(x: x(key.t) - 5.5, y: proxy.size.height - 20.5)
                            .highPriorityGesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("shot-track"))
                                .onChanged { g in let t = Double((g.location.x - 8) / w) * duration; controller.moveKey(k, to: t); controller.seek(min(duration, max(0, (t * 30).rounded() / 30))) })
                            .onTapGesture { controller.seek(key.t) }
                            .help(job.t("Ключ камеры — тяни по времени", "A camera key — drag it in time", "Clé de caméra — glissez-la dans le temps"))
                    }
                }
                .coordinateSpace(name: "shot-track")
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { g in
                    controller.stop()
                    controller.seek(Double((g.location.x - 8) / w) * duration)
                })
            }
            let onKey = shot?.key(at: controller.time) != nil
            small(onKey ? "diamond.fill" : "diamond", job.t(onKey ? "Ключ есть" : "Ключ", onKey ? "Key set" : "Key", onKey ? "Clé posée" : "Clé")) { controller.addKey() }
                .disabled(onKey)
                .help(job.t("Поставить ключ камеры здесь. Можно и просто подвинуть камеру в этот момент — ключ появится сам.", "Set a camera key here. Or just move the camera at this moment — the key appears by itself.", "Poser une clé ici. Ou déplacez simplement la caméra à cet instant — la clé apparaît d’elle-même."))
            small("minus.diamond", job.t("Убрать", "Remove", "Retirer")) { controller.removeKey() }
                .disabled(!onKey || (shot?.keys.count ?? 0) < 2)
            HStack(spacing: 4) {
                step("minus") { controller.updateShot { shot in
                    shot.duration = max(1, shot.duration - 0.5)
                    for k in shot.keys.indices { shot.keys[k].t = min(shot.keys[k].t, shot.duration) }
                }
                controller.seek(controller.time) }
                Text(String(format: "%.1f с", duration)).font(.system(size: 11.5, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.text).frame(width: 40)
                step("plus") { controller.updateShot { $0.duration = min(30, $0.duration + 0.5) } }
            }
            .help(job.t("Длина шота", "The shot's length", "Durée du plan"))
        }
    }

    private func small(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.text)
                .padding(.horizontal, 10).frame(height: 32)
                .background(Theme.rowFill, in: Capsule()).overlay(Capsule().stroke(Theme.rowStroke, lineWidth: 1))
        }
        .buttonStyle(BouncyButtonStyle())
    }

    private func step(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.text)
                .frame(width: 24, height: 24).background(Color.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(BouncyButtonStyle())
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

// MARK: - In the preview

/// The preview while the 3D stage is open: the scene through the shot's camera at the playhead, how tight it frames, and
/// the button that takes its picture.
struct BlockingPreview: View {
    @ObservedObject var job: Job
    @ObservedObject var controller: BlockingController

    @MainActor static func title(_ f: BlockingScene.Framing, _ job: Job) -> String {
        switch f {
        case .wide: return job.t("Общий", "Wide", "Large")
        case .medium: return job.t("Портрет", "Medium", "Portrait")
        case .close: return job.t("Лицо", "Close-up", "Gros plan")
        case .free: return job.t("Свободно", "Free", "Libre")
        }
    }

    var body: some View {
        ZStack {
            Color.black
            BlockingCameraView(controller: controller)
            VStack(spacing: 8) {
                if let scene = controller.scene, let shot = controller.shot {
                    Label("\(scene.name) · \(shot.name)", systemImage: "video.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 14).frame(height: 34).glassBar(17).padding(.top, 12)
                }
                Spacer()
                // how tight: the whole figure, chest up, the face — or as the camera is set by hand
                HStack(spacing: 2) {
                    ForEach(BlockingScene.Framing.allCases, id: \.self) { f in
                        let on = controller.shot?.framing == f
                        Button { controller.setFraming(f) } label: {
                            Text(Self.title(f, job)).font(.system(size: 12, weight: on ? .bold : .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                                .foregroundStyle(on ? Color.black : Theme.text)
                                .padding(.horizontal, 8).frame(maxWidth: .infinity).frame(height: 32)
                                .background { if on { Capsule().fill(Color.white) } }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4).glassBar(20).padding(.horizontal, 12)
                Button {
                    if let url = controller.takeShot() {
                        job.show(job.t("Снимок сохранён: \(url.lastPathComponent)", "Picture saved: \(url.lastPathComponent)", "Image enregistrée : \(url.lastPathComponent)"), isError: false)
                    }
                } label: {
                    Label(job.t("Снимок из камеры", "Take a picture", "Prendre une image"), systemImage: "camera.fill")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                        .padding(.horizontal, 16).frame(height: 40).glassBar(20)
                }
                .buttonStyle(BouncyButtonStyle())
                .help(job.t("Сохраняет кадр этого шота в папку ролика — для промптов сессий", "Saves this shot's frame into the ad's folder — for the sessions' prompts", "Enregistre l’image de ce plan dans le dossier de la pub — pour les prompts des sessions"))
                .padding(.bottom, 12)
            }
        }
    }
}
