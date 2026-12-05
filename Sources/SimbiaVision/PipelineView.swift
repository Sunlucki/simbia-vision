import AVFoundation
import AppKit
import ImageIO
import SimbiaCore
import SwiftUI

// MARK: - The ad's stages in the app

extension Pipeline.Stage {
    @MainActor func title(_ job: Job) -> String {
        switch self {
        case .script: return job.t("Сценарий", "Script", "Scénario")
        case .mood: return job.t("Мудборд", "Mood", "Ambiance")
        case .locations: return job.t("Локации", "Locations", "Lieux")
        case .blocking: return "3D"
        case .cast: return job.t("Каст", "Cast", "Casting")
        case .props: return job.t("Реквизит", "Props", "Accessoires")
        case .voice: return job.t("Голос", "Voice", "Voix")
        case .clips: return job.t("Клипы", "Clips", "Clips")
        case .edit: return job.t("Монтаж", "Edit", "Montage")
        case .check: return job.t("Проверка", "Check", "Contrôle")
        }
    }
}

extension Pipeline.Verdict {
    var icon: String {
        switch self {
        case .good: return "hand.thumbsup.fill"
        case .fix: return "pencil"
        case .reject: return "trash"
        }
    }

    var tint: Color {
        switch self {
        case .good: return Theme.done
        case .fix: return Color(red: 1, green: 0.74, blue: 0.25)
        case .reject: return Color(red: 1, green: 0.42, blue: 0.36)
        }
    }

    @MainActor func title(_ job: Job) -> String {
        switch self {
        case .good: return job.t("Хорошо", "Good", "Bien")
        case .fix: return job.t("Исправить", "Fix", "À corriger")
        case .reject: return job.t("Брак", "Reject", "Rebut")
        }
    }

    @MainActor func prompt(_ job: Job) -> String {
        switch self {
        case .good: return job.t("Хорошо — заметка, если нужна", "Good — a note, if any", "Bien — une note, si besoin")
        case .fix: return job.t("Что исправить", "What to fix", "Quoi corriger")
        case .reject: return job.t("Брак — почему", "Reject — why", "Rebut — pourquoi")
        }
    }
}

extension Theme {
    /// A stage finished and confirmed, a take marked good.
    static let done = Color(red: 0.30, green: 0.85, blue: 0.52)
}

extension Job {
    /// The ad the open project belongs to ("VD 10 …" → "vd10"); the pipeline's folder is the workspace's.
    var pipelineAd: String? {
        guard let root = workspace?.root, let url = projectURL else { return nil }
        return Pipeline.ad(forProjectNamed: url.deletingPathExtension().lastPathComponent, root: root)
    }

    /// Looked at twice a second with the project file: a session posted a stage, or picked the marks up.
    func refreshPipeline() {
        guard let root = workspace?.root, let ad = pipelineAd else {
            if board != nil { board = nil; pipelineStage = .edit; pipelineItem = nil }
            pipelineSignature = ""
            return
        }
        let signature = ad + "|" + Pipeline.signature(root: root, ad: ad)
        guard signature != pipelineSignature else { return }
        let first = pipelineSignature.isEmpty || board?.ad != Pipeline.slug(ad)
        pipelineSignature = signature
        let loaded = Pipeline.load(root: root, ad: ad)
        if first, board?.ad != loaded.ad { pipelineStage = .edit; pipelineItem = nil; pipelineTake = nil }
        board = loaded
        pipelineAcks = Pipeline.acks(root: root, ad: ad)
        if let id = pipelineItem, !loaded.items(pipelineStage).contains(where: { $0.id == id }) { pipelineItem = nil; pipelineTake = nil }
        if pipelineStage != .edit, pipelineItem == nil { selectFirst() }
    }

    func setStage(_ stage: Pipeline.Stage) {
        guard stage != pipelineStage else { return }
        if stage != .edit, isPlaying { player.pause() }
        pipelinePlayer.pause()
        pipelineStage = stage
        pipelineItem = nil; pipelineTake = nil; pipelineFull = false
        if stage == .blocking, let root = workspace?.root, let ad = pipelineAd {
            blocking.open(root: root, ad: ad, scene: "S", shot: t("Шот", "Shot", "Plan"), female: t("Женщина", "Woman", "Femme"), male: t("Мужчина", "Man", "Homme"))
        }
        if stage != .edit { selectFirst() }
    }

    /// The first item still waiting for a decision, else the first.
    private func selectFirst() {
        guard let board else { return }
        let items = board.items(pipelineStage)
        if let item = items.first(where: { board.waits($0) }) ?? items.first { select(item) }
    }

    func select(_ item: Pipeline.Item, take: String? = nil) {
        pipelineItem = item.id
        // the take the person chose before, else the one Claude recommends, else the first
        let chosen = take ?? board?.mark(item)?.take ?? item.pick
        pipelineTake = item.takes.first { $0.id == chosen }?.id ?? item.takes.first?.id
        loadPipelineMedia()
    }

    var selectedPipelineItem: Pipeline.Item? {
        guard let id = pipelineItem else { return nil }
        return board?.items(pipelineStage).first { $0.id == id }
    }

    /// The tab of an item on show: the tab of the take in the preview (its first tab for an item that is not picked).
    func pipelineTab(of item: Pipeline.Item) -> String {
        (item.id == pipelineItem ? item.takes.first { $0.id == pipelineTake }?.tab : nil) ?? item.tabs.first ?? ""
    }

    /// The choice on show, on a tab that asks for several: the set of the take in the preview ("" = the tab as a whole).
    func pipelineSet(of item: Pipeline.Item) -> String {
        guard item.id == pipelineItem, let take = item.takes.first(where: { $0.id == pipelineTake }) else { return item.sets(of: pipelineTab(of: item)).first ?? "" }
        return item.set(of: take)
    }

    var selectedPipelineTake: Pipeline.Take? {
        guard let item = selectedPipelineItem else { return nil }
        return item.takes.first { $0.id == pipelineTake } ?? item.takes.first
    }

    /// A video or a sound goes into the preview's own player (the edit's player keeps its place).
    private func loadPipelineMedia() {
        pipelinePlayer.pause()
        guard let item = selectedPipelineItem, item.kind != "image", let take = selectedPipelineTake, let board else {
            pipelinePlayer.replaceCurrentItem(with: nil); return
        }
        pipelinePlayer.replaceCurrentItem(with: AVPlayerItem(url: board.url(take)))
    }

    /// The person's decision about the picked item, with the take shown and (for a clip) the moment it stands at.
    func markPipeline(_ verdict: Pipeline.Verdict, note: String) {
        guard let root = workspace?.root, let ad = pipelineAd, let item = selectedPipelineItem else { return }
        let moment = item.kind == "image" ? nil : pipelinePlayer.currentTime().seconds
        // the decision is about the tab on show (a character's faces, or their sheets)
        // (and, on a tab with several choices, about the pair the shown take is of)
        let tab = pipelineTab(of: item), set = pipelineSet(of: item)
        let mark = Pipeline.Mark(item: item.id, stage: pipelineStage, mark: verdict, note: note.trimmingCharacters(in: .whitespacesAndNewlines),
                                 take: pipelineTake, t: moment.flatMap { $0.isFinite && $0 > 0.05 ? ($0 * 100).rounded() / 100 : nil },
                                 version: item.version(of: tab, set: set), tab: tab.isEmpty ? nil : tab, set: set.isEmpty ? nil : set)
        do {
            try Pipeline.save(mark, root: root, ad: ad)
            // a stage with something to fix is not a finished stage
            if verdict == .fix, board?.state.confirmed[pipelineStage.rawValue] != nil { try Pipeline.confirm(pipelineStage, false, root: root, ad: ad) }
        } catch { show(error.localizedDescription, isError: true); return }
        refreshPipeline()                  // the picked card stays picked: the person goes on when they choose to
    }

    /// A decision made from a card's own menu (a right click): the card and its take are picked, then «good» and «reject»
    /// are marked at once, and «fix» opens the field under the preview for what to change.
    func markPipeline(_ verdict: Pipeline.Verdict, on item: Pipeline.Item, take: String? = nil) {
        if pipelineItem != item.id || (take != nil && take != pipelineTake) { select(item, take: take) }
        if verdict == .fix {
            // after the bar under the preview has taken the newly picked card in
            DispatchQueue.main.async { self.pipelinePending = .fix }
        } else {
            pipelinePending = nil
            markPipeline(verdict, note: "")
        }
    }

    /// Plays or stops the take in the preview's player (from its start when it stands at its end); true = playing now.
    func togglePipelinePlayer() -> Bool {
        let player = pipelinePlayer
        if player.timeControlStatus != .paused { player.pause(); return false }
        if let item = player.currentItem, item.duration.isNumeric, player.currentTime() >= item.duration - CMTime(value: 1, timescale: 10) { player.seek(to: .zero) }
        player.play()
        return true
    }

    func clearPipelineMark() {
        guard let root = workspace?.root, let ad = pipelineAd, let item = selectedPipelineItem else { return }
        Pipeline.removeMark(item: item.id, tab: pipelineTab(of: item), set: pipelineSet(of: item), root: root, ad: ad)
        refreshPipeline()
    }

    func confirmPipelineStage(_ on: Bool) {
        guard let root = workspace?.root, let ad = pipelineAd else { return }
        do { try Pipeline.confirm(pipelineStage, on, root: root, ad: ad) } catch { show(error.localizedDescription, isError: true) }
        refreshPipeline()
    }
}

// MARK: - The stages' slider

/// One row of tabs in a glass track; the glass thumb slides to the stage picked. A stage finished and confirmed is green,
/// one with items waiting for the person shows how many.
struct StageSlider: View {
    @ObservedObject var job: Job
    @Namespace private var thumb

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Pipeline.Stage.allCases) { stage in tab(stage) }
        }
        .padding(4)
        .glassBar(22)
    }

    private func tab(_ stage: Pipeline.Stage) -> some View {
        let on = job.pipelineStage == stage
        let done = stage != .edit && (job.board?.done(stage) ?? false)
        let waiting = stage == .edit ? 0 : (job.board?.waiting(stage) ?? 0)
        return Button {
            withAnimation(Theme.settle) { job.setStage(stage) }
        } label: {
            HStack(spacing: 5) {
                if done { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)) }
                Text(stage.title(job)).lineLimit(1).minimumScaleFactor(0.75)
                if waiting > 0 {
                    Text("\(waiting)").font(.system(size: 10.5, weight: .bold).monospacedDigit())
                        .padding(.horizontal, 5).frame(minWidth: 17, minHeight: 17)
                        .foregroundStyle(.black).background(Color(red: 1, green: 0.74, blue: 0.25), in: Capsule())
                }
            }
            .font(.system(size: 12.5, weight: on ? .bold : .semibold))
            .foregroundStyle(on ? (done ? Color.black : Color.black) : done ? Theme.done : Theme.text.opacity(0.82))
            .padding(.horizontal, 8).frame(maxWidth: .infinity).frame(height: 34)
            .background {
                if on {
                    Capsule().fill(done ? Theme.done : Color.white)
                        .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                        .matchedGeometryEffect(id: "thumb", in: thumb)
                } else if done {
                    Capsule().fill(Theme.done.opacity(0.16))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(done ? job.t("Этап завершён и подтверждён", "Finished and confirmed", "Terminé et confirmé")
              : waiting > 0 ? job.t("Ждут твоей отметки: \(waiting)", "Waiting for you: \(waiting)", "En attente : \(waiting)") : "")
    }
}

// MARK: - A stage in the timeline's place

/// The stage's items as cards; the one picked is shown in the preview, where it is marked.
struct PipelineGrid: View {
    @ObservedObject var job: Job
    /// Each card's picture as it is proportioned (width / height), known once its picture is read: a horizontal shot
    /// is a horizontal card, never cut to a square.
    @State private var aspects: [String: CGFloat] = [:]

    var body: some View {
        let stage = job.pipelineStage
        let items = job.board?.items(stage) ?? []
        VStack(alignment: .leading, spacing: 12) {
            header(stage, items)
            if items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "tray").font(.system(size: 28)).foregroundStyle(Theme.muted)
                    Text(job.t("На этом этапе пока ничего нет", "Nothing on this stage yet", "Rien à cette étape pour l’instant"))
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                    Text(job.t("Сессия выложит сюда кадры и дубли — они появятся сами.", "A session posts frames and takes here — they show up by themselves.", "Une session publie ici images et prises — elles apparaissent d’elles-mêmes."))
                        .font(.system(size: 12.5)).foregroundStyle(Theme.muted)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if stage == .script {
                ScriptFeed(job: job, items: items, summary: job.board?.stages[stage]?.summary)
            } else {
                // every stage is looked at take by take: its items (scenes, people, clips…) are the row to switch between, in
                // the order of the story, and the picked one's takes fill the grid, all at once
                scenes(items)
                if let item = job.selectedPipelineItem { about(item, among: items, always: stage == .cast || stage == .mood, scene: stage != .cast) }
                if let item = job.selectedPipelineItem {
                    // the card's tabs (a character's faces and sheets, a location's place and sheets); the one on show is
                    // the tab of the take in the preview
                    let tabs = item.tabs
                    let tab = job.pipelineTab(of: item)
                    let shown = item.takes.filter { $0.tab == tab }
                    if tabs.count > 1 { tabRow(item, tabs, tab, stage) }
                    let wide = shown.filter { (aspects[item.id + "/" + $0.id] ?? 0) > 1.15 }.count * 2 > shown.count
                    let columns = [GridItem(.adaptive(minimum: wide ? 230 : 138, maximum: wide ? 330 : 190), spacing: 12, alignment: .top)]
                    let sets = item.sets(of: tab)
                    ScrollView {
                        if sets.count > 1 {
                            // a tab that asks for several choices: each pair of variants under its own name, marked on its own
                            // — a cell per choice, its variants inside as A, B…
                            FlowChips(spacing: 12) {
                                ForEach(sets, id: \.self) { set in
                                    let mine = shown.filter { $0.choice == set }
                                    let lit = job.pipelineSet(of: item) == set
                                    VStack(alignment: .leading, spacing: 8) {
                                        setHead(item, tab, set, mine.count)
                                        HStack(alignment: .top, spacing: 8) {
                                            ForEach(Array(mine.enumerated()), id: \.element.id) { k, take in
                                                takeCard(item, take, k, box: wide ? 16.0 / 9 : 9.0 / 16, name: Self.letter(k))
                                                    .frame(width: wide ? 250 : 150)
                                            }
                                        }
                                    }
                                    .padding(10)
                                    .background(Color.white.opacity(lit ? 0.07 : 0.03), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(lit ? Color.white.opacity(0.35) : Theme.rowStroke, lineWidth: 1))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 8)
                        } else {
                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(Array(shown.enumerated()), id: \.element.id) { k, take in takeCard(item, take, k, box: wide ? 16.0 / 9 : 9.0 / 16) }
                            }
                            .padding(.bottom, 8)
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(LinearGradient(colors: [Theme.cardTop, Theme.cardBottom], startPoint: .top, endPoint: .bottom),
                    in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Theme.cardStroke, lineWidth: 1))
    }

    private func header(_ stage: Pipeline.Stage, _ items: [Pipeline.Item]) -> some View {
        let board = job.board
        let waiting = board?.waiting(stage) ?? 0, done = board?.done(stage) ?? false
        let fixes = items.filter { item in board?.marks(item).contains { $0.mark?.mark == .fix } ?? false }.count
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(stage.title(job)).font(.system(size: 19, weight: .bold)).foregroundStyle(Theme.text)
                HStack(spacing: 8) {
                    if let name = board?.stages[stage]?.name, !name.isEmpty { Text(name) }
                    if !items.isEmpty {
                        Text(waiting > 0 ? job.t("ждут отметки: \(waiting) из \(items.count)", "waiting: \(waiting) of \(items.count)", "en attente : \(waiting) sur \(items.count)")
                             : fixes > 0 ? job.t("к исправлению: \(fixes)", "to fix: \(fixes)", "à corriger : \(fixes)")
                             : job.t("всё отмечено", "all marked", "tout est noté"))
                    }
                    if let picked = job.pipelineAcks[stage.rawValue], let posted = board?.stages[stage]?.postedAt, picked >= posted,
                       items.contains(where: { item in board?.marks(item).contains { $0.mark.map { $0.at <= picked } ?? false } ?? false }) {
                        Label(job.t("сессия получила", "picked up by the session", "reçu par la session"), systemImage: "checkmark.circle")
                    }
                }
                .font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            if done {
                Label(job.t("Подтверждено", "Confirmed", "Confirmé"), systemImage: "checkmark.seal.fill")
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.done)
                Pill(job.t("Вернуть в работу", "Reopen", "Rouvrir"), icon: "arrow.uturn.backward") { job.confirmPipelineStage(false) }
            } else if !items.isEmpty {
                Pill(job.t("Всё отмечено — дальше", "All marked — go on", "Tout est noté — suite"), icon: "checkmark", primary: true) { job.confirmPipelineStage(true) }
                    .disabled(!(board?.canConfirm(stage) ?? false) || fixes > 0)
                    .help(fixes > 0 ? job.t("Сначала сессия должна исправить отмеченное", "The session has to fix what is marked first", "La session doit d’abord corriger ce qui est noté")
                          : waiting > 0 ? job.t("Сначала отметь все карточки", "Mark every card first", "Notez d’abord toutes les cartes") : "")
            }
        }
    }

    /// The stage's items in a row, in the order of the story: the picked one's takes are in the grid under it.
    private func scenes(_ items: [Pipeline.Item]) -> some View {
        ScrollViewReader { row in
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                                ForEach(items) { item in
                    let on = job.pipelineItem == item.id
                    let mark = job.board?.mark(item)
                    let shown = item.takes.first { $0.id == (mark?.take ?? item.pick) } ?? item.takes.first
                    let tie = job.selectedPipelineItem.flatMap { Self.tie(between: $0, and: item) }
                    Button { job.select(item) } label: {
                        HStack(spacing: 6) {
                            PipelineThumb(url: shown.flatMap { job.board?.url($0) }, kind: item.kind)
                                .frame(width: 54, height: 40).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    if let scene = item.scene { Text(scene).font(.system(size: 11, weight: .bold)).opacity(0.6) }
                                    Text(item.label).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                }
                                Text(count(item)).font(.system(size: 10.5)).opacity(0.6)
                            }
                            if let tie {
                                // tied to the one picked
                                Image(systemName: "link").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                                    .frame(width: 18, height: 18).background(Self.tieTint, in: Circle())
                                    .help(tie.isEmpty ? job.t("Связан с выбранным", "Tied to the picked one", "Lié à la sélection") : tie)
                            }
                            if let whole = job.board?.verdict(item) {
                                // every tab of the card is decided
                                Image(systemName: whole.icon).font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                                    .frame(width: 18, height: 18).background(whole.tint, in: Circle())
                            } else {
                                Circle().fill(Color(red: 1, green: 0.74, blue: 0.25)).frame(width: 7, height: 7)
                                    .help(job.t("ждёт тебя", "waiting for you", "en attente"))
                            }
                        }
                        .padding(.leading, 4).padding(.trailing, 10).frame(height: 48)
                        .foregroundStyle(on ? Color.black : Theme.text)
                        .background(on ? Color.white : Theme.rowFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(on ? .clear : Theme.rowStroke, lineWidth: 1))
                    }
                    .buttonStyle(BouncyButtonStyle())
                    .contextMenu { marks(item, take: nil) }
                    .id(item.id)
                }
            }
        }
        // the picked card is always in sight
        .onChange(of: job.pipelineItem) { _, id in if let id { withAnimation(Theme.snappy) { row.scrollTo(id, anchor: .center) } } }
        .onAppear { if let id = job.pipelineItem { row.scrollTo(id, anchor: .center) } }
        }
    }

    /// A card's own menu: the three decisions.
    @ViewBuilder private func marks(_ item: Pipeline.Item, take: String?) -> some View {
        Button { job.markPipeline(.good, on: item, take: take) } label: { Label(job.t("Нравится", "Like", "J’aime"), systemImage: Pipeline.Verdict.good.icon) }
        Button { job.markPipeline(.fix, on: item, take: take) } label: { Label(job.t("Редакция…", "Edit…", "À corriger…"), systemImage: Pipeline.Verdict.fix.icon) }
        Button(role: .destructive) { job.markPipeline(.reject, on: item, take: take) } label: { Label(job.t("Удалить", "Reject", "Rejeter"), systemImage: Pipeline.Verdict.reject.icon) }
    }

    /// The tabs of the picked card, under what is said about it: a click shows that tab's takes (and its first take in
    /// the preview).
    private func tabRow(_ item: Pipeline.Item, _ tabs: [String], _ current: String, _ stage: Pipeline.Stage) -> some View {
        HStack(spacing: 6) {
            ForEach(tabs, id: \.self) { tab in
                let on = tab == current
                let count = item.takes.filter { $0.tab == tab }.count
                Button {
                    let mine = item.takes.filter { $0.tab == tab }
                    // the take the person marked or the session recommends, when it is on this tab
                    let chosen = [job.board?.mark(item, tab: tab, set: item.sets(of: tab).first ?? "")?.take, item.pick].compactMap { $0 }.first { id in mine.contains { $0.id == id } }
                    if let take = chosen ?? mine.first?.id { job.select(item, take: take) }
                } label: {
                    HStack(spacing: 5) {
                        Text(tabName(tab, stage)).font(.system(size: 12.5, weight: .semibold))
                        Text("\(count)").font(.system(size: 11, weight: .semibold)).opacity(0.55)
                        // each tab is decided on its own (one with several choices: once all of them are)
                        if let mark = job.board?.verdict(item, tab: tab) {
                            Image(systemName: mark.icon).font(.system(size: 8, weight: .bold)).foregroundStyle(.black)
                                .frame(width: 16, height: 16).background(mark.tint, in: Circle())
                        } else {
                            Circle().fill(Color(red: 1, green: 0.74, blue: 0.25)).frame(width: 7, height: 7)
                        }
                    }
                    .padding(.horizontal, 12).frame(height: 30)
                    .foregroundStyle(on ? Color.black : Theme.text)
                    .background(on ? Color.white : Color.white.opacity(0.1), in: Capsule())
                }
                .buttonStyle(BouncyButtonStyle())
            }
            Spacer(minLength: 0)
        }
    }

    /// Over one choice's variants: its name, how many there are, and its own mark (the one being decided now is lit).
    private func setHead(_ item: Pipeline.Item, _ tab: String, _ set: String, _ count: Int) -> some View {
        let on = job.pipelineSet(of: item) == set
        return HStack(spacing: 6) {
            Text(set).font(.system(size: 12.5, weight: .bold)).foregroundStyle(on ? Theme.text : Theme.muted)
            Text("\(count)").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.muted)
            if let mark = job.board?.mark(item, tab: tab, set: set) {
                Image(systemName: mark.mark.icon).font(.system(size: 8, weight: .bold)).foregroundStyle(.black)
                    .frame(width: 16, height: 16).background(mark.mark.tint, in: Circle())
                if !mark.note.isEmpty { Text(mark.note).font(.system(size: 11.5)).foregroundStyle(Theme.muted).lineLimit(1) }
            } else {
                Circle().fill(Color(red: 1, green: 0.74, blue: 0.25)).frame(width: 7, height: 7)
                    .help(job.t("ждёт тебя", "waiting for you", "en attente"))
            }
        }
    }

    /// A variant's name inside its cell: A, B, C…
    static func letter(_ index: Int) -> String { index < 26 ? String(UnicodeScalar(UInt8(65 + index))) : "\(index + 1)" }

    private func tabName(_ tab: String, _ stage: Pipeline.Stage) -> String {
        switch tab {
        case "": return stage == .cast ? job.t("Лица", "Faces", "Visages") : stage == .locations ? job.t("Место", "Place", "Lieu") : job.t("Дубли", "Takes", "Prises")
        case "sheet": return job.t("Листы", "Sheets", "Planches")
        default: return tab
        }
    }

    /// "дублей: 3 · v2"
    private func count(_ item: Pipeline.Item) -> String {
        let takes = job.t("дублей: \(item.takes.count)", "\(item.takes.count) take(s)", "\(item.takes.count) prise(s)")
        return item.version > 1 ? takes + " · v\(item.version)" : takes
    }

    /// The colour of a tie between two cards.
    private static let tieTint = Color(red: 0.36, green: 0.62, blue: 1)

    /// How two items of a stage are tied (either may name the other): the tie's words, "" when none are given, nil when
    /// they are not tied.
    static func tie(between a: Pipeline.Item, and b: Pipeline.Item) -> String? {
        guard a.id != b.id else { return nil }
        if let link = a.links?.first(where: { $0.to == b.id }) { return link.how ?? "" }
        if let link = b.links?.first(where: { $0.to == a.id }) { return link.how ?? "" }
        return nil
    }

    /// Under the row of cards, about the picked one: who they are (`scene`: what the scene is), what they do in the story
    /// (what happens in it), and who they are tied to
    /// (those cards carry the tie's mark in the row; a click on a name goes to them). `always`: the cast shows it even
    /// when the session has written nothing yet.
    @ViewBuilder private func about(_ item: Pipeline.Item, among items: [Pipeline.Item], always: Bool, scene: Bool) -> some View {
        let text = item.about ?? (always ? item.note : nil)
        let ties: [(other: Pipeline.Item, how: String)] = items.compactMap { other in Self.tie(between: item, and: other).map { (other, $0) } }
        if always || text != nil || item.role != nil || !ties.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                line(scene ? "text.alignleft" : "person.text.rectangle", text ?? job.t("Описания пока нет — сессия добавит его.", "No description yet — a session will add it.", "Pas encore de description."),
                     dim: text == nil)
                if let role = item.role, !role.isEmpty {
                    line(scene ? "film" : "theatermasks", role, dim: false)
                } else if always {
                    line(scene ? "film" : "theatermasks", scene ? job.t("Что происходит в сцене, не указано.", "What happens in the scene is not given.", "Ce qui se passe n’est pas indiqué.")
                         : job.t("Роль не указана.", "No role given.", "Rôle non indiqué."), dim: true)
                }
                if !ties.isEmpty {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "link").font(.system(size: 12, weight: .semibold)).foregroundStyle(Self.tieTint).frame(width: 18)
                        FlowChips(spacing: 6) {
                            ForEach(ties, id: \.other.id) { tie in
                                Button { job.select(tie.other) } label: {
                                    HStack(spacing: 5) {
                                        Text(tie.other.label).font(.system(size: 12, weight: .semibold))
                                        if !tie.how.isEmpty { Text(tie.how).font(.system(size: 12)).opacity(0.7) }
                                    }
                                    .padding(.horizontal, 9).frame(height: 24).foregroundStyle(Theme.text)
                                    .background(Color.white.opacity(0.1), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                } else if always {
                    line("link", scene ? job.t("Связей с другими сценами нет.", "Tied to no other scene.", "Aucun lien avec une autre scène.")
                         : job.t("Связей с другими персонажами нет.", "Tied to no one.", "Aucun lien."), dim: true)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
        }
    }

    private func line(_ icon: String, _ text: String, dim: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.muted).frame(width: 18)
            Text(text).font(.system(size: 12.5)).foregroundStyle(dim ? Theme.muted : Theme.text).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// One take of the picked scene as a card of the grid: the one in the preview is outlined, the session's
    /// pick starred, the one the person marked carries the mark.
    private func takeCard(_ item: Pipeline.Item, _ take: Pipeline.Take, _ index: Int, box: CGFloat, name: String? = nil) -> some View {
        let on = take.id == job.pipelineTake
        let mark = job.board?.mark(item, tab: take.tab, set: item.set(of: take)).flatMap { $0.take == take.id ? $0 : nil }
        return Button { job.select(item, take: take.id) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear.aspectRatio(box, contentMode: .fit)
                    .overlay {
                        PipelineThumb(url: job.board?.url(take), kind: item.kind) { aspect in
                            let key = item.id + "/" + take.id
                            if aspects[key] != aspect { aspects[key] = aspect }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        if let mark {
                            Image(systemName: mark.mark.icon).font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
                                .frame(width: 24, height: 24).background(mark.mark.tint, in: Circle()).padding(6)
                        }
                    }
                HStack(spacing: 5) {
                    Text(name ?? take.label ?? job.t("Дубль \(index + 1)", "Take \(index + 1)", "Prise \(index + 1)")).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    if item.pick == take.id || (name != nil && (take.label ?? "").contains("★")) {
                        Image(systemName: "star.fill").font(.system(size: 9)).foregroundStyle(Color(red: 1, green: 0.8, blue: 0.3))
                            .help(job.t("Этот дубль советует сессия", "The session recommends this take", "La session recommande cette prise"))
                    }
                }
            }
            .padding(8)
            .background(on ? Color.white.opacity(0.16) : Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(on ? Color.white.opacity(0.85) : Theme.rowStroke, lineWidth: on ? 2 : 1))
        }
        .buttonStyle(BouncyButtonStyle())
        .contextMenu { marks(item, take: take.id) }
    }
}

// MARK: - The script as one feed

/// The «Сценарий» tab: text first. On top the story in a few sentences with the original reference beside it; under it
/// the scenes one after another, top to bottom, down a timeline on the left (the scene, when it starts) — what happens
/// and what is said in large type, the scene's pictures and videos small at the right. A click on a scene or a picture
/// puts it in the preview, where it is marked.
struct ScriptFeed: View {
    @ObservedObject var job: Job
    let items: [Pipeline.Item]
    let summary: String?

    private static let waiting = Color(red: 1, green: 0.74, blue: 0.25)

    /// The original the script is written from: it sits with the summary, not among the scenes.
    private var reference: Pipeline.Item? {
        items.first { $0.id.lowercased().hasPrefix("ref") || $0.label.lowercased().contains("референс") || $0.label.lowercased().contains("reference") }
    }

    var body: some View {
        let reference = reference
        let scenes = items.filter { $0.id != reference?.id }
        let lengths = scenes.map { Self.seconds($0.label) }
        let timed = !lengths.isEmpty && lengths.allSatisfy { $0 != nil }
        let starts = lengths.reduce(into: [0.0]) { $0.append(($0.last ?? 0) + ($1 ?? 0)) }
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                story(reference, scenes: scenes.count, length: timed ? starts.last : nil)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(scenes.enumerated()), id: \.element.id) { k, item in
                        row(item, number: k + 1, start: timed ? starts[k] : nil, last: k == scenes.count - 1)
                    }
                }
            }
            .padding(.bottom, 12)
        }
    }

    // MARK: The story

    private func story(_ reference: Pipeline.Item?, scenes: Int, length: Double?) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(job.t("История", "The story", "L’histoire").uppercased()).font(.system(size: 11, weight: .bold)).kerning(0.8).foregroundStyle(Theme.muted)
                    Text([job.t("сцен: \(scenes)", "\(scenes) scenes", "\(scenes) scènes"), length.map { "≈ " + Self.clock($0) }].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.faint)
                }
                if let summary, !summary.isEmpty {
                    Text(summary).font(.system(size: 16.5, weight: .medium)).lineSpacing(5).foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } else {
                    Text(job.t("Саммари пока нет — сессия добавит 3–5 предложений про историю.", "No summary yet — a session will add 3–5 sentences about the story.", "Pas encore de résumé — une session ajoutera 3 à 5 phrases sur l’histoire."))
                        .font(.system(size: 14)).foregroundStyle(Theme.muted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let reference {
                let on = job.pipelineItem == reference.id
                let take = reference.takes.first { $0.id == reference.pick } ?? reference.takes.first
                Button { job.select(reference) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        PipelineThumb(url: take.flatMap { job.board?.url($0) }, kind: reference.kind)
                            .frame(width: 84, height: 112).clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(Image(systemName: "play.fill").font(.system(size: 13)).foregroundStyle(.white).opacity(reference.kind == "video" ? 0.9 : 0)
                                .shadow(color: .black.opacity(0.6), radius: 3))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(on ? Color.white : Theme.rowStroke, lineWidth: on ? 2 : 1))
                        Text(job.t("Оригинал", "The original", "L’original")).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.text.opacity(0.85))
                    }
                }
                .buttonStyle(BouncyButtonStyle())
                .help(job.t("Оригинальный референс: клик — смотреть в превью", "The original reference: click to watch it in the preview", "La référence d’origine : cliquer pour la voir dans l’aperçu"))
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
    }

    // MARK: A scene

    private func row(_ item: Pipeline.Item, number: Int, start: Double?, last: Bool) -> some View {
        let on = job.pipelineItem == item.id
        let verdict = job.board?.verdict(item)
        return HStack(alignment: .top, spacing: 12) {
            // the timeline: the scene and when it starts, a dot on the line that runs down the feed
            VStack(alignment: .trailing, spacing: 2) {
                Text(item.scene ?? "\(number)").font(.system(size: 14, weight: .bold)).foregroundStyle(on ? Theme.text : Theme.text.opacity(0.85)).lineLimit(1)
                if let start { Text(Self.clock(start)).font(.system(size: 11).monospacedDigit()).foregroundStyle(Theme.muted) }
            }
            .frame(width: 58, alignment: .trailing).padding(.top, 9)
            ZStack(alignment: .top) {
                Rectangle().fill(Color.white.opacity(0.16)).frame(width: 2).frame(maxHeight: .infinity)
                    .padding(.top, number == 1 ? 14 : 0).padding(.bottom, last ? 0 : -1)
                    .opacity(last && number == 1 ? 0 : 1)
                Circle().fill(verdict?.tint ?? Self.waiting).frame(width: on ? 13 : 10, height: on ? 13 : 10)
                    .overlay(Circle().stroke(Color.black.opacity(0.75), lineWidth: 2))
                    .padding(.top, on ? 10.5 : 12)
                    .help(verdict == nil ? job.t("ждёт тебя", "waiting for you", "en attente") : "")
            }
            .frame(width: 14)
            Button { job.select(item) } label: {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading, spacing: 7) {
                        if let about = Self.plain(item.about, scene: item.scene), !about.isEmpty {
                            Text(about).font(.system(size: 13.5)).foregroundStyle(Theme.text.opacity(0.72)).fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(Array(Self.lines(item.role).enumerated()), id: \.offset) { _, line in
                            VStack(alignment: .leading, spacing: 1) {
                                if let who = line.who {
                                    Text(who).font(.system(size: 10.5, weight: .bold)).kerning(0.7).foregroundStyle(Theme.muted)
                                }
                                Text(line.text).font(.system(size: 18, weight: .semibold)).lineSpacing(3).foregroundStyle(Theme.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Text(Self.caption(item)).font(.system(size: 11)).foregroundStyle(Theme.faint).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    thumbs(item)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Color.white.opacity(on ? 0.09 : 0.001), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(on ? 0.4 : 0), lineWidth: 1))
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button { job.markPipeline(.good, on: item) } label: { Label(job.t("Нравится", "Like", "J’aime"), systemImage: Pipeline.Verdict.good.icon) }
                Button { job.markPipeline(.fix, on: item) } label: { Label(job.t("Редакция…", "Edit…", "À corriger…"), systemImage: Pipeline.Verdict.fix.icon) }
                Button(role: .destructive) { job.markPipeline(.reject, on: item) } label: { Label(job.t("Удалить", "Reject", "Rejeter"), systemImage: Pipeline.Verdict.reject.icon) }
            }
            .padding(.bottom, last ? 0 : 10)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The scene's pictures and videos, small: the first few, the one in the preview outlined.
    private func thumbs(_ item: Pipeline.Item) -> some View {
        let shown = Array(item.takes.prefix(4))
        return HStack(alignment: .top, spacing: 5) {
            ForEach(shown) { take in
                let on = job.pipelineItem == item.id && job.pipelineTake == take.id
                PipelineThumb(url: job.board?.url(take), kind: item.kind)
                    .frame(width: 42, height: 56).clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(on ? Color.white : Theme.rowStroke, lineWidth: on ? 2 : 1))
                    .onTapGesture { job.select(item, take: take.id) }
                    .help(take.label ?? "")
            }
            if item.takes.count > shown.count {
                Text("+\(item.takes.count - shown.count)").font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.muted)
                    .frame(width: 26, height: 56)
            }
        }
    }

    // MARK: Reading the posted text

    /// What is said in the scene, line by line: «WOMAN: …» is who says it and what; a line without a name is told plainly.
    static func lines(_ role: String?) -> [(who: String?, text: String)] {
        guard let role, !role.isEmpty else { return [] }
        return role.components(separatedBy: " / ").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { part in
            guard let colon = part.firstIndex(of: ":"), part.distance(from: part.startIndex, to: colon) <= 24 else { return (nil, part) }
            let who = String(part[..<colon]), said = part[part.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !said.isEmpty, who == who.uppercased(), who.rangeOfCharacter(from: .letters) != nil else { return (nil, part) }
            return (who, said.trimmingCharacters(in: CharacterSet(charactersIn: "«»\"“”")))
        }
    }

    /// What happens in the scene without what the timeline already says: a leading «VD 765-768 · C1 · » is dropped.
    static func plain(_ about: String?, scene: String?) -> String? {
        guard var parts = about?.components(separatedBy: " · ") else { return nil }
        while parts.count > 1, let first = parts.first, first.uppercased().hasPrefix("VD ") || first.caseInsensitiveCompare(scene ?? "") == .orderedSame { parts.removeFirst() }
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// The scene's length as its label gives it ("C10 · 27 с · …", "12.5 s").
    static func seconds(_ label: String) -> Double? {
        guard let m = label.range(of: #"(?<![\w.,])\d+(?:[.,]\d+)?\s*(?:с|сек|s|sec)(?![\wа-яё])"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        return Double(label[m].filter { $0.isNumber || $0 == "." || $0 == "," }.replacingOccurrences(of: ",", with: "."))
    }

    static func clock(_ t: Double) -> String { String(format: "%d:%02d", Int(t.rounded()) / 60, Int(t.rounded()) % 60) }

    /// The small line under a scene: its label without the scene's own name, and how many pictures it has.
    private static func caption(_ item: Pipeline.Item) -> String {
        var parts = item.label.components(separatedBy: " · ")
        if let scene = item.scene, parts.first?.caseInsensitiveCompare(scene) == .orderedSame { parts.removeFirst() }
        return parts.joined(separator: " · ")
    }
}

// MARK: - The picked take in the preview

/// Over the edit's picture while a stage is open: the take at full quality from the disk, and the marks under it.
struct PipelinePreview: View {
    @ObservedObject var job: Job
    @State private var playing = false
    /// The shown picture is wider than the preview: it fills the height here (its sides are cut), and can be opened
    /// across the whole window.
    @State private var wide = false

    var body: some View {
        ZStack {
            Color.black
            if let item = job.selectedPipelineItem, let take = job.selectedPipelineTake, let url = job.board?.url(take) {
                switch item.kind {
                case "video":
                    PipelinePlayerView(player: job.pipelinePlayer, fill: true)
                        .onTapGesture { toggle() }
                        .task(id: url) { wide = await PipelinePictures.small(url, video: true).map { $0.size.width > $0.size.height } ?? false }
                case "audio":
                    VStack(spacing: 14) {
                        Image(systemName: playing ? "waveform" : "waveform.circle").font(.system(size: 60)).foregroundStyle(Theme.text)
                            .symbolEffect(.variableColor, isActive: playing)
                        Text(take.label ?? item.label).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                    .onTapGesture { toggle() }
                default:
                    PipelineImage(url: url, fill: true) { wide = $0 > 0.7 }
                }
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        if let scene = item.scene { Text(scene).font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.muted) }
                        Text(item.label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                        if item.takes.count > 1, let k = item.takes.firstIndex(where: { $0.id == take.id }) {
                            Text("· \(take.label ?? "\(k + 1)")").font(.system(size: 12.5)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 14).frame(height: 34).glassBar(17)
                    .padding(.top, 12)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        if wide, item.kind != "audio" {
                            Button { withAnimation(Theme.settle) { job.pipelineFull = true } } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(Theme.text).frame(width: 34, height: 34).glassBar(17)
                            }
                            .buttonStyle(BouncyButtonStyle()).padding(.top, 12).padding(.trailing, 12)
                            .help(job.t("Весь кадр — на всё окно", "The whole picture, across the window", "Toute l’image, sur toute la fenêtre"))
                        }
                    }
                    if let note = item.note, !note.isEmpty {
                        Text(note).font(.system(size: 12)).foregroundStyle(Theme.text).multilineTextAlignment(.center)
                            .padding(.horizontal, 12).padding(.vertical, 7).glassBar(12).padding(.top, 6).padding(.horizontal, 12)
                    }
                    Spacer()
                    if item.kind != "image" {
                        Button { toggle() } label: {
                            Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 17, weight: .bold))
                                .foregroundStyle(.black).frame(width: 46, height: 46).background(Color.white, in: Circle())
                        }
                        .buttonStyle(BouncyButtonStyle()).padding(.bottom, 10)
                    }
                    // a clip can take its 3D shot's place in the edit
                    if item.kind == "video", !job.animaticShots.isEmpty {
                        Menu {
                            ForEach(job.animaticShots, id: \.id) { a in
                                Button((a.shot.label ?? a.id) + (a.drawn ? "" : job.t(" · уже видео", " · a clip already", " · déjà un clip"))) { job.replaceAnimatic(a.id, with: url) }
                            }
                        } label: {
                            Label(job.t("В монтаж вместо 3D-шота", "Into the edit, for a 3D shot", "Dans le montage, à la place d’un plan 3D"), systemImage: "arrow.triangle.swap")
                                .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.text)
                        }
                        .menuStyle(.borderlessButton).fixedSize()
                        .padding(.horizontal, 14).frame(height: 36).glassBar(18).padding(.bottom, 8)
                    }
                    MarkBar(job: job, item: item).padding(.horizontal, 12).padding(.bottom, 12)
                }
            } else {
                Text(job.t("Выбери карточку справа", "Pick a card on the right", "Choisissez une carte à droite"))
                    .font(.system(size: 14)).foregroundStyle(Theme.muted)
            }
        }
        .onChange(of: job.pipelineItem) { _, _ in playing = false }
        .onChange(of: job.pipelineTake) { _, _ in playing = false }
        .onDisappear { job.pipelinePlayer.pause() }
    }

    private func toggle() { playing = job.togglePipelinePlayer() }
}

/// Good · fix · reject, as icons in a row. A press opens that one across the whole width as a field for the note, with
/// «back» (takes the press back) on its left and «confirm» on its right: nothing is recorded before the confirm.
struct MarkBar: View {
    @ObservedObject var job: Job
    let item: Pipeline.Item
    @State private var note = ""
    @FocusState private var typing: Bool
    @Namespace private var shape

    var body: some View {
        let current = job.board?.mark(item, tab: job.pipelineTab(of: item), set: job.pipelineSet(of: item))
        let pending = job.pipelinePending
        HStack(spacing: 10) {
            if let pending {
                round("chevron.left", tint: nil) { close() }
                    .help(job.t("Назад — отменить нажатие", "Back — take the press back", "Retour — annuler"))
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
                HStack(spacing: 8) {
                    Image(systemName: pending.icon).font(.system(size: 14, weight: .bold)).foregroundStyle(pending.tint)
                        .matchedGeometryEffect(id: pending.rawValue + "-icon", in: shape)
                    TextField("", text: $note, prompt: Text(pending.prompt(job)).foregroundStyle(Color.white.opacity(0.5)))
                        .textFieldStyle(.plain).font(.system(size: 13.5)).foregroundStyle(Theme.text)
                        .focused($typing)
                        .onSubmit { confirm(pending) }
                        .onExitCommand { close() }
                }
                .padding(.horizontal, 14).frame(maxWidth: .infinity).frame(height: 44)
                .glassBar(22)
                .overlay(Capsule().stroke(pending.tint.opacity(0.7), lineWidth: 1.5))
                .matchedGeometryEffect(id: pending.rawValue, in: shape)
                round("checkmark", tint: pending.tint) { confirm(pending) }
                    .help(job.t("Подтвердить (Enter)", "Confirm (Return)", "Confirmer (Entrée)"))
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            } else {
                Spacer(minLength: 0)
                ForEach(Pipeline.Verdict.allCases, id: \.self) { verdict in
                    let on = current?.mark == verdict
                    Button { open(verdict, current) } label: {
                        Image(systemName: verdict.icon).font(.system(size: 16, weight: .bold))
                            .foregroundStyle(on ? Color.black : verdict.tint)
                            .matchedGeometryEffect(id: verdict.rawValue + "-icon", in: shape)
                            .frame(width: 58, height: 44)
                            .background { if on { Capsule().fill(verdict.tint) } }
                            .glassBar(22)
                            .matchedGeometryEffect(id: verdict.rawValue, in: shape)
                    }
                    .buttonStyle(BouncyButtonStyle())
                    .help(verdict.title(job))
                }
                Spacer(minLength: 0)
            }
        }
        .animation(Theme.settle, value: pending)
        .onChange(of: item.id) { _, _ in job.pipelinePending = nil; note = "" }
        // opened from a card's menu: the field is ready to type in
        .onChange(of: job.pipelinePending) { _, now in
            guard let now, !typing else { return }
            note = current?.mark == now ? current?.note ?? "" : ""
            typing = true
        }
    }

    private func round(_ icon: String, tint: Color?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 14, weight: .bold))
                .foregroundStyle(tint == nil ? Theme.text : Color.black)
                .frame(width: 44, height: 44)
                .background { if let tint { Circle().fill(tint) } }
                .glassBar(22)
        }
        .buttonStyle(BouncyButtonStyle())
    }

    private func open(_ verdict: Pipeline.Verdict, _ current: Pipeline.Mark?) {
        note = current?.mark == verdict ? current?.note ?? "" : ""
        job.pipelinePending = verdict
        typing = true
    }

    private func close() { job.pipelinePending = nil; note = ""; typing = false }

    private func confirm(_ verdict: Pipeline.Verdict) {
        job.markPipeline(verdict, note: note)
        close()
    }
}

// MARK: - Pictures

/// A take's picture, small, for the cards: an image as it is, a video's first frame, a sound's sign.
struct PipelineThumb: View {
    let url: URL?
    let kind: String
    /// Told the picture's proportions (width / height) once it is read.
    var onAspect: ((CGFloat) -> Void)?
    @State private var image: NSImage?
    @State private var missing = false

    var body: some View {
        ZStack {
            // (the picture fills the card's box without widening it)
            Color.white.opacity(0.06)
                .overlay { if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) } }
                .clipped()
            if image != nil {
                EmptyView()
            } else if kind == "audio" {
                Image(systemName: "waveform").font(.system(size: 22)).foregroundStyle(Theme.muted)
            } else if missing {
                VStack(spacing: 4) {
                    Image(systemName: "questionmark.folder").font(.system(size: 20))
                    Text("нет файла").font(.system(size: 10.5))
                }
                .foregroundStyle(Theme.flag)
            }
            if kind == "video", image != nil {
                Image(systemName: "play.fill").font(.system(size: 13)).foregroundStyle(.white)
                    .frame(width: 30, height: 30).background(Color.black.opacity(0.55), in: Circle())
            }
        }
        .task(id: url) {
            image = nil; missing = false
            guard let url, kind != "audio" else { return }
            let found = await PipelinePictures.small(url, video: kind == "video")
            if Task.isCancelled { return }
            image = found; missing = found == nil
            if let found, found.size.height > 0 { onAspect?(min(2.4, max(0.45, found.size.width / found.size.height))) }
        }
    }
}

/// The take's image, whole, in the preview.
struct PipelineImage: View {
    let url: URL
    /// Fills the box's height (a wide picture's sides are cut, and it follows the pointer left and right so every part
    /// of it can be seen); off = the whole picture inside the box.
    var fill = false
    /// Told the picture's proportions (width / height) once it is read.
    var onAspect: ((CGFloat) -> Void)?
    @State private var image: NSImage?
    /// Where the pointer is across the box, 0…1 (0.5 = the middle, and nothing under the pointer).
    @State private var look: CGFloat = 0.5

    var body: some View {
        GeometryReader { proxy in
            let box = proxy.size
            if let image, image.size.height > 0 {
                if fill {
                    // as tall as the box; what is wider than it slides under the pointer
                    let width = max(box.width, box.height * image.size.width / image.size.height)
                    Image(nsImage: image).resizable()
                        .frame(width: width, height: max(box.height, width * image.size.height / image.size.width))
                        .offset(x: (0.5 - look) * (width - box.width))
                        .frame(width: box.width, height: box.height)
                        .clipped()
                        .animation(.interactiveSpring(response: 0.28, dampingFraction: 0.86), value: look)
                } else {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(width: box.width, height: box.height)
                }
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            guard fill else { return }
            switch phase {
            case .active(let point): look = min(1, max(0, point.x / max(1, lastWidth)))
            case .ended: look = 0.5
            }
        }
        .background(GeometryReader { proxy in Color.clear.onAppear { lastWidth = proxy.size.width }.onChange(of: proxy.size.width) { _, w in lastWidth = w } })
        .task(id: url) {
            look = 0.5
            let found = await PipelinePictures.large(url)
            if Task.isCancelled { return }
            image = found
            if let found, found.size.height > 0 { onAspect?(found.size.width / found.size.height) }
        }
    }

    @State private var lastWidth: CGFloat = 1
}

// MARK: - The whole window

/// A wide picture across the whole window: the takes down the right edge, the marks at the bottom in the middle, close at
/// the top right (or Esc).
struct PipelineFullView: View {
    @ObservedObject var job: Job
    @State private var playing = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.96).ignoresSafeArea()
            if let item = job.selectedPipelineItem, let take = job.selectedPipelineTake, let url = job.board?.url(take) {
                Group {
                    if item.kind == "video" {
                        PipelinePlayerView(player: job.pipelinePlayer, fill: false).onTapGesture { playing = job.togglePipelinePlayer() }
                    } else {
                        PipelineImage(url: url)
                    }
                }
                .padding(.top, 20).padding(.bottom, 84).padding(.leading, 24).padding(.trailing, item.takes.count > 1 ? 148 : 24)

                if item.takes.count > 1 {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 10) {
                            ForEach(Array(item.takes.enumerated()), id: \.element.id) { k, other in
                                let on = other.id == take.id
                                Button { job.select(item, take: other.id) } label: {
                                    Color.clear.aspectRatio(16.0 / 9, contentMode: .fit)
                                        .overlay { PipelineThumb(url: job.board?.url(other), kind: item.kind) }
                                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(on ? Color.white : Theme.rowStroke, lineWidth: on ? 2.5 : 1))
                                        .overlay(alignment: .bottomLeading) {
                                            HStack(spacing: 3) {
                                                Text(other.label ?? "\(k + 1)")
                                                if item.pick == other.id { Image(systemName: "star.fill").font(.system(size: 8)).foregroundStyle(Color(red: 1, green: 0.8, blue: 0.3)) }
                                            }
                                            .font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                                            .padding(.horizontal, 6).frame(height: 18).background(Color.black.opacity(0.6), in: Capsule()).padding(5)
                                        }
                                }
                                .buttonStyle(BouncyButtonStyle())
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(width: 112)
                    .padding(.top, 76).padding(.bottom, 84).padding(.trailing, 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                }

                VStack {
                    HStack(spacing: 6) {
                        if let scene = item.scene { Text(scene).font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.muted) }
                        Text(item.label).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
                    }
                    .padding(.horizontal, 14).frame(height: 34).glassBar(17).padding(.top, 20)
                    Spacer()
                    HStack(spacing: 12) {
                        if item.kind == "video" {
                            Button { playing = job.togglePipelinePlayer() } label: {
                                Image(systemName: playing ? "pause.fill" : "play.fill").font(.system(size: 15, weight: .bold))
                                    .foregroundStyle(.black).frame(width: 44, height: 44).background(Color.white, in: Circle())
                            }
                            .buttonStyle(BouncyButtonStyle())
                        }
                        MarkBar(job: job, item: item).frame(width: 460)
                    }
                    .padding(.bottom, 22)
                }
            }
            Button { close() } label: {
                Image(systemName: "xmark").font(.system(size: 14, weight: .bold)).foregroundStyle(Theme.text)
                    .frame(width: 40, height: 40).glassBar(20)
            }
            .buttonStyle(BouncyButtonStyle())
            .keyboardShortcut(.cancelAction)
            .help(job.t("Закрыть (Esc)", "Close (Esc)", "Fermer (Échap)"))
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        }
        .onChange(of: job.pipelineItem) { _, new in playing = false; if new == nil { close() } }
        .onChange(of: job.pipelineTake) { _, _ in playing = false }
    }

    private func close() { withAnimation(Theme.settle) { job.pipelineFull = false } }
}

enum PipelinePictures {
    nonisolated(unsafe) private static let cache = NSCache<NSString, NSImage>()

    private static func key(_ url: URL, _ side: Int) -> NSString {
        let stamp = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(side)|\(stamp)" as NSString
    }

    private static func decode(_ url: URL, side: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func small(_ url: URL, video: Bool) async -> NSImage? {
        let k = key(url, 420)
        if let hit = cache.object(forKey: k) { return hit }
        let made: NSImage?
        if video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 420, height: 420)
            made = (try? await generator.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image).map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        } else {
            made = await Task.detached(priority: .userInitiated) { decode(url, side: 420) }.value
        }
        if let made { cache.setObject(made, forKey: k) }
        return made
    }

    static func large(_ url: URL) async -> NSImage? {
        let k = key(url, 2400)
        if let hit = cache.object(forKey: k) { return hit }
        let made = await Task.detached(priority: .userInitiated) { decode(url, side: 2400) }.value
        if let made { cache.setObject(made, forKey: k) }
        return made
    }
}

private struct PipelinePlayerView: NSViewRepresentable {
    let player: AVPlayer
    /// Fills the box (a wide clip's sides are cut); off = the whole picture.
    var fill = false

    func makeNSView(context: Context) -> Canvas { Canvas(player: player) }
    func updateNSView(_ view: Canvas, context: Context) {
        view.playerLayer.player = player
        view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }

    final class Canvas: NSView {
        let playerLayer: AVPlayerLayer
        init(player: AVPlayer) {
            playerLayer = AVPlayerLayer(player: player)
            super.init(frame: .zero)
            wantsLayer = true
            layer = playerLayer
            playerLayer.videoGravity = .resizeAspect
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}

/// Chips one after another, wrapping to the next line when the row is full.
private struct FlowChips: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, in: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, at) in zip(subviews, place(subviews, in: bounds.width).points) {
            view.place(at: CGPoint(x: bounds.minX + at.x, y: bounds.minY + at.y), proposal: .unspecified)
        }
    }

    private func place(_ subviews: Subviews, in width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0, points: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += row + spacing; row = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing; row = max(row, size.height); widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + row), points)
    }
}
