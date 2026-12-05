import Foundation

/// An ad's way from the moodboard to the final edit, kept as files in the workspace — what Claude's sessions make
/// for each stage (frames, takes, clips) and what the person decides about them. The app shows it in the timeline's
/// place and plays the picked take in the preview; nothing is uploaded anywhere.
///
///     <workspace>/Pipeline/<ad>/               one folder per ad, e.g. vd10
///         stages/<stage>.json                  written by Claude (`pipeline_post`): the stage's items and their takes
///         marks/<item id>.json                 written by the app: good / fix / reject, the note, the take chosen
///         state.json                           written by the app: which stages the person confirmed, and when
///         acks.json                            written by Claude's side (`pipeline_read`): what it has picked up
///
/// The two sides never write the same file, so neither can overwrite the other.
public enum Pipeline {
    public static let folderName = "Pipeline"

    /// The stages, in the order of the work. `edit` is the timeline itself.
    public enum Stage: String, CaseIterable, Codable, Sendable, Identifiable {
        case script, mood, locations, blocking, cast, props, voice, clips, edit, check
        public var id: String { rawValue }
    }

    public struct Take: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        /// The file: absolute, or from the workspace's folder.
        public var path: String
        public var label: String?
        /// The tab of its card it is shown on, e.g. "Листы" for a character's or a location's sheets beside the faces or
        /// the place itself; nil = the card's first tab (a take labelled as a sheet goes to the sheets' tab by itself).
        public var group: String?
        /// The choice it is one variant of, when its tab asks for several choices ("до", "дом", "парковка"): the takes of
        /// one set are the alternatives, and the person picks and marks each set on its own. nil = read from the label
        /// ("до · 1" and "до · 2" are the set "до").
        public var set: String?

        public init(id: String, path: String, label: String? = nil, group: String? = nil, set: String? = nil) {
            self.id = id; self.path = path; self.label = label; self.group = group; self.set = set
        }

        /// The set it belongs to: the one given, else its label without the variant's number or letter at its end
        /// ("после v1 · 2 ★" → "после v1", "лист 1" → "лист", "Вариант B" → "Вариант"); a label with no such ending is a
        /// set of its own.
        public var choice: String {
            if let set, !set.trimmingCharacters(in: .whitespaces).isEmpty { return set.trimmingCharacters(in: .whitespaces) }
            let name = (label ?? id).replacingOccurrences(of: "★", with: "").trimmingCharacters(in: .whitespaces)
            guard let end = name.range(of: #"(\s*·\s*|\s+)(\d{1,2}|[A-Da-dА-Га-г])$"#, options: .regularExpression), end.lowerBound > name.startIndex else { return name }
            return String(name[..<end.lowerBound])
        }

        /// The tab's key: the group given, else "sheet" for a take labelled as a sheet or a grid, else "" (the first tab).
        public var tab: String {
            if let group, !group.isEmpty { return group }
            let name = (label ?? "").lowercased()
            return ["лист", "sheet", "сетка", "grid"].contains { name.contains($0) } ? "sheet" : ""
        }
    }

    public struct Item: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        /// "S1", "S1–S8" — what it belongs to in the script.
        public var scene: String?
        public var label: String
        /// image, video or audio.
        public var kind: String
        public var takes: [Take]
        /// The take Claude recommends.
        public var pick: String?
        /// Goes up when the takes are replaced: a mark made on an earlier version no longer counts.
        public var version: Int
        /// What was changed in this version, in plain words.
        public var note: String?
        public var hide: Bool?
        /// Each tab's own version (see `Take.tab`): a tab whose takes were replaced is asked about again, the marks on the
        /// card's other tabs stand. nil = every tab is at `version`.
        public var tabVersions: [String: Int]?
        /// Who or what this is, in a line or two (a person of the cast: age, looks, manner).
        public var about: String?
        /// What they do in the story.
        public var role: String?
        /// Who they are tied to: other items of the stage, and how ("муж", "подруга").
        public var links: [Link]?

        /// A tie to another item of the same stage.
        public struct Link: Codable, Equatable, Sendable {
            public var to: String
            public var how: String?

            public init(to: String, how: String? = nil) { self.to = to; self.how = how }

            /// `{"to": "cast-ron", "how": "муж"}`, or just the other item's id.
            public init(from decoder: Decoder) throws {
                if let id = try? decoder.singleValueContainer().decode(String.self) { to = id; how = nil; return }
                let c = try decoder.container(keyedBy: CodingKeys.self)
                to = try c.decode(String.self, forKey: .to)
                how = try c.decodeIfPresent(String.self, forKey: .how)
            }
        }

        public init(id: String, scene: String? = nil, label: String, kind: String = "image", takes: [Take], pick: String? = nil,
                    version: Int = 1, note: String? = nil, hide: Bool? = nil) {
            self.id = id; self.scene = scene; self.label = label; self.kind = kind; self.takes = takes
            self.pick = pick; self.version = version; self.note = note; self.hide = hide
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            scene = try c.decodeIfPresent(String.self, forKey: .scene)
            label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
            kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "image"
            takes = try c.decodeIfPresent([Take].self, forKey: .takes) ?? []
            pick = try c.decodeIfPresent(String.self, forKey: .pick)
            version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            note = try c.decodeIfPresent(String.self, forKey: .note)
            hide = try c.decodeIfPresent(Bool.self, forKey: .hide)
            tabVersions = try c.decodeIfPresent([String: Int].self, forKey: .tabVersions)
            about = try c.decodeIfPresent(String.self, forKey: .about)
            role = try c.decodeIfPresent(String.self, forKey: .role)
            links = try c.decodeIfPresent([Link].self, forKey: .links)
        }
    }

    /// One stage as Claude posted it.
    /// (An item's tabs: a character's faces and sheets, a location's place and sheets — each decided on its own.)
    public struct StageFile: Codable, Equatable, Sendable {
        public var stage: Stage
        /// A line under the tab's name, e.g. "версия 3 · кухня, ночь".
        public var name: String?
        /// The script's story in three to five sentences, at the top of the «Сценарий» tab (beside the original reference).
        public var summary: String?
        public var items: [Item]
        public var postedAt: Date

        public init(stage: Stage, name: String? = nil, items: [Item] = [], postedAt: Date = Date()) {
            self.stage = stage; self.name = name; self.items = items; self.postedAt = postedAt
        }
    }

    public enum Verdict: String, Codable, Sendable, CaseIterable { case good, fix, reject }

    /// What the person decided about an item.
    public struct Mark: Codable, Equatable, Sendable {
        public var item: String
        public var stage: Stage
        public var mark: Verdict
        public var note: String
        /// The take the person chose (and the one the note is about).
        public var take: String?
        /// For a video or a sound: the moment the note is about, seconds.
        public var t: Double?
        /// The version (of the item's tab) the mark was made on.
        public var version: Int
        public var at: Date
        /// The item's tab the mark is about (`Take.tab`); nil = its first tab.
        public var tab: String?
        /// On a tab with several choices: the set of takes the mark is about (`Take.choice`); nil = the whole tab.
        public var set: String?

        public init(item: String, stage: Stage, mark: Verdict, note: String = "", take: String? = nil, t: Double? = nil, version: Int, at: Date = Date(),
                    tab: String? = nil, set: String? = nil) {
            self.item = item; self.stage = stage; self.mark = mark; self.note = note; self.take = take; self.t = t; self.version = version; self.at = at
            self.tab = tab; self.set = set
        }

        /// How the board keeps it: by item, tab and set.
        public var key: String { Mark.key(item, tab ?? "", set ?? "") }
        public static func key(_ item: String, _ tab: String, _ set: String = "") -> String {
            (tab.isEmpty && set.isEmpty ? item : item + "\u{1}" + tab) + (set.isEmpty ? "" : "\u{2}" + set)
        }
    }

    /// The app's own record: the stages the person confirmed.
    public struct State: Codable, Equatable, Sendable {
        public var confirmed: [String: Date] = [:]
        public init() {}
    }

    /// Everything about one ad, read from its folder.
    public struct Board: Equatable, Sendable {
        public var ad: String
        public var folder: URL
        public var root: URL
        public var stages: [Stage: StageFile] = [:]
        public var marks: [String: Mark] = [:]
        public var state = State()

        /// The stage's items in the order of the story: by scene ("S1", "S2–S5" → 1, 2), then as posted; items without a
        /// scene after them. The app lays them out from the top left to the bottom right.
        public func items(_ stage: Stage) -> [Item] {
            let shown = (stages[stage]?.items ?? []).filter { $0.hide != true }
            return shown.enumerated().sorted { a, b in
                let x = Pipeline.sceneNumber(a.element.scene), y = Pipeline.sceneNumber(b.element.scene)
                return x != y ? x < y : a.offset < b.offset
            }.map(\.element)
        }

        /// The mark on a tab of an item, when it was made on that tab as it is now. (A mark from before tabs is the first
        /// tab's.)
        /// `set`: one of the tab's choices (`Item.sets`), "" on a tab that is decided as a whole.
        public func mark(_ item: Item, tab: String, set: String = "") -> Mark? {
            // (a mark made on the whole tab before it asked for several choices is the mark of its take's set)
            let whole = set.isEmpty ? nil : marks[Mark.key(item.id, tab)].flatMap { m in
                item.takes.contains { $0.id == m.take && $0.tab == tab && $0.choice == set } ? m : nil
            }
            let found = marks[Mark.key(item.id, tab, set)] ?? whole ?? (set.isEmpty && tab == item.tabs.first ? marks[item.id] : nil)
            guard let found, found.version == item.version(of: tab, set: set) else { return nil }
            return found
        }

        /// The mark on an item's first tab.
        public func mark(_ item: Item) -> Mark? { mark(item, tab: item.tabs.first ?? "") }

        /// An item's marks, decision by decision: tab by tab, and on a tab with several choices set by set (nil = that
        /// one still waits).
        public func marks(_ item: Item) -> [(tab: String, set: String, mark: Mark?)] {
            item.tabs.flatMap { tab in item.sets(of: tab).map { (tab, $0, mark(item, tab: tab, set: $0)) } }
        }

        /// A decision about the item is still waited for.
        public func waits(_ item: Item) -> Bool { marks(item).contains { $0.mark == nil } }

        /// The item as a whole (`tab`: one of its tabs): nil while a decision waits, else «fix» when any is to fix,
        /// «reject» when any is rejected, «good» when all are.
        public func verdict(_ item: Item, tab: String? = nil) -> Verdict? {
            let all = marks(item).filter { tab == nil || $0.tab == tab }.map { $0.mark?.mark }
            guard !all.isEmpty, !all.contains(nil) else { return nil }
            return all.contains(.fix) ? .fix : all.contains(.reject) ? .reject : .good
        }

        /// Items of the stage the person has not decided yet (any of their tabs).
        public func waiting(_ stage: Stage) -> Int { items(stage).filter { waits($0) }.count }

        /// Marked through, nothing to fix, and confirmed after the last post: the tab goes green.
        public func done(_ stage: Stage) -> Bool {
            guard let file = stages[stage], let at = state.confirmed[stage.rawValue], at >= file.postedAt else { return false }
            let items = items(stage)
            return !items.isEmpty && items.allSatisfy { verdict($0).map { $0 != .fix } ?? false }
        }

        /// Everything is marked, so the person can confirm the stage.
        public func canConfirm(_ stage: Stage) -> Bool {
            let items = items(stage)
            return !items.isEmpty && waiting(stage) == 0 && !done(stage)
        }

        public func url(_ take: Take) -> URL {
            take.path.hasPrefix("/") ? URL(fileURLWithPath: take.path) : root.appending(path: take.path)
        }
    }

    // MARK: Folders

    /// "VD 10 MICRODRAMA - PAIN" → "vd10", "VD 5-8 FIRMING - …" → "vd5-8": the ad a project belongs to, from its name.
    public static func ad(forProjectNamed name: String) -> String? {
        guard let match = name.range(of: #"(?i)\bvd\s*\d+(\s*[-–]\s*\d+)?"#, options: .regularExpression) else { return nil }
        return name[match].lowercased().replacingOccurrences(of: "–", with: "-").filter { !$0.isWhitespace }
    }

    /// The same, looking at the folders that are there: sessions name an ad as they like ("VD 5-8 FIRMING"), so the
    /// folder with stages whose name begins the project's — and begins with its number — is the project's ad.
    public static func ad(forProjectNamed name: String, root: URL) -> String? {
        guard let base = ad(forProjectNamed: name) else { return nil }
        let whole = slug(name)
        guard let from = whole.range(of: base) else { return base }
        let tail = String(whole[from.lowerBound...])
        let fm = FileManager.default
        let found = ads(root: root).filter { ad in
            guard ad.hasPrefix(base), tail.hasPrefix(ad) else { return false }
            if ad.count > base.count, let next = ad.dropFirst(base.count).first, next.isNumber { return false }      // "vd10" is not "vd1"
            return fm.fileExists(atPath: folder(root: root, ad: ad).appending(path: "stages").path)
        }
        return found.max { $0.count < $1.count } ?? base
    }

    /// What a session calls an ad, as the folder it means: a project's whole name finds the folder its stages are in
    /// ("VD 5-8 FIRMING - AFTER WEIGHT LOSS" → "vd5-8firming"); a name with stages of its own, or a new one, stays.
    public static func known(_ ad: String, root: URL) -> String {
        let fm = FileManager.default
        func staged(_ ad: String) -> Bool { fm.fileExists(atPath: folder(root: root, ad: ad).appending(path: "stages").path) }
        if staged(ad) { return slug(ad) }
        if let other = Self.ad(forProjectNamed: ad, root: root), staged(other) { return other }
        return slug(ad)
    }

    /// "S3", "S3–S8", "s3b" → 3; no scene → after every scene.
    static func sceneNumber(_ scene: String?) -> Int {
        guard let scene, let digits = scene.range(of: #"\d+"#, options: .regularExpression) else { return Int.max }
        return Int(scene[digits]) ?? Int.max
    }

    /// An ad's name as a folder: lower case, letters and digits only ("VD 10" → "vd10").
    public static func slug(_ ad: String) -> String {
        ad.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
    }

    public static func folder(root: URL, ad: String) -> URL {
        root.appending(path: folderName, directoryHint: .isDirectory).appending(path: slug(ad), directoryHint: .isDirectory)
    }

    private static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(value).write(to: url, options: .atomic)
    }

    private static func name(_ id: String) -> String {
        String(id.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." ? $0 : "-" })
    }

    // MARK: Reading

    /// What changes when anything in the ad's folder does (file names, sizes and dates) — cheap enough to look at often.
    public static func signature(root: URL, ad: String) -> String {
        let fm = FileManager.default, folder = folder(root: root, ad: ad)
        var parts: [String] = []
        for sub in ["stages", "marks", ""] {
            let dir = sub.isEmpty ? folder : folder.appending(path: sub)
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
            for f in files where f.pathExtension == "json" {
                let v = try? f.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                parts.append("\(f.lastPathComponent)|\(v?.fileSize ?? 0)|\(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)")
            }
        }
        return parts.sorted().joined(separator: ";")
    }

    public static func load(root: URL, ad: String) -> Board {
        let fm = FileManager.default, folder = folder(root: root, ad: ad)
        var board = Board(ad: slug(ad), folder: folder, root: root)
        for stage in Stage.allCases {
            let url = folder.appending(path: "stages/\(stage.rawValue).json")
            if let data = try? Data(contentsOf: url), let file = try? decoder.decode(StageFile.self, from: data) { board.stages[stage] = file }
        }
        for url in (try? fm.contentsOfDirectory(at: folder.appending(path: "marks"), includingPropertiesForKeys: nil)) ?? [] where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url), let mark = try? decoder.decode(Mark.self, from: data) { board.marks[mark.key] = mark }
        }
        if let data = try? Data(contentsOf: folder.appending(path: "state.json")), let state = try? decoder.decode(State.self, from: data) { board.state = state }
        return board
    }

    /// The ads that have a folder, by name.
    public static func ads(root: URL) -> [String] {
        let dir = root.appending(path: folderName, directoryHint: .isDirectory)
        let found = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return found.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.lastPathComponent).sorted()
    }

    // MARK: The person's side (the app)

    /// A mark's file: the item's name, and its tab's after a «~» when it is not the unnamed one.
    /// (and its set's after one more, on a tab with several choices)
    private static func markFile(_ item: String, _ tab: String, _ set: String) -> String {
        "marks/" + name(item) + (tab.isEmpty && set.isEmpty ? "" : "~" + name(tab)) + (set.isEmpty ? "" : "~" + name(set)) + ".json"
    }

    public static func save(_ mark: Mark, root: URL, ad: String) throws {
        try write(mark, to: folder(root: root, ad: ad).appending(path: markFile(mark.item, mark.tab ?? "", mark.set ?? "")))
    }

    public static func removeMark(item: String, tab: String = "", set: String = "", root: URL, ad: String) {
        try? FileManager.default.removeItem(at: folder(root: root, ad: ad).appending(path: markFile(item, tab, set)))
    }

    public static func confirm(_ stage: Stage, _ on: Bool, root: URL, ad: String) throws {
        let url = folder(root: root, ad: ad).appending(path: "state.json")
        var state = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(State.self, from: $0) } ?? State()
        state.confirmed[stage.rawValue] = on ? Date() : nil
        try write(state, to: url)
    }

    // MARK: Claude's side (`simbia mcp`)

    /// Posts a stage: items with an id already there are replaced (their version goes up when their takes changed, so
    /// the person is asked again), new ones are added, the rest stay. `replace`: the stage becomes exactly `items`.
    /// Returns the stage as saved and the files of its takes that are not on the disk.
    @discardableResult
    public static func post(stage: Stage, name: String?, summary: String? = nil, items: [Item], replace: Bool = false, root: URL, ad: String) throws -> (file: StageFile, missing: [String]) {
        let url = folder(root: root, ad: ad).appending(path: "stages/\(stage.rawValue).json")
        var file = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(StageFile.self, from: $0) } ?? StageFile(stage: stage)
        let before = Dictionary(file.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var merged: [Item] = replace ? [] : file.items
        for var item in items {
            if let old = before[item.id] {
                // the same takes: the mark stands; other takes: a new version to look at — tab by tab, so sheets added to an
                // approved face do not ask about the face again
                var versions: [String: Int] = [:]
                for tab in item.tabs {
                    let was = old.takes.filter { $0.tab == tab }, now = item.takes.filter { $0.tab == tab }
                    versions[tab] = was.isEmpty ? 1 : was == now ? old.version(of: tab) : old.version(of: tab) + 1
                    // and choice by choice: a pair replaced is asked about again, the pairs beside it stand
                    for set in item.sets(of: tab) where !set.isEmpty {
                        let was = was.filter { $0.choice == set }, now = now.filter { $0.choice == set }
                        let before = old.version(of: tab, set: set)
                        versions[Pipeline.Item.slot(tab, set)] = was.isEmpty ? 1 : was == now ? before : before + 1
                    }
                }
                item.tabVersions = versions
                item.version = old.takes == item.takes ? old.version : old.version + 1
            }
            if let i = merged.firstIndex(where: { $0.id == item.id }) { merged[i] = item } else { merged.append(item) }
        }
        file.items = merged
        if let name { file.name = name }
        if let summary { file.summary = summary.isEmpty ? nil : summary }
        file.postedAt = Date()
        try write(file, to: url)
        let board = Board(ad: slug(ad), folder: folder(root: root, ad: ad), root: root)
        let missing = merged.flatMap(\.takes).map { board.url($0) }.filter { !FileManager.default.fileExists(atPath: $0.path) }.map(\.path)
        return (file, missing)
    }

    /// Notes that Claude has read the person's decisions for a stage (the app shows «получено»).
    public static func acknowledge(_ stages: [Stage], root: URL, ad: String) {
        let url = folder(root: root, ad: ad).appending(path: "acks.json")
        var acks = (try? Data(contentsOf: url)).flatMap { try? decoder.decode([String: Date].self, from: $0) } ?? [:]
        for s in stages { acks[s.rawValue] = Date() }
        try? write(acks, to: url)
    }

    public static func acks(root: URL, ad: String) -> [String: Date] {
        (try? Data(contentsOf: folder(root: root, ad: ad).appending(path: "acks.json"))).flatMap { try? decoder.decode([String: Date].self, from: $0) } ?? [:]
    }
}

extension Pipeline.Item {
    /// The item's tabs in the order its takes come in (one unnamed tab when no take names a group).
    public var tabs: [String] {
        var out: [String] = []
        for take in takes where !out.contains(take.tab) { out.append(take.tab) }
        return out.isEmpty ? [""] : out
    }

    /// The choices a tab asks for: the sets of its takes, in their order, when there are several and at least one has
    /// variants to choose between ("до · 1 / до · 2", "дом · 1 / дом · 2"); else one unnamed choice — the tab as a whole.
    public func sets(of tab: String) -> [String] {
        var out: [String] = [], many = false
        for take in takes where take.tab == tab {
            if out.contains(take.choice) { many = true } else { out.append(take.choice) }
        }
        return out.count > 1 && many ? out : [""]
    }

    /// The choice a take is a variant of: its set on a tab with several choices, else "".
    public func set(of take: Pipeline.Take) -> String { sets(of: take.tab) == [""] ? "" : take.choice }

    /// A choice's name in `tabVersions`.
    public static func slot(_ tab: String, _ set: String) -> String { set.isEmpty ? tab : tab + " › " + set }

    /// The version of one of its tabs, or of one choice on it.
    public func version(of tab: String, set: String = "") -> Int {
        (set.isEmpty ? nil : tabVersions?[Pipeline.Item.slot(tab, set)]) ?? tabVersions?[tab] ?? version
    }
}
