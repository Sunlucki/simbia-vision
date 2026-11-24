import Foundation

/// The 3D stage of an ad's pipeline: each scene of the story is a location roughed out of simple shapes with people
/// standing in it, and each of its shots is a camera — where it stands, what it follows, how tight it frames, and how it
/// moves over the shot (keys). The person lays it out on a floor plan in the app's 3D editor.
///
///     <workspace>/Pipeline/<ad>/blocking/scene.json     the scenes and their shots (metres, y up; turns in degrees)
///     <workspace>/Pipeline/<ad>/blocking/shots/*.png    pictures taken from the shots' cameras, for the sessions' prompts
public struct BlockingScene: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case box, cylinder, sphere, wall, person, camera }

    /// A thing standing in a scene: a shape or a person. (`camera` is only read from the first files, where cameras were
    /// objects; they are shots now.)
    public struct Object: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var kind: Kind
        public var name: String
        /// Where it stands on the floor (x right, z towards the viewer) and how high its base is.
        public var x: Double
        public var y: Double
        public var z: Double
        /// Degrees about the vertical.
        public var turn: Double
        public var tilt: Double
        /// Size in metres: width, height, depth. A person: `h` is their height.
        public var w: Double
        public var h: Double
        public var d: Double
        /// "#RRGGBB"; a person's is the colour of their label and their mark on the plan.
        public var color: String
        /// A person: "female" or "male"; the skin — "light", "dark", "mannequin" or any colour "#RRGGBB"; the hairstyle's
        /// file name ("Hair_Long"), "" = none.
        public var model: String?
        public var skin: String?
        public var hair: String?
        /// The hair's (and brows') colour, "#RRGGBB"; nil = as drawn, silver.
        public var hairColor: String?
        /// A person's pose (`Pose`), nil = standing.
        public var pose: Pose?
        /// What they wear, piece by piece (`Wear`); nil = see `outfit`.
        public var wear: Wear?
        /// The first files' clothes: one of four outfits and its colours, "#RRGGBB" — read through `clothes`.
        public var outfit: Outfit?
        public var top: String?
        public var bottom: String?
        public var fov: Double?

        public init(id: String, kind: Kind, name: String, x: Double = 0, y: Double = 0, z: Double = 0, turn: Double = 0, tilt: Double = 0,
                    w: Double = 1, h: Double = 1, d: Double = 1, color: String = "#9AA3AD", model: String? = nil, skin: String? = nil,
                    hair: String? = nil, fov: Double? = nil) {
            self.id = id; self.kind = kind; self.name = name; self.x = x; self.y = y; self.z = z; self.turn = turn; self.tilt = tilt
            self.w = w; self.h = h; self.d = d; self.color = color; self.model = model; self.skin = skin; self.hair = hair; self.fov = fov
        }
    }

    /// How a person holds themselves.
    public enum Pose: String, Codable, Sendable, CaseIterable {
        case stand, sit, walk, crossed, toFace, holdOut, phone, lie
    }

    /// The first files' outfits (now `Wear`, by measures).
    public enum Outfit: String, Codable, Sendable, CaseIterable {
        /// A short-sleeved top and trousers.
        case tee
        /// A long-sleeved top and trousers.
        case shirt
        /// A short-sleeved dress to the knee.
        case dress
        /// A short-sleeved top and shorts.
        case shorts
        case none
    }

    /// A line said in a shot: who (a person of the scene, by id) and what.
    public struct Line: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var who: String?
        public var text: String

        public init(id: String = Project.newID("l"), who: String? = nil, text: String = "") { self.id = id; self.who = who; self.text = text }
    }

    /// How tight a shot frames the person its camera follows.
    public enum Framing: String, Codable, Sendable, CaseIterable {
        /// The whole figure.
        case wide
        /// Chest up.
        case medium
        /// The face.
        case close
        /// As the camera is set by hand.
        case free

        /// How much of the person's height the frame holds, and where on them it is centred (shares of their height).
        var hold: (span: Double, centre: Double)? {
            switch self {
            case .wide: return (1.18, 0.52)
            case .medium: return (0.46, 0.80)
            case .close: return (0.19, 0.925)
            case .free: return nil
            }
        }
    }

    /// The camera at one moment of a shot.
    public struct Key: Codable, Equatable, Sendable {
        /// Seconds from the shot's start.
        public var t: Double
        public var x: Double
        public var y: Double
        public var z: Double
        /// Where it looks: degrees about the vertical (0 = towards −z) and up or down. Not used while it follows someone.
        public var turn: Double
        public var tilt: Double
        /// Field of view, degrees (vertical). Not used while a framing sets it.
        public var fov: Double

        public init(t: Double = 0, x: Double = 0, y: Double = 1.5, z: Double = 4, turn: Double = 0, tilt: Double = 0, fov: Double = 40) {
            self.t = t; self.x = x; self.y = y; self.z = z; self.turn = turn; self.tilt = tilt; self.fov = fov
        }
    }

    /// One shot: a camera and how it moves.
    public struct Shot: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var name: String
        /// Seconds.
        public var duration: Double
        /// The person the camera keeps looking at (an object's id), or none.
        public var target: String?
        public var framing: Framing
        /// While it follows someone: how far off them it looks, degrees (the person moved in the frame by hand).
        public var lookX: Double
        public var lookY: Double
        /// What is said in the shot, in order — the captions of the edit made from the 3D shots.
        public var lines: [Line]
        /// In time order, at least one.
        public var keys: [Key]

        public init(id: String, name: String, duration: Double = 4, target: String? = nil, framing: Framing = .free, keys: [Key] = [Key()]) {
            self.id = id; self.name = name; self.duration = duration; self.target = target; self.framing = framing; self.keys = keys
            lookX = 0; lookY = 0; lines = []
        }

        /// How long the shot's lines take to say, seconds (about 2.6 words a second and a breath).
        public var speech: Double {
            let words = lines.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
            return words == 0 ? 0 : (Double(words) / 2.6 + 0.4 * Double(lines.count) + 0.2)
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
            duration = try c.decodeIfPresent(Double.self, forKey: .duration) ?? 4
            target = try c.decodeIfPresent(String.self, forKey: .target)
            framing = try c.decodeIfPresent(Framing.self, forKey: .framing) ?? .free
            lookX = try c.decodeIfPresent(Double.self, forKey: .lookX) ?? 0
            lookY = try c.decodeIfPresent(Double.self, forKey: .lookY) ?? 0
            lines = try c.decodeIfPresent([Line].self, forKey: .lines) ?? []
            keys = try c.decodeIfPresent([Key].self, forKey: .keys) ?? [Key()]
            if keys.isEmpty { keys = [Key()] }
        }

        /// Where the camera is `t` seconds in: between its keys, eased in and out of each.
        public func camera(at t: Double) -> Key {
            guard let first = keys.first else { return Key() }
            guard keys.count > 1, t > first.t else { return first }
            guard let k = keys.firstIndex(where: { $0.t >= t }) else { return keys[keys.count - 1] }
            let a = keys[k - 1], b = keys[k]
            let p = min(1, max(0, (t - a.t) / max(0.001, b.t - a.t)))
            let e = p * p * (3 - 2 * p)
            func mix(_ u: Double, _ v: Double) -> Double { u + (v - u) * e }
            // the shorter way round
            var turn = b.turn - a.turn
            while turn > 180 { turn -= 360 }; while turn < -180 { turn += 360 }
            return Key(t: t, x: mix(a.x, b.x), y: mix(a.y, b.y), z: mix(a.z, b.z), turn: a.turn + turn * e, tilt: mix(a.tilt, b.tilt), fov: mix(a.fov, b.fov))
        }

        /// The key at `t` (within a frame's length), if there is one.
        public func key(at t: Double) -> Int? { keys.firstIndex { abs($0.t - t) < 0.04 } }
    }

    /// A scene of the story: its location and people, and the shots taken in it.
    public struct Scene: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var name: String
        public var objects: [Object]
        public var shots: [Shot]
        /// The floor's side, metres.
        public var floor: Double

        public init(id: String, name: String, objects: [Object] = [], shots: [Shot] = [], floor: Double = 12) {
            self.id = id; self.name = name; self.objects = objects; self.shots = shots; self.floor = floor
        }

        public var people: [Object] { objects.filter { $0.kind == .person } }
    }

    public var scenes: [Scene] = []

    public init() {}

    private enum CodingKeys: String, CodingKey { case scenes, objects, camera, floor }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scenes = try c.decodeIfPresent([Scene].self, forKey: .scenes) ?? []
        // the first files: one scene, its cameras among its objects
        if scenes.isEmpty, let old = try c.decodeIfPresent([Object].self, forKey: .objects) {
            let floor = try c.decodeIfPresent(Double.self, forKey: .floor) ?? 12
            let shots = old.filter { $0.kind == .camera }.map {
                Shot(id: Project.newID("h"), name: $0.name, keys: [Key(x: $0.x, y: $0.y, z: $0.z, turn: $0.turn, tilt: $0.tilt, fov: $0.fov ?? 40)])
            }
            scenes = [Scene(id: Project.newID("n"), name: "S1", objects: old.filter { $0.kind != .camera }, shots: shots, floor: floor)]
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(scenes, forKey: .scenes)
    }

    // MARK: Cameras

    /// A shot's camera at `t` as it actually looks: following its person, framed as asked.
    public static func view(_ shot: Shot, in scene: Scene, at t: Double) -> Key {
        var k = shot.camera(at: t)
        guard let target = shot.target.flatMap({ id in scene.objects.first { $0.id == id } }) else { return k }
        let hold = shot.framing.hold
        // with no framing asked for, it looks at their head
        let aim = anchor(of: target, share: hold?.centre ?? 0.925)
        let dx = aim.x - k.x, dy = aim.y - k.y, dz = aim.z - k.z
        let flat = max(0.001, (dx * dx + dz * dz).squareRoot())
        k.turn = atan2(dx, -dz) * 180 / .pi + shot.lookX
        k.tilt = atan2(dy, flat) * 180 / .pi + shot.lookY
        if let hold {
            let distance = max(0.2, (flat * flat + dy * dy).squareRoot())
            // sitting, the whole figure is shorter
            let span = shot.framing == .wide && target.pose == .sit ? hold.span * 0.8 : hold.span
            k.fov = min(100, max(6, 2 * atan(target.h * span / 2 / distance) * 180 / .pi))
        }
        return k
    }

    /// Where a share of a person's height is (0 = their soles, 1 = the top of their head), as they hold themselves: seated,
    /// everything above the hips is a thigh's length lower; lying, the body runs along the floor from where they stand.
    public static func anchor(of o: Object, share: Double) -> (x: Double, y: Double, z: Double) {
        switch o.pose ?? .stand {
        case .sit:
            let drop = 0.235 * o.h
            return (o.x, o.y + (share > 0.5 ? o.h * share - drop : o.h * share * 0.55), o.z)
        case .lie:
            let a = o.turn * .pi / 180, along = o.h * share
            return (o.x + sin(a) * along, o.y + 0.16, o.z - cos(a) * along)
        default:
            return (o.x, o.y + o.h * share, o.z)
        }
    }

    /// The point a free camera looks at on the plan: `reach` metres in front of it.
    public static func aim(of k: Key, reach: Double = 2.5) -> (x: Double, z: Double) {
        let a = k.turn * .pi / 180
        return (k.x + sin(a) * reach, k.z - cos(a) * reach)
    }

    // MARK: Editing

    /// A new object of a kind in a scene, with a name of its own ("Куб 2") and a usual size, standing at `x`, `z`.
    public static func object(_ kind: Kind, named base: String, in scene: Scene, x: Double = 0, z: Double = 0, model: String? = nil) -> Object {
        let count = scene.objects.filter { $0.kind == kind && (kind != .person || $0.model == model) }.count
        var o = Object(id: Project.newID("o"), kind: kind, name: count == 0 ? base : "\(base) \(count + 1)", x: x, z: z)
        switch kind {
        case .box: o.w = 1; o.h = 1; o.d = 1
        case .cylinder: o.w = 0.6; o.h = 1; o.d = 0.6
        case .sphere: o.w = 0.6; o.h = 0.6; o.d = 0.6
        case .wall: o.w = 4; o.h = 2.6; o.d = 0.12; o.color = "#C9CED4"
        case .person, .camera:
            o.kind = .person
            o.model = model ?? "female"; o.skin = "light"; o.hair = o.model == "male" ? "Hair_SimpleParted" : "Hair_Long"
            o.h = o.model == "male" ? 1.80 : 1.68; o.w = 0.5; o.d = 0.3
            // dressed from the start
            o.wear = Wear.presets.first { $0.id == (o.model == "male" ? "tee" : "shirt") }?.wear
            o.color = palette[scene.people.count % palette.count]
        }
        return o
    }

    /// People's colours, one after another.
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

    /// A first scene to start from: two people and a shot looking at them.
    public static func starter(scene: String, shot: String, female: String, male: String) -> BlockingScene {
        var s = Scene(id: Project.newID("n"), name: scene)
        var woman = object(.person, named: female, in: s, x: -0.5, z: 0, model: "female")
        woman.turn = 0
        s.objects.append(woman)
        s.objects.append(object(.person, named: male, in: s, x: 0.6, z: -0.4, model: "male"))
        s.shots = [Shot(id: Project.newID("h"), name: shot, keys: [Key(x: 0, y: 1.5, z: 4.5)])]
        var file = BlockingScene()
        file.scenes = [s]
        return file
    }
}
