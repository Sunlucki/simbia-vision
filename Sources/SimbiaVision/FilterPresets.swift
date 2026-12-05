import AppKit
import SimbiaCore
import SwiftUI

/// The editor's own filter settings, kept to pick again in any project of the workspace: overall filters (the whole
/// video's look) and filters over a shot. One file per workspace, `Library/Filters/presets.json` (outside a
/// workspace, in the app's own folder), so every Mac working in the workspace sees the same ones.
@MainActor
final class FilterPresets: ObservableObject {
    struct Look: Codable, Identifiable, Equatable { var id: String; var name: String; var look: ColourLook }
    /// `look`: what a filter over a stretch has beyond a shot's colour (curve, toning, grain, softness…); a shot takes the grade alone.
    struct Filter: Codable, Identifiable, Equatable { var id: String; var name: String; var grade: Grade; var look: ColourLook? }
    private struct File: Codable { var looks: [Look] = []; var filters: [Filter] = [] }

    static let shared = FilterPresets()

    @Published private(set) var looks: [Look] = []
    @Published private(set) var filters: [Filter] = []
    private var url: URL?

    /// The file for this workspace (or the app's own), read again when the workspace changes.
    func load(_ workspace: Workspace?) {
        let file = (workspace.map { $0.root.appending(path: "Library/Filters") } ?? appDataRoot.appending(path: "Filters"))
            .appending(path: "presets.json")
        guard file != url else { return }
        url = file
        let saved = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(File.self, from: $0) } ?? File()
        looks = saved.looks
        filters = saved.filters
    }

    private func save() {
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(File(looks: looks, filters: filters)).write(to: url, options: .atomic)
    }

    func add(look: ColourLook, name: String) -> String {
        let id = Project.newID("pl")
        looks.append(Look(id: id, name: name, look: look)); save(); return id
    }

    func add(filter grade: Grade, look: ColourLook? = nil, name: String) -> String {
        let id = Project.newID("pf")
        filters.append(Filter(id: id, name: name, grade: grade, look: look)); save(); return id
    }

    func rename(_ id: String, to name: String) {
        if let i = looks.firstIndex(where: { $0.id == id }) { looks[i].name = name }
        if let i = filters.firstIndex(where: { $0.id == id }) { filters[i].name = name }
        save()
    }

    func overwrite(_ id: String, look: ColourLook? = nil, grade: Grade? = nil) {
        if let look, let i = looks.firstIndex(where: { $0.id == id }) { looks[i].look = look }
        if let grade, let i = filters.firstIndex(where: { $0.id == id }) { filters[i].grade = grade; filters[i].look = look }
        save()
    }

    func delete(_ id: String) {
        looks.removeAll { $0.id == id }
        filters.removeAll { $0.id == id }
        save()
    }

    /// What a filter preset keeps of a grade: the adjustments and the lipstick, never a shot's match to its scene.
    static func kept(_ g: Grade) -> Grade {
        var k = g
        k.on = true; k.gain = [1, 1, 1]; k.offset = [0, 0, 0]; k.match = 1; k.scene = nil
        k.look = nil                      // kept beside the grade (`Filter.look`)
        return k
    }
}

extension Job {
    /// A saved overall filter on the whole video (made if the video had none).
    func applyLookPreset(_ preset: FilterPresets.Look) {
        updateLook { $0 = preset.look; $0.on = true }
        focus = .look
    }

    /// A saved filter's settings as a shot's own colour: its adjustments and lipstick; the shot's match to its scene
    /// (and how much of it is used) stays.
    func applyShotPreset(_ preset: FilterPresets.Filter, to id: String) {
        updateGrade(id) { g in
            let p = preset.grade
            g.on = true
            g.exposure = p.exposure; g.contrast = p.contrast; g.saturation = p.saturation; g.warmth = p.warmth; g.tint = p.tint
            g.lips = p.lips; g.lipColour = p.lipColour; g.lipSoftness = p.lipSoftness; g.lipTeeth = p.lipTeeth
            g.look = preset.look
        }
    }

    /// A saved filter's settings on the filter picked on the track; its place and name stay.
    func applyFilterPreset(_ preset: FilterPresets.Filter, to id: String) {
        updateFilter(id) { clip in
            clip.grade = FilterPresets.kept(preset.grade)
            clip.look = preset.look ?? preset.grade.look
            if clip.label == nil || clip.label == t("Фильтр", "Filter", "Filtre") { clip.label = preset.name }
        }
    }
}

extension Job {
    /// An overall filter's settings on the filter picked on the track (over its stretch only); its lipstick, place and name stay.
    func applyLookPreset(_ look: ColourLook, name: String, toFilter id: String) {
        updateFilter(id) { clip in
            clip.take(look)
            if clip.label == nil || clip.label == t("Фильтр", "Filter", "Filtre") { clip.label = name }
        }
    }

    /// An overall filter's settings as a shot's own colour; its match to the scene and its lipstick stay.
    func applyLookPreset(_ look: ColourLook, toShot id: String) {
        updateGrade(id) { $0.on = true; $0.take(look) }
    }
}

/// At the top of the Filters drawer: the saved filters as a strip of cells that scrolls sideways — the overall ones
/// with the overall filter open, the shot ones with a filter picked. The first cell saves what is set now; a click on
/// a cell puts it on; a right click renames it, writes the current settings into it or deletes it.
struct FilterPresetStrip: View {
    @ObservedObject var job: Job
    @ObservedObject private var store = FilterPresets.shared
    /// What the cells go on: the overall filter, a filter over a stretch, or a shot's own colour (its window).
    enum Target { case look, filter(FilterClip), shot(Shot) }
    let target: Target
    /// The settings a shot preset is made from and compared with (nil: the overall filter).
    private var grade: Grade? {
        switch target {
        case .look: nil
        case .filter(let clip): clip.grade
        case .shot(let shot): shot.grade ?? Grade()
        }
    }
    private var forLook: Bool { if case .look = target { return true }; return false }
    /// The filter picked on the track — or a shot's own colour as one (its look beside its grade), to compare and save alike.
    private var clip: FilterClip? {
        switch target {
        case .look: return nil
        case .filter(let c): return c
        case .shot(let shot):
            var c = FilterClip(id: "", start: 0, duration: 1)
            c.grade = FilterPresets.kept(shot.grade ?? Grade()); c.look = shot.grade?.look
            return c
        }
    }
    /// The picked filter's name, for a new preset.
    private var clipLabel: String? { if case .filter(let c) = target { return c.label }; return nil }
    /// A filter over a stretch as it would be with this overall filter on it.
    private func taking(_ look: ColourLook, _ clip: FilterClip) -> FilterClip { var c = clip; c.take(look); return c }
    @State private var naming = false
    @State private var name = ""
    @State private var renaming: String?

    /// The built-in overall filter (`ColourLook.film`): always in the strip, not renamed or deleted.
    private static let film = "builtin-film"

    private struct Cell: Identifiable { let id: String; let name: String; let detail: String; let current: Bool }

    var body: some View {
        let look = job.project?.look
        let filmName = job.t("Плёнка · как Seedance", "Film · like Seedance", "Pellicule · façon Seedance")
        let filmDetail = job.t("мягкость · контр −7 · зерно", "soft · con −7 · grain", "doux · con −7 · grain")
        let cells: [Cell] = grade.map { g in
            // a shot takes a preset's grade alone; a filter over a stretch its look too — and any overall filter
            let own = clip?.look
            let mine = FilterPresets.kept(g)
            let same: (FilterClip) -> Bool = { c in var k = c.grade; k.on = true; k.look = nil; return mine == k && own == c.look }
            return store.filters.map { p in
                Cell(id: p.id, name: p.name, detail: Self.detail(p.grade, job) + (p.look == nil ? "" : " +"),
                     current: mine == FilterPresets.kept(p.grade) && own == p.look)
            } + (clip.map { c in
                [Cell(id: Self.film, name: filmName, detail: filmDetail, current: same(taking(.film, c)))]
                    + store.looks.map { Cell(id: $0.id, name: $0.name, detail: Self.detail($0.look, job), current: same(taking($0.look, c))) }
            } ?? [])
        } ?? [Cell(id: Self.film, name: filmName, detail: filmDetail, current: look == ColourLook.film)]
            + store.looks.map { Cell(id: $0.id, name: $0.name, detail: Self.detail($0.look, job), current: look == $0.look) }
        VStack(alignment: .leading, spacing: 8) {
            FieldLabel(forLook ? job.t("Мои общие фильтры", "My overall filters", "Mes filtres généraux")
                                   : job.t("Мои фильтры для шотов и общие", "My shot filters and the overall ones", "Mes filtres de plan et généraux"))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    saveCell
                    ForEach(cells) { cell in presetCell(cell) }
                }
                .padding(.vertical, 2)
            }
        }
        .onAppear { store.load(job.workspace) }
        .onChange(of: job.workspace?.root) { _, _ in store.load(job.workspace) }
    }

    /// «+ Сохранить»: the current settings under a name.
    private var saveCell: some View {
        let empty = forLook && job.project?.look == nil
        return Button {
            name = clipLabel.flatMap { $0 == job.t("Фильтр", "Filter", "Filtre") ? nil : $0 }
                ?? job.t("Мой фильтр", "My filter", "Mon filtre") + " \((forLook ? store.looks.count : store.filters.count) + 1)"
            naming = true
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Label(job.t("Сохранить", "Save", "Enregistrer"), systemImage: "plus").font(.system(size: 12.5, weight: .bold))
                Text(job.t("текущие настройки", "the current settings", "les réglages actuels")).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.6))
            }
            .foregroundStyle(.white.opacity(0.9))
            .padding(.horizontal, 11)
            .frame(width: 128, height: 54, alignment: .leading)
            .background(Color(red: 0.12, green: 0.62, blue: 0.68).opacity(0.22), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color(red: 0.6, green: 0.95, blue: 1).opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .contentShape(Rectangle())
        }
        .buttonStyle(BouncyButtonStyle())
        .disabled(empty || job.project == nil)
        .help(empty ? job.t("Сначала включите общий фильтр", "Switch the overall filter on first", "Activez d’abord le filtre général")
                    : job.t("Сохранить эти настройки, чтобы выбирать их в любом проекте", "Keep these settings to pick them in any project", "Garder ces réglages pour les choisir dans n’importe quel projet"))
        .popover(isPresented: $naming, arrowEdge: .bottom) { nameForm(title: job.t("Название фильтра", "Filter name", "Nom du filtre")) { save($0) } }
    }

    private func presetCell(_ cell: Cell) -> some View {
        Button { apply(cell.id) } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if cell.current { Image(systemName: "checkmark").font(.system(size: 10, weight: .heavy)) }
                    Text(cell.name).font(.system(size: 12.5, weight: .bold)).lineLimit(1)
                }
                Text(cell.detail).font(.system(size: 10.5).monospacedDigit()).lineLimit(1).opacity(0.65)
            }
            .foregroundStyle(cell.current ? Color.black.opacity(0.86) : .white)
            .padding(.horizontal, 11)
            .frame(width: 140, height: 54, alignment: .leading)
            .background(cell.current ? AnyShapeStyle(selectableFill(true)) : AnyShapeStyle(Color.white.opacity(0.1)),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(cell.current ? Color.white : Theme.rowStroke, lineWidth: cell.current ? 2 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(BouncyButtonStyle())
        .help(cell.name + "\n" + job.t("Клик — применить · правый клик — переименовать, перезаписать, удалить",
                                       "Click to apply · right click: rename, overwrite, delete", "Clic : appliquer · clic droit : renommer, remplacer, supprimer"))
        .contextMenu {
            if cell.id != Self.film, forLook || store.filters.contains(where: { $0.id == cell.id }) {
            Button(job.t("Переименовать…", "Rename…", "Renommer…")) { name = cell.name; renaming = cell.id }
            Button(job.t("Перезаписать текущими настройками", "Overwrite with the current settings", "Remplacer par les réglages actuels")) { overwrite(cell.id) }
                .disabled(forLook && job.project?.look == nil)
            Divider()
            Button(job.t("Удалить пресет", "Delete preset", "Supprimer le préréglage"), role: .destructive) { store.delete(cell.id) }
            }
        }
        .popover(isPresented: Binding(get: { renaming == cell.id }, set: { if !$0 { renaming = nil } }), arrowEdge: .bottom) {
            nameForm(title: job.t("Новое название", "New name", "Nouveau nom")) { store.rename(cell.id, to: $0); renaming = nil }
        }
    }

    private func nameForm(title: String, done: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.text)
            TextField("", text: $name)
                .textFieldStyle(.plain).font(.system(size: 14)).foregroundStyle(Theme.fieldText)
                .padding(.horizontal, 11).frame(width: 220, height: 34)
                .background(Color.white.opacity(0.85), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .onSubmit { commit(done) }
            Pill(job.t("Сохранить", "Save", "Enregistrer"), icon: "checkmark", primary: true) { commit(done) }
                .keyboardShortcut(.defaultAction)
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(14)
        .preferredColorScheme(.dark)
    }

    private func commit(_ done: (String) -> Void) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        done(n)
        naming = false
    }

    private func save(_ name: String) {
        if let grade { _ = store.add(filter: FilterPresets.kept(grade), look: clip?.look, name: name) }
        else if let look = job.project?.look { _ = store.add(look: look, name: name) }
    }

    private func overwrite(_ id: String) {
        if let grade { store.overwrite(id, look: clip?.look, grade: FilterPresets.kept(grade)) }
        else if let look = job.project?.look { store.overwrite(id, look: look) }
    }

    private func apply(_ id: String) {
        switch target {
        case .look:
            if id == Self.film { job.applyLookPreset(FilterPresets.Look(id: id, name: "", look: .film)) }
            else if let preset = store.looks.first(where: { $0.id == id }) { job.applyLookPreset(preset) }
        case .filter(let clip):
            if let preset = store.filters.first(where: { $0.id == id }) { job.applyFilterPreset(preset, to: clip.id) }
            else if id == Self.film { job.applyLookPreset(.film, name: job.t("Плёнка", "Film", "Pellicule"), toFilter: clip.id) }
            else if let preset = store.looks.first(where: { $0.id == id }) { job.applyLookPreset(preset.look, name: preset.name, toFilter: clip.id) }
        case .shot(let shot):
            if let preset = store.filters.first(where: { $0.id == id }) { job.applyShotPreset(preset, to: shot.id) }
            else if id == Self.film { job.applyLookPreset(.film, toShot: shot.id) }
            else if let preset = store.looks.first(where: { $0.id == id }) { job.applyLookPreset(preset.look, toShot: shot.id) }
        }
    }

    /// A line under the name: what the preset mostly does.
    private static func detail(_ g: Grade, _ job: Job) -> String {
        func s(_ v: Double) -> String { let n = Int((v * 100).rounded()); return n > 0 ? "+\(n)" : "\(n)" }
        var parts: [String] = []
        if abs(g.exposure) > 0.005 { parts.append(job.t("ярк ", "bri ", "lum ") + s(g.exposure)) }
        if abs(g.contrast - 1) > 0.005 { parts.append(job.t("контр ", "con ", "con ") + s(g.contrast - 1)) }
        if abs(g.saturation - 1) > 0.005 { parts.append(job.t("нас ", "sat ", "sat ") + s(g.saturation - 1)) }
        if abs(g.warmth) > 0.005 { parts.append(job.t("тепл ", "warm ", "chal ") + s(g.warmth)) }
        if abs(g.tint) > 0.005 { parts.append(job.t("отт ", "tint ", "teinte ") + s(g.tint)) }
        if g.lips > 0.005 { parts.append(job.t("помада", "lips", "lèvres")) }
        return parts.isEmpty ? job.t("без изменений", "no change", "sans changement") : parts.joined(separator: " · ")
    }

    private static func detail(_ l: ColourLook, _ job: Job) -> String {
        func p(_ v: Double) -> String { "\(Int((v * 100).rounded()))" }
        var parts = [job.t("контр ", "con ", "con ") + p(l.contrast), job.t("тепл ", "warm ", "chal ") + p(l.warmth)]
        if abs(l.brightness) > 0.005 { parts.insert(job.t("ярк ", "bri ", "lum ") + (l.brightness > 0 ? "+" : "") + p(l.brightness), at: 0) }
        if l.grain > 0.005 { parts.append(job.t("зерно ", "grain ", "grain ") + p(l.grain)) }
        return parts.joined(separator: " · ")
    }
}
