import AVFoundation
import SimbiaCore
import SwiftUI

/// The music track unfolded: up to ten mini tracks (loops, risers, effects), each with its own level, and the grid
/// their clips stick to.
enum MusicLanes {
    /// A mini track's height, the gap between two, and the strip above them (the track's name, «+»).
    static let row: CGFloat = 24, gap: CGFloat = 3, header: CGFloat = 20
    static var pitch: CGFloat { row + gap }

    /// The unfolded track's height with `count` mini tracks.
    static func height(_ count: Int) -> CGFloat { header + CGFloat(count) * pitch }

    /// Each mini track its own colour (the first the music's pink of before).
    static func color(_ lane: Int) -> Color {
        let palette: [Color] = [
            Color(red: 0.91, green: 0.55, blue: 0.63), Color(red: 0.55, green: 0.75, blue: 0.95), Color(red: 0.95, green: 0.78, blue: 0.45),
            Color(red: 0.60, green: 0.85, blue: 0.65), Color(red: 0.78, green: 0.62, blue: 0.95), Color(red: 0.95, green: 0.62, blue: 0.45),
            Color(red: 0.50, green: 0.85, blue: 0.85), Color(red: 0.90, green: 0.85, blue: 0.55), Color(red: 0.85, green: 0.60, blue: 0.80),
            Color(red: 0.70, green: 0.75, blue: 0.80),
        ]
        return palette[max(0, lane) % palette.count]
    }
}

// MARK: - Editing

extension Job {
    var laneCount: Int { project?.laneCount ?? 1 }

    func lane(_ index: Int) -> SoundLane {
        guard let lanes = project?.lanes, index < lanes.count else { return SoundLane() }
        return lanes[index]
    }

    func laneName(_ index: Int) -> String {
        let name = lane(index).name ?? ""
        return name.isEmpty ? t("Дорожка", "Track", "Piste") + " \(index + 1)" : name
    }

    /// The project's mini tracks as a full list (one per track in use), changed and written back.
    private func withLanes(_ p: inout Project, _ change: (inout [SoundLane]) -> Void) {
        var lanes = p.lanes ?? []
        while lanes.count < p.laneCount { lanes.append(SoundLane()) }
        change(&lanes)
        p.lanes = lanes
    }

    func addLane() {
        ensureProject()
        guard var p = project, p.laneCount < SoundLane.most else { return }
        pushHistory()
        withLanes(&p) { $0.append(SoundLane()) }
        project = p
        lanesOpen = true
    }

    func updateLane(_ index: Int, undoable: Bool = true, _ change: (inout SoundLane) -> Void) {
        guard var p = project, index >= 0, index < max(p.laneCount, 1) else { return }
        if undoable { pushHistory() }
        withLanes(&p) { change(&$0[index]); $0[index].gain = max(0, $0[index].gain) }
        project = p
    }

    /// Removes a mini track with the clips on it; the ones below move up.
    func removeLane(_ index: Int) {
        guard var p = project, p.laneCount > 1, index < p.laneCount else { return }
        pushHistory()
        withLanes(&p) { $0.remove(at: index) }
        p.audio.removeAll { $0.role != .voice && $0.lane == index }
        for i in p.audio.indices where p.audio[i].role != .voice && p.audio[i].lane > index { p.audio[i].lane -= 1 }
        if p.lanes?.count == 1, p.lanes?.first == SoundLane() { p.lanes = nil }          // back to the one plain track
        project = p
        laneTools = nil
        if case .audio(let id) = focus, audioClip(id) == nil { focus = .caption; audioTools = nil }
    }

    /// Puts a clip on another mini track (within the ones there are).
    func setLane(of id: String, to lane: Int) {
        guard let p = project, let clip = audioClip(id), clip.role != .voice else { return }
        let target = max(0, min(p.laneCount - 1, lane))
        guard target != clip.lane else { return }
        updateAudio(id, undoable: false) { $0.lane = target }
    }

    /// Files dropped on a mini track: each a clip of its own from `time` (on the grid while «Привязка» is on), the
    /// first on `lane`, the next on the tracks below — new ones are made for them, up to ten. Nothing already there
    /// is cut or replaced.
    func addSounds(_ urls: [URL], at time: Double, lane: Int) {
        ensureProject()
        let files = urls.map { $0.resolvingSymlinksInPath() }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        Task {
            var lengths: [(URL, Double)] = []
            for file in files {
                let asset = AVURLAsset(url: file)
                guard let sound = try? await asset.loadTracks(withMediaType: .audio), !sound.isEmpty,
                      let length = try? await asset.load(.duration).seconds, length > 0.05 else { continue }
                lengths.append((file, length))
            }
            guard !lengths.isEmpty, var p = project else { return }
            pushHistory()
            let start = max(0, min(magnet ? (grid(at: time)?.snap(time, step: gridStep) ?? time) : time, max(0, p.duration - 0.2)))
            let music = p.audio.filter { $0.role != .voice }
            var last: String?
            for (k, (file, length)) in lengths.enumerated() {
                let target = min(lane + k, SoundLane.most - 1)
                withLanes(&p) { while $0.count <= target { $0.append(SoundLane()) } }
                // at the level of what is on that track already, else of the project's music, else −20 dB
                let like = music.last { $0.lane == target } ?? music.last
                var clip = AudioClip(id: Project.newID("a"), role: .music, src: file.path, start: start,
                                     duration: min(length, max(0.1, p.duration - start)), gain: like?.gain ?? 0.1)
                clip.lane = target
                clip.label = file.deletingPathExtension().lastPathComponent
                p.audio.append(clip)
                last = clip.id
                // stems name the tracks they are the first on
                if lengths.count > 1, p.lanes?[target].name == nil, !music.contains(where: { $0.lane == target }) { p.lanes?[target].name = clip.label }
            }
            project = p
            lanesOpen = true
            if let last { focus = .audio(last) }
        }
    }

    /// The clip once more right after itself (a loop goes on), on the same track.
    func repeatAudio(_ id: String) {
        guard var p = project, let i = p.audio.firstIndex(where: { $0.id == id }), let length = p.audio[i].duration else { return }
        let start = p.audio[i].start + length
        guard start < p.duration - 0.05 else { return }
        pushHistory()
        var copy = p.audio[i]
        copy.id = Project.newID("a")
        copy.start = start
        copy.duration = min(length, p.duration - start)
        copy.fadeIn = 0
        p.audio[i].fadeOut = 0
        p.audio.insert(copy, at: i + 1)
        project = p
        focus = .audio(copy.id)
    }

    /// The clip's right edge dragged with ⌥, as a loop is drawn out in a DAW: copies of the clip one after another
    /// from its end (`from`) up to `end`, the last one cut there. Called at every step of the drag — `previous` are the
    /// copies of the step before, replaced. The clip's fade-out goes to the last copy. Returns the copies' ids.
    func loopAudio(_ id: String, from: Double, until end: Double, replacing previous: [String], fadeOut: Double) -> [String] {
        guard var p = project else { return previous }
        p.audio.removeAll { previous.contains($0.id) }
        guard let i = p.audio.firstIndex(where: { $0.id == id }) else { return [] }
        let length = from - p.audio[i].start
        let limit = min(end, p.duration)
        var copies: [AudioClip] = []
        if length >= 0.05 {
            var start = from
            while start < limit - 0.02, copies.count < 400 {
                var copy = p.audio[i]
                copy.id = previous.indices.contains(copies.count) ? previous[copies.count] : Project.newID("a")
                copy.start = start
                copy.duration = min(length, limit - start)
                copy.fadeIn = 0; copy.fadeOut = 0
                copies.append(copy)
                start += length
            }
        }
        p.audio[i].duration = length
        p.audio[i].fadeOut = copies.isEmpty ? fadeOut : 0
        if !copies.isEmpty { copies[copies.count - 1].fadeOut = min(fadeOut, (copies[copies.count - 1].duration ?? 0) / 2) }
        p.audio.insert(contentsOf: copies, at: i + 1)
        project = p
        return copies.map(\.id)
    }

    /// Starts on the grid: one clip, or every clip of a mini track (nil = of all of them). Lengths stay.
    func alignToGrid(clip id: String? = nil, lane: Int? = nil) {
        guard var p = project else { return }
        var moved = 0
        for i in p.audio.indices where p.audio[i].role != .voice && (id == nil || p.audio[i].id == id) && (lane == nil || p.audio[i].lane == lane) {
            guard let grid = grid(at: p.audio[i].start) else { continue }
            let start = max(0, grid.snap(p.audio[i].start, step: gridStep))
            if abs(start - p.audio[i].start) > 0.0005 { p.audio[i].start = start; moved += 1 }
        }
        guard moved > 0 else { show(t("Клипы уже стоят по сетке", "The clips are on the grid already", "Les clips sont déjà sur la grille"), isError: false); return }
        pushHistory()
        project = p
    }

    /// The tempo set by hand: the bars stay as set whatever music is laid. `downbeat` = where a bar starts.
    func setTempo(_ bpm: Double, downbeat: Double? = nil) {
        ensureProject()
        guard var p = project, bpm >= 30, bpm <= 300 else { return }
        pushHistory()
        let bar = 4 * 60 / bpm
        var offset = (downbeat ?? grid?.offset ?? 0).truncatingRemainder(dividingBy: bar)
        if offset < 0 { offset += bar }
        p.grid = BeatGrid(bpm: bpm, offset: offset, source: nil, fixed: true)
        project = p
    }

    /// Back to the tempo found in the music.
    func autoTempo() {
        guard var p = project, p.grid?.fixed == true else { return }
        pushHistory()
        p.grid = p.beatSource == nil ? p.grid.map { BeatGrid(bpm: $0.bpm, offset: $0.offset) } : nil
        project = p
    }
}

// MARK: - The unfolded track

/// The mini tracks' clips, one row each under a strip that lines up with the track's name.
struct MusicLaneRows: View {
    @ObservedObject var job: Job
    let scale: TimeScale

    var body: some View {
        VStack(alignment: .leading, spacing: MusicLanes.gap) {
            Color.clear.frame(height: MusicLanes.header - MusicLanes.gap)
            ForEach(0..<job.laneCount, id: \.self) { index in
                AudioTrack(job: job, scale: scale, roles: [.music, .effect], lane: index, height: MusicLanes.row)
                    .frame(height: MusicLanes.row)
            }
        }
    }
}

/// The names of the mini tracks: the music's own line (fold, «+», the library), then each track's name, mute and level.
struct MusicLaneLabels: View {
    @ObservedObject var job: Job

    var body: some View {
        VStack(alignment: .leading, spacing: MusicLanes.gap) {
            HStack(spacing: 2) {
                Button { job.lanesOpen = false } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.up").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.text)
                        Text(job.t("Музыка", "Music", "Musique")).font(.system(size: 12.5)).foregroundStyle(Theme.text.opacity(0.8)).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(job.t("Свернуть мини-дорожки в одну", "Fold the mini tracks into one", "Replier les mini-pistes en une seule"))
                small("square.grid.2x2", job.t("Аудиобиблиотека", "Music library", "Bibliothèque musicale")) { job.openMusic() }
                small("plus", job.t("Добавить мини-дорожку (до 10)", "Add a mini track (up to 10)", "Ajouter une mini-piste (10 au plus)")) { job.addLane() }
                    .disabled(job.laneCount >= SoundLane.most)
                    .opacity(job.laneCount >= SoundLane.most ? 0.35 : 1)
            }
            .frame(height: MusicLanes.header - MusicLanes.gap)
            ForEach(0..<job.laneCount, id: \.self) { LaneHeader(job: job, index: $0).frame(height: MusicLanes.row) }
        }
    }

    private func small(_ symbol: String, _ hint: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.text)
                .frame(width: 18, height: 16).background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(hint)
    }
}

/// One mini track's name, mute and level; a click opens its window.
private struct LaneHeader: View {
    @ObservedObject var job: Job
    let index: Int

    var body: some View {
        let lane = job.lane(index)
        let silent = job.project?.laneLevel(index) == 0
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1.5).fill(MusicLanes.color(index).opacity(silent ? 0.35 : 1)).frame(width: 3, height: 14)
            Button { job.laneTools = job.laneTools == index ? nil : index } label: {
                HStack(spacing: 3) {
                    Text(job.laneName(index)).font(.system(size: 11)).foregroundStyle(Theme.text.opacity(silent ? 0.4 : 0.85))
                        .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                    if abs(lane.gain - 1) > 0.001 {            // the level, when it is not the clips' own
                        Text(lane.gain > 0.001 ? String(format: "%+.0f", 20 * log10(lane.gain)) : "−∞").font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Theme.muted).fixedSize()
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(job.t("Громкость и имя дорожки", "The track's level and name", "Niveau et nom de la piste"))
            Button { job.updateLane(index) { $0.mute.toggle() } } label: {
                Text("M").font(.system(size: 9, weight: .heavy)).foregroundStyle(lane.mute ? Color.black : Theme.muted)
                    .frame(width: 15, height: 15)
                    .background(lane.mute ? Color(red: 0.95, green: 0.78, blue: 0.45) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(job.t("Выключить дорожку", "Mute the track", "Couper la piste"))
            Button { job.updateLane(index) { $0.solo.toggle() } } label: {
                Text("S").font(.system(size: 9, weight: .heavy)).foregroundStyle(lane.solo ? Color.black : Theme.muted)
                    .frame(width: 15, height: 15)
                    .background(lane.solo ? Color(red: 0.55, green: 0.85, blue: 0.65) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 3.5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(job.t("Соло: звучат только дорожки с «S»", "Solo: only the tracks with S sound", "Solo : seules les pistes « S » jouent"))
        }
        .padding(.trailing, 4)
        .popover(isPresented: Binding(get: { job.laneTools == index }, set: { if !$0, job.laneTools == index { job.laneTools = nil } }), arrowEdge: .leading) {
            LaneTools(job: job, index: index).preferredColorScheme(.dark)
        }
    }
}

/// A mini track's window: its name, its level, mute and solo, its clips onto the grid, the track away.
private struct LaneTools: View {
    @ObservedObject var job: Job
    let index: Int
    private static let floor = -45.0, ceiling = 12.0

    var body: some View {
        let lane = job.lane(index)
        let db = lane.gain > 0.001 ? 20 * log10(lane.gain) : Self.floor
        let clips = (job.project?.audio ?? []).filter { $0.role != .voice && $0.lane == index }.count
        VStack(alignment: .leading, spacing: 12) {
            Heading(kicker: job.t("Мини-дорожка", "Mini track", "Mini-piste") + " \(index + 1)", title: nil,
                    detail: job.t("Клипов: ", "Clips: ", "Clips : ") + "\(clips)")
            TextField(job.t("Имя: пианино, райзеры…", "Name: piano, risers…", "Nom : piano, montées…"),
                      text: Binding(get: { lane.name ?? "" }, set: { v in job.updateLane(index, undoable: false) { $0.name = v.isEmpty ? nil : v } }))
                .textFieldStyle(.roundedBorder)
            HStack {
                FieldLabel(job.t("Громкость дорожки", "Track level", "Niveau de la piste"))
                Spacer()
                Text(lane.gain > 0.001 ? decibels(lane.gain) : job.t("без звука", "muted", "muet"))
                    .font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.text)
            }
            Slider(value: Binding(get: { max(Self.floor, min(Self.ceiling, db)) },
                                  set: { v in
                                      let gain = v <= Self.floor + 0.01 ? 0 : abs(v) < 0.4 ? 1 : pow(10, v / 20)
                                      job.updateLane(index, undoable: false) { $0.gain = gain }
                                  }),
                   in: Self.floor...Self.ceiling,
                   onEditingChanged: { began in
                       if began { job.pushHistory(); job.sync.holdRebuild = true }
                       else { job.sync.holdRebuild = false; job.rebuildIfPictureChanged() }
                   })
            PillGrid {
                Pill(job.t("0 dB", "0 dB", "0 dB"), icon: "speaker.wave.2") { job.updateLane(index) { $0.gain = 1 } }.disabled(abs(lane.gain - 1) < 0.001)
                Pill(lane.mute ? job.t("Включить", "Unmute", "Rétablir") : job.t("Выключить", "Mute", "Couper"), icon: lane.mute ? "speaker.wave.2" : "speaker.slash") {
                    job.updateLane(index) { $0.mute.toggle() }
                }
                Pill(lane.solo ? job.t("Снять соло", "Solo off", "Fin du solo") : job.t("Соло", "Solo", "Solo"), icon: "headphones") { job.updateLane(index) { $0.solo.toggle() } }
                Pill(job.t("Клипы по сетке", "Clips onto the grid", "Clips sur la grille"), icon: "square.grid.3x1.below.line.grid.1x2") { job.alignToGrid(lane: index) }
                    .disabled(job.grid == nil || clips == 0)
            }
            if job.laneCount > 1 {
                PillGrid(columns: 1) {
                    Pill(clips > 0 ? job.t("Удалить дорожку и её клипы (\(clips))", "Remove the track and its clips (\(clips))", "Supprimer la piste et ses clips (\(clips))")
                         : job.t("Удалить дорожку", "Remove the track", "Supprimer la piste"), icon: "trash") { job.removeLane(index) }
                }
            }
        }
        .padding(16)
        .frame(width: 300)
    }
}

// MARK: - Tempo

/// The tempo's window: the tempo by hand (the bars then stay whatever music is laid), where a bar starts, how fine
/// the grid is that things stick to, and back to the tempo found in the music.
struct TempoTools: View {
    @ObservedObject var job: Job
    @State private var text = ""

    private static let steps: [(Double, String, String)] = [(4, "Такт", "Bar"), (1, "Доля", "Beat"), (0.5, "1/2", "1/2"), (0.25, "1/4", "1/4")]

    var body: some View {
        let grid = job.grid
        VStack(alignment: .leading, spacing: 12) {
            Heading(kicker: job.t("Сетка", "Grid", "Grille"), title: nil,
                    detail: grid?.fixed == true ? job.t("Темп задан вручную", "Tempo set by hand", "Tempo fixé à la main")
                        : grid != nil ? job.t("Темп найден в музыке", "Tempo found in the music", "Tempo détecté dans la musique")
                        : job.t("Темпа нет — задайте его", "No tempo yet — set one", "Pas de tempo — fixez-en un"))
            HStack(spacing: 8) {
                FieldLabel("BPM")
                TextField("80", text: $text).textFieldStyle(.roundedBorder).frame(width: 80).onSubmit(apply)
                Pill(job.t("Задать", "Set", "Fixer"), icon: "metronome", action: apply).disabled(value == nil)
            }
            PillGrid(columns: 1) {
                Pill(job.t("Первая доля такта — на плейхеде", "A bar starts at the playhead", "Une mesure commence à la tête de lecture"), icon: "arrow.down.to.line") {
                    if let bpm = value ?? grid?.bpm { job.setTempo(bpm, downbeat: job.currentTime) }
                }
                .disabled(value == nil && grid == nil)
            }
            FieldLabel(job.t("Шаг привязки", "Snap to", "Aimanter à"))
            HStack(spacing: 6) {
                ForEach(Self.steps, id: \.0) { step, ru, en in
                    Button { job.gridStep = step } label: {
                        Text(job.t(ru, en)).font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(job.gridStep == step ? Color.black : Theme.text)
                            .frame(maxWidth: .infinity).frame(height: 28)
                            .background(job.gridStep == step ? Color.white : Color.white.opacity(0.1), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            PillGrid {
                Pill(job.t("Вся музыка по сетке", "All music onto the grid", "Toute la musique sur la grille"), icon: "square.grid.3x1.below.line.grid.1x2") { job.alignToGrid() }
                    .disabled(grid == nil)
                Pill(job.t("Авто по музыке", "Auto from the music", "Auto d’après la musique"), icon: "waveform") { job.autoTempo() }
                    .disabled(grid?.fixed != true)
            }
        }
        .padding(16)
        .frame(width: 320)
        .onAppear { if let bpm = grid?.bpm { text = abs(bpm - bpm.rounded()) < 0.005 ? String(format: "%.0f", bpm) : String(format: "%.2f", bpm) } }
    }

    private var value: Double? {
        guard let v = Double(text.replacingOccurrences(of: ",", with: ".")), v >= 30, v <= 300 else { return nil }
        return v
    }

    private func apply() { if let value { job.setTempo(value) } }
}
