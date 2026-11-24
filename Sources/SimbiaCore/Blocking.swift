import Foundation

/// The 3D stage of an ad's pipeline: a location roughed out of simple shapes, people standing in it and the cameras that
/// look at them — moved about by the person in the app's 3D editor. Kept in the ad's folder:
///
///     <workspace>/Pipeline/<ad>/blocking/scene.json     the scene (metres, y up; a turn is degrees about the vertical)
///     <workspace>/Pipeline/<ad>/blocking/shots/*.png    pictures taken from its cameras, for the sessions' prompts
public struct BlockingScene: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case box, cylinder, sphere, wall, person, camera }

    public struct Object: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var kind: Kind
        public var name: String
        /// Where it stands on the floor (x right, z towards the viewer) and how high its base is; for a camera, its eye.
        public var x: Double
        public var y: Double
        public var z: Double
        /// Degrees about the vertical; for a camera, where it looks (0 = towards −z).
        public var turn: Double
        /// A camera's tilt, degrees (up is positive).
        public var tilt: Double
        /// Size in metres: width, height, depth. A person: `h` is their height.
        public var w: Double
        public var h: Double
        public var d: Double
        /// "#RRGGBB"; a person's clothes are not coloured — the label above them is.
        public var color: String
        /// A person: "female" or "male", "light" or "dark", and the hairstyle's file name ("Hair_Long"), "" = none.
        public var model: String?
        public var skin: String?
        public var hair: String?
        /// A camera's field of view, degrees (vertical).
        public var fov: Double?

        public init(id: String, kind: Kind, name: String, x: Double = 0, y: Double = 0, z: Double = 0, turn: Double = 0, tilt: Double = 0,
                    w: Double = 1, h: Double = 1, d: Double = 1, color: String = "#9AA3AD", model: String? = nil, skin: String? = nil,
                    hair: String? = nil, fov: Double? = nil) {
            self.id = id; self.kind = kind; self.name = name; self.x = x; self.y = y; self.z = z; self.turn = turn; self.tilt = tilt
            self.w = w; self.h = h; self.d = d; self.color = color; self.model = model; self.skin = skin; self.hair = hair; self.fov = fov
        }
    }

    public var objects: [Object] = []
    /// The camera the preview looks through.
    public var camera: String?
    /// The floor's side, metres.
    public var floor = 12.0

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        objects = try c.decodeIfPresent([Object].self, forKey: .objects) ?? []
        camera = try c.decodeIfPresent(String.self, forKey: .camera)
        floor = try c.decodeIfPresent(Double.self, forKey: .floor) ?? 12
    }

    public var cameras: [Object] { objects.filter { $0.kind == .camera } }
    public var activeCamera: Object? { cameras.first { $0.id == camera } ?? cameras.first }

    /// A new object of a kind, with a name of its own ("Куб 2") and a usual size, standing at `x`, `z`.
    public mutating func add(_ kind: Kind, named base: String, x: Double = 0, z: Double = 0, model: String? = nil) -> Object {
        let count = objects.filter { $0.kind == kind && (kind != .person || $0.model == model) }.count
        var o = Object(id: Project.newID("o"), kind: kind, name: count == 0 ? base : "\(base) \(count + 1)", x: x, z: z)
        switch kind {
        case .box: o.w = 1; o.h = 1; o.d = 1
        case .cylinder: o.w = 0.6; o.h = 1; o.d = 0.6
        case .sphere: o.w = 0.6; o.h = 0.6; o.d = 0.6
        case .wall: o.w = 4; o.h = 2.6; o.d = 0.12; o.color = "#C9CED4"
        case .person:
            o.model = model ?? "female"; o.skin = "light"; o.hair = o.model == "male" ? "Hair_SimpleParted" : "Hair_Long"
            o.h = o.model == "male" ? 1.80 : 1.68; o.w = 0.5; o.d = 0.3
            o.color = Self.palette[objects.filter { $0.kind == .person }.count % Self.palette.count]
        case .camera:
            o.y = 1.5; o.z = z == 0 ? 4 : z; o.fov = 40; o.color = "#FFB52E"
        }
        objects.append(o)
        if kind == .camera, camera == nil { camera = o.id }
        return o
    }

    /// People's label colours, one after another.
    public static let palette = ["#FF6B5C", "#4DA3FF", "#4DD98A", "#C77DFF", "#FFC145", "#3DD6D0"]

    // MARK: Files

    public static func folder(root: URL, ad: String) -> URL {
        Pipeline.folder(root: root, ad: ad).appending(path: "blocking", directoryHint: .isDirectory)
    }

    public static func load(root: URL, ad: String) -> BlockingScene? {
        guard let data = try? Data(contentsOf: folder(root: root, ad: ad).appending(path: "scene.json")) else { return nil }
        return try? JSONDecoder().decode(BlockingScene.self, from: data)
    }

    public func save(root: URL, ad: String) throws {
        let dir = Self.folder(root: root, ad: ad)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: dir.appending(path: "scene.json"), options: .atomic)
    }

    /// A first scene to start from: a floor, a camera in front and two people.
    public static func starter(female: String, male: String, camera: String) -> BlockingScene {
        var s = BlockingScene()
        _ = s.add(.camera, named: camera, z: 4.5)
        _ = s.add(.person, named: female, x: -0.5, z: 0, model: "female")
        _ = s.add(.person, named: male, x: 0.6, z: -0.4, model: "male")
        return s
    }
}
