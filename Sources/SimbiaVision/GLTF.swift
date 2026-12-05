import AppKit
import SceneKit

/// A glTF 2.0 model (a .gltf with its .bin beside it) as SceneKit nodes — the little of the format the low-poly people
/// need: triangle meshes with positions, normals and one set of texture coordinates, and each material's base colour
/// picture; and its skeleton, so a figure's bones can be turned (the nodes keep the bones' names: "upperarm_l", "Head").
enum GLTF {
    private struct File: Decodable {
        struct Buffer: Decodable { let uri: String?; let byteLength: Int }
        struct View: Decodable { let buffer: Int; let byteOffset: Int?; let byteLength: Int; let byteStride: Int? }
        struct Accessor: Decodable { let bufferView: Int?; let byteOffset: Int?; let componentType: Int; let count: Int; let type: String }
        struct Primitive: Decodable { let attributes: [String: Int]; let indices: Int?; let material: Int?; let mode: Int? }
        struct Mesh: Decodable { let name: String?; let primitives: [Primitive] }
        struct Texture: Decodable { let source: Int? }
        struct Image: Decodable { let uri: String? }
        struct Material: Decodable {
            struct PBR: Decodable {
                struct Ref: Decodable { let index: Int }
                let baseColorTexture: Ref?
                let baseColorFactor: [Double]?
            }
            let name: String?
            let pbrMetallicRoughness: PBR?
            let doubleSided: Bool?
        }
        struct Node: Decodable {
            let name: String?; let children: [Int]?; let mesh: Int?; let skin: Int?
            let translation: [Double]?; let rotation: [Double]?; let scale: [Double]?; let matrix: [Double]?
        }
        struct Skin: Decodable { let joints: [Int]; let inverseBindMatrices: Int? }
        struct Scene: Decodable { let nodes: [Int]? }
        let nodes: [Node]?
        let skins: [Skin]?
        let scenes: [Scene]?
        let scene: Int?
        let buffers: [Buffer]
        let bufferViews: [View]
        let accessors: [Accessor]
        let meshes: [Mesh]
        let materials: [Material]?
        let textures: [Texture]?
        let images: [Image]?
    }

    /// The model's meshes under one node. `picture`: replaces a material's base colour picture (by the material's name) —
    /// a person's other skin.
    @MainActor private static var pictures: [URL: NSImage] = [:]

    /// A mesh as the file has it, for whoever paints on its picture: every corner's place (the model at rest), its place
    /// on the picture (u right, v down, 0…1), the bone it mostly follows, and the triangles.
    struct Surface {
        let material: String
        let positions: [Float]
        let uvs: [Float]
        let bones: [String]
        let indices: [UInt32]
    }

    @MainActor static func load(_ url: URL, picture: (String) -> URL? = { _ in nil }, inspect: ((Surface) -> Void)? = nil) -> SCNNode? {
        guard let data = try? Data(contentsOf: url), let file = try? JSONDecoder().decode(File.self, from: data) else { return nil }
        let folder = url.deletingLastPathComponent()
        let buffers: [Data] = file.buffers.map { b in b.uri.flatMap { try? Data(contentsOf: folder.appending(path: $0)) } ?? Data() }

        /// An accessor's values as tightly packed floats (`width` per element).
        func floats(_ index: Int, width: Int) -> [Float]? {
            guard file.accessors.indices.contains(index) else { return nil }
            let a = file.accessors[index]
            guard a.componentType == 5126, let v = a.bufferView.map({ file.bufferViews[$0] }), buffers.indices.contains(v.buffer) else { return nil }
            let stride = max(v.byteStride ?? 0, width * 4), start = (v.byteOffset ?? 0) + (a.byteOffset ?? 0)
            let bytes = buffers[v.buffer]
            guard start + (a.count - 1) * stride + width * 4 <= bytes.count else { return nil }
            var out = [Float](repeating: 0, count: a.count * width)
            bytes.withUnsafeBytes { raw in
                for i in 0..<a.count {
                    for k in 0..<width { out[i * width + k] = raw.loadUnaligned(fromByteOffset: start + i * stride + k * 4, as: Float.self) }
                }
            }
            return out
        }

        func indices(_ index: Int) -> [UInt32]? {
            guard file.accessors.indices.contains(index) else { return nil }
            let a = file.accessors[index]
            guard let v = a.bufferView.map({ file.bufferViews[$0] }), buffers.indices.contains(v.buffer) else { return nil }
            let size = a.componentType == 5125 ? 4 : a.componentType == 5123 ? 2 : 1
            let start = (v.byteOffset ?? 0) + (a.byteOffset ?? 0), bytes = buffers[v.buffer]
            guard start + a.count * size <= bytes.count else { return nil }
            return bytes.withUnsafeBytes { raw in
                (0..<a.count).map { i in
                    switch size {
                    case 4: return raw.loadUnaligned(fromByteOffset: start + i * 4, as: UInt32.self)
                    case 2: return UInt32(raw.loadUnaligned(fromByteOffset: start + i * 2, as: UInt16.self))
                    default: return UInt32(raw[start + i])
                    }
                }
            }
        }

        func material(_ index: Int?) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .lambert
            m.diffuse.contents = NSColor(white: 0.75, alpha: 1)
            guard let index, let source = file.materials?[safe: index] else { return m }
            m.name = source.name
            m.isDoubleSided = source.doubleSided ?? false
            if let c = source.pbrMetallicRoughness?.baseColorFactor, c.count >= 3 { m.diffuse.contents = NSColor(red: c[0], green: c[1], blue: c[2], alpha: 1) }
            let own = source.pbrMetallicRoughness?.baseColorTexture.flatMap { file.textures?[safe: $0.index]?.source }
                .flatMap { file.images?[safe: $0]?.uri }.map { folder.appending(path: $0) }
            if let file = (source.name.flatMap(picture) ?? own), let image = pictures[file] ?? NSImage(contentsOf: file) {
                pictures[file] = image
                m.diffuse.contents = image
                m.diffuse.wrapS = .repeat; m.diffuse.wrapT = .repeat
            }
            return m
        }

        /// The bones each vertex follows (4 per vertex), as 16-bit numbers.
        func joints(_ index: Int) -> [UInt16]? {
            guard file.accessors.indices.contains(index) else { return nil }
            let a = file.accessors[index]
            guard let v = a.bufferView.map({ file.bufferViews[$0] }), buffers.indices.contains(v.buffer) else { return nil }
            let size = a.componentType == 5123 ? 2 : 1
            let stride = max(v.byteStride ?? 0, size * 4), start = (v.byteOffset ?? 0) + (a.byteOffset ?? 0), bytes = buffers[v.buffer]
            guard start + (a.count - 1) * stride + size * 4 <= bytes.count else { return nil }
            return bytes.withUnsafeBytes { raw in
                (0..<a.count * 4).map { n in
                    let at = start + (n / 4) * stride + (n % 4) * size
                    return size == 2 ? raw.loadUnaligned(fromByteOffset: at, as: UInt16.self) : UInt16(raw[at])
                }
            }
        }

        let jointNames: [String] = file.skins?.first?.joints.map { file.nodes?[safe: $0]?.name ?? "" } ?? []

        func geometries(_ mesh: File.Mesh) -> [(geometry: SCNGeometry, weights: SCNGeometrySource?, bones: SCNGeometrySource?)] {
            var out: [(SCNGeometry, SCNGeometrySource?, SCNGeometrySource?)] = []
            for p in mesh.primitives where (p.mode ?? 4) == 4 {
                guard let at = p.attributes["POSITION"], let positions = floats(at, width: 3) else { continue }
                var sources = [SCNGeometrySource(data: Data(bytes: positions, count: positions.count * 4), semantic: .vertex, vectorCount: positions.count / 3,
                                                 usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)]
                if let n = p.attributes["NORMAL"].flatMap({ floats($0, width: 3) }) {
                    sources.append(SCNGeometrySource(data: Data(bytes: n, count: n.count * 4), semantic: .normal, vectorCount: n.count / 3,
                                                     usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12))
                }
                if let uv = p.attributes["TEXCOORD_0"].flatMap({ floats($0, width: 2) }) {
                    sources.append(SCNGeometrySource(data: Data(bytes: uv, count: uv.count * 4), semantic: .texcoord, vectorCount: uv.count / 2,
                                                     usesFloatComponents: true, componentsPerVector: 2, bytesPerComponent: 4, dataOffset: 0, dataStride: 8))
                }
                let list = p.indices.flatMap(indices) ?? (0..<UInt32(positions.count / 3)).map { $0 }
                let element = SCNGeometryElement(data: Data(bytes: list, count: list.count * 4), primitiveType: .triangles,
                                                 primitiveCount: list.count / 3, bytesPerIndex: 4)
                let geometry = SCNGeometry(sources: sources, elements: [element])
                geometry.materials = [material(p.material)]
                var weights: SCNGeometrySource?, bones: SCNGeometrySource?
                if let inspect, let uv = p.attributes["TEXCOORD_0"].flatMap({ floats($0, width: 2) }),
                   let w = p.attributes["WEIGHTS_0"].flatMap({ floats($0, width: 4) }), let j = p.attributes["JOINTS_0"].flatMap(joints), w.count == j.count {
                    // the bone with the most say over each corner
                    let lead: [String] = (0..<(w.count / 4)).map { v in
                        let k = (0..<4).max { w[v * 4 + $0] < w[v * 4 + $1] } ?? 0
                        return jointNames[safe: Int(j[v * 4 + k])] ?? ""
                    }
                    inspect(Surface(material: file.materials?[safe: p.material ?? -1]?.name ?? "", positions: positions, uvs: uv, bones: lead, indices: list))
                }
                if let w = p.attributes["WEIGHTS_0"].flatMap({ floats($0, width: 4) }), let j = p.attributes["JOINTS_0"].flatMap(joints), w.count == j.count {
                    weights = SCNGeometrySource(data: Data(bytes: w, count: w.count * 4), semantic: .boneWeights, vectorCount: w.count / 4,
                                                usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
                    bones = SCNGeometrySource(data: Data(bytes: j, count: j.count * 2), semantic: .boneIndices, vectorCount: j.count / 4,
                                              usesFloatComponents: false, componentsPerVector: 4, bytesPerComponent: 2, dataOffset: 0, dataStride: 8)
                }
                out.append((geometry, weights, bones))
            }
            return out
        }

        let root = SCNNode()
        guard let described = file.nodes, !described.isEmpty else {              // meshes alone (a hairstyle)
            for mesh in file.meshes {
                for g in geometries(mesh) { let n = SCNNode(geometry: g.geometry); n.name = mesh.name; root.addChildNode(n) }
            }
            return root.childNodes.isEmpty ? nil : root
        }
        // the file's own nodes, with their places and names (the bones among them)
        let made: [SCNNode] = described.map { d in
            let n = SCNNode()
            n.name = d.name
            if let m = d.matrix, m.count == 16 {
                n.transform = SCNMatrix4(m11: m[0], m12: m[1], m13: m[2], m14: m[3], m21: m[4], m22: m[5], m23: m[6], m24: m[7],
                                         m31: m[8], m32: m[9], m33: m[10], m34: m[11], m41: m[12], m42: m[13], m43: m[14], m44: m[15])
            } else {
                if let t = d.translation, t.count == 3 { n.position = SCNVector3(t[0], t[1], t[2]) }
                if let r = d.rotation, r.count == 4 { n.orientation = SCNQuaternion(r[0], r[1], r[2], r[3]) }
                if let k = d.scale, k.count == 3 { n.scale = SCNVector3(k[0], k[1], k[2]) }
            }
            return n
        }
        var child = Set<Int>()
        for (i, d) in described.enumerated() { for c in d.children ?? [] where made.indices.contains(c) { made[i].addChildNode(made[c]); child.insert(c) } }
        let tops = file.scenes?[safe: file.scene ?? 0]?.nodes ?? made.indices.filter { !child.contains($0) }
        for t in tops where made.indices.contains(t) { root.addChildNode(made[t]) }
        for (i, d) in described.enumerated() {
            guard let m = d.mesh, file.meshes.indices.contains(m) else { continue }
            let skin = d.skin.flatMap { file.skins?[safe: $0] }
            for (k, g) in geometries(file.meshes[m]).enumerated() {
                let holder = k == 0 ? made[i] : { let extra = SCNNode(); extra.name = d.name; made[i].addChildNode(extra); return extra }()
                holder.geometry = g.geometry
                guard let skin, let weights = g.weights, let bones = g.bones,
                      let inverse = skin.inverseBindMatrices.flatMap({ floats($0, width: 16) }), inverse.count == skin.joints.count * 16 else { continue }
                let joints = skin.joints.compactMap { made[safe: $0] }
                guard joints.count == skin.joints.count else { continue }
                let binds: [NSValue] = (0..<joints.count).map { b in
                    let f = Array(inverse[(b * 16)..<(b * 16 + 16)]).map { CGFloat($0) }
                    return NSValue(scnMatrix4: SCNMatrix4(m11: f[0], m12: f[1], m13: f[2], m14: f[3], m21: f[4], m22: f[5], m23: f[6], m24: f[7],
                                                          m31: f[8], m32: f[9], m33: f[10], m34: f[11], m41: f[12], m42: f[13], m43: f[14], m44: f[15]))
                }
                let skinner = SCNSkinner(baseGeometry: g.geometry, bones: joints, boneInverseBindTransforms: binds, boneWeights: weights, boneIndices: bones)
                skinner.skeleton = joints.first
                holder.skinner = skinner
            }
        }
        return root
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
