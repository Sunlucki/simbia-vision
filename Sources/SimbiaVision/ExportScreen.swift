import AppKit
import SimbiaCore
import SwiftUI

extension Job {
    /// «Экспорт» after the checks: the export window over the whole editor.
    func openExport(plain: Bool) {
        player.pause()
        plainExport = plain
        exportDone = nil
        withAnimation(Theme.settle) { exportOpen = true }
    }

    /// «Закрыть»: an export that is running is cancelled, and the editor comes back.
    func closeExport() {
        exportTask?.cancel()
        exportTask = nil
        withAnimation(Theme.settle) { exportOpen = false }
    }

    /// Where the window proposes to save: the folder chosen last time, else the workspace's Exports, else the project's folder.
    var exportFolder: URL {
        if let path = UserDefaults.standard.string(forKey: "export.folder"),
           FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        if let exports = workspace?.exports, FileManager.default.fileExists(atPath: exports.path) { return exports }
        if let projectURL { return projectURL.deletingLastPathComponent() }
        if let video { return video.deletingLastPathComponent() }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: "Movies")
    }

    /// The size a plain video (no project of ours) has to keep its proportions: its own.
    var exportCanvas: SimbiaCore.Canvas {
        if let project, !plainExport { return project.canvas }
        var c = SimbiaCore.Canvas()
        c.width = Int(videoSize.width.rounded()); c.height = Int(videoSize.height.rounded())
        c.fps = project?.canvas.fps ?? 30
        return c
    }
}

/// The export settings in place of the header and the timeline (the preview stays on the left): the file's name and
/// folder, what the footage on the timeline is, the size and rate of the export, and the big button that starts it.
struct ExportScreen: View {
    @ObservedObject var job: Job
    @State private var name = ""
    @State private var folder: URL?
    @State private var shortSide = 1080
    @State private var mbps = 10.0
    @State private var sources: [(name: String, source: ExportQuality.Source)]?

    private var canvas: SimbiaCore.Canvas { job.exportCanvas }
    private var size: CGSize { ExportQuality.size(shortSide: shortSide, canvas: canvas) }
    private var target: URL? {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, let folder else { return nil }
        let file = clean.lowercased().hasSuffix(".mp4") ? clean : clean + ".mp4"
        return folder.appending(path: file)
    }

    var body: some View {
        // the right-hand column (the video stays on the left), in its middle; a window too low for it scrolls
        GeometryReader { proxy in
            ScrollView {
                panel.frame(maxWidth: 760).padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear(perform: setUp)
        .task {
            let doc = job.document()
            let base = job.projectURL
            sources = await ExportQuality.sources(of: doc, projectURL: base)
        }
    }

    private func setUp() {
        name = job.plainVideo.map { "\($0.deletingPathExtension().lastPathComponent)\(job.t("-субтитры", "-captions", "-sous-titres"))" }
            .flatMap { job.plainExport ? $0 : nil } ?? job.displayName
        folder = job.exportFolder
        // the canvas's own size by default, or the nearest preset under it
        let own = min(canvas.width, canvas.height)
        let preset = ExportQuality.presets.last { $0.shortSide <= own } ?? ExportQuality.presets[0]
        shortSide = preset.shortSide
        mbps = preset.mbps
    }

    // MARK: Panel

    private var panel: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 4) {
                Text(job.t("ЭКСПОРТ", "EXPORT", "EXPORT")).font(.system(size: 10.5, weight: .semibold)).tracking(1.6).foregroundStyle(Theme.muted)
                Text(job.displayName).font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
            }

            section(job.t("Файл", "File", "Fichier")) {
                HStack(spacing: 8) {
                    TextField(job.t("Название", "Name", "Nom"), text: $name)
                        .textFieldStyle(.plain).font(.system(size: 14))
                        .padding(.horizontal, 12).frame(height: 38)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
                    Text(".mp4").font(.system(size: 13).monospaced()).foregroundStyle(Theme.muted)
                }
                HStack(spacing: 10) {
                    Image(systemName: "folder").foregroundStyle(Theme.muted)
                    Text(folder?.path ?? "—").font(.system(size: 12.5)).foregroundStyle(Theme.text)
                        .lineLimit(1).truncationMode(.head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(folder?.path ?? "")
                    Pill(job.t("Выбрать…", "Choose…", "Choisir…"), icon: "folder.badge.plus") { chooseFolder() }.fixedSize()
                }
                if let target, FileManager.default.fileExists(atPath: target.path) {
                    Text(job.t("Файл с таким именем уже есть — он будет заменён", "A file with this name exists — it will be replaced", "Un fichier de ce nom existe — il sera remplacé"))
                        .font(.system(size: 11.5)).foregroundStyle(Color(red: 1, green: 0.72, blue: 0.25))
                }
            }

            section(job.t("Исходники на таймлайне", "Footage on the timeline", "Rushes sur la timeline")) {
                sourceSummary
            }

            section(job.t("Разрешение", "Resolution", "Résolution")) {
                HStack(spacing: 6) {
                    ForEach(ExportQuality.presets) { preset in
                        let on = preset.shortSide == shortSide
                        Button {
                            withAnimation(Theme.snappy) { shortSide = preset.shortSide; mbps = preset.mbps }
                        } label: {
                            VStack(spacing: 2) {
                                Text(preset.name).font(.system(size: 13.5, weight: .bold))
                                let s = ExportQuality.size(shortSide: preset.shortSide, canvas: canvas)
                                Text(verbatim: "\(Int(s.width))×\(Int(s.height))").font(.system(size: 10.5).monospacedDigit())
                                    .opacity(0.7)
                            }
                            .frame(maxWidth: .infinity).frame(height: 50)
                            .foregroundStyle(on ? Color.black : Theme.text)
                            .background(on ? Color.white : Theme.rowFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(on ? .clear : Theme.rowStroke, lineWidth: 1))
                        }
                        .buttonStyle(BouncyButtonStyle())
                    }
                }
                Text(job.t("Пропорции холста \(canvas.width)×\(canvas.height) · \(fpsText(canvas.fps)) fps", "Canvas proportions \(canvas.width)×\(canvas.height) · \(fpsText(canvas.fps)) fps", "Proportions du canevas \(canvas.width)×\(canvas.height) · \(fpsText(canvas.fps)) i/s")
                     + (shortSide > min(canvas.width, canvas.height) ? job.t(" · больше холста: картинка масштабируется", " · above the canvas: the picture is scaled up", " · au-dessus du canevas : image agrandie") : ""))
                    .font(.system(size: 11.5)).foregroundStyle(Theme.muted)
            }

            section(job.t("Битрейт видео", "Video bitrate", "Débit vidéo")) {
                HStack(spacing: 12) {
                    Slider(value: $mbps, in: 1...80, step: 0.5).tint(.white)
                    TextField("", value: $mbps, format: .number.precision(.fractionLength(0...1)))
                        .textFieldStyle(.plain).font(.system(size: 14).monospacedDigit()).multilineTextAlignment(.trailing)
                        .frame(width: 56).padding(.horizontal, 8).frame(height: 34)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Theme.rowStroke, lineWidth: 1))
                    Text(job.t("Мбит/с", "Mbit/s", "Mbit/s")).font(.system(size: 12.5)).foregroundStyle(Theme.muted)
                }
                Text(job.t("Звук: AAC 192 кбит/с, громкость", "Sound: AAC 192 kbit/s, loudness", "Son : AAC 192 kbit/s, volume")
                     + " \(fmt(job.project?.master.loudness ?? -14)) LUFS, true peak \(fmt(job.project?.master.truePeak ?? -1.5)) dBTP")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.muted)
            }

            footer
        }
        .padding(.horizontal, 30)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(1.4).foregroundStyle(Theme.muted)
            content()
        }
    }

    // MARK: Footage

    @ViewBuilder private var sourceSummary: some View {
        if let sources {
            if sources.isEmpty {
                Text(job.t("Клипов не найдено", "No clips found", "Aucun clip trouvé")).font(.system(size: 12.5)).foregroundStyle(Theme.muted)
            } else {
                // the same format once, with how many files share it
                let groups = Dictionary(grouping: sources.map(\.source)) { line($0, rate: false) }
                    .sorted { $0.value.count > $1.value.count }
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(groups, id: \.key) { key, items in
                        let rates = items.map(\.bitrate).filter { $0 > 0 }
                        HStack(spacing: 10) {
                            Text(key).font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.text)
                            if !rates.isEmpty {
                                let lo = rates.min()! / 1e6, hi = rates.max()! / 1e6
                                Text(abs(hi - lo) < 0.1 ? String(format: "%.1f Мбит/с", lo) : String(format: "%.1f–%.1f Мбит/с", lo, hi))
                                    .font(.system(size: 12.5).monospacedDigit()).foregroundStyle(Theme.muted)
                            }
                            Spacer()
                            Text(job.t(ruPlural(items.count, "файл", "файла", "файлов"), "\(items.count) files", "\(items.count) fichiers"))
                                .font(.system(size: 12)).foregroundStyle(Theme.faint)
                        }
                    }
                }
                .help(sources.map { "\($0.name): \(line($0.source, rate: true))" }.joined(separator: "\n"))
            }
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(job.t("Читаю клипы…", "Reading the clips…", "Lecture des clips…")).font(.system(size: 12.5)).foregroundStyle(Theme.muted)
            }
        }
    }

    private func line(_ s: ExportQuality.Source, rate: Bool) -> String {
        if s.still { return "\(s.width)×\(s.height) · " + job.t("картинка", "still", "image") }
        var text = "\(s.width)×\(s.height) · \(fpsText(s.fps)) fps"
        if rate, s.bitrate > 0 { text += String(format: " · %.1f Mbit/s", s.bitrate / 1e6) }
        return text
    }

    private func fpsText(_ fps: Double) -> String {
        abs(fps - fps.rounded()) < 0.01 ? String(Int(fps.rounded())) : String(format: "%.2f", fps)
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        if job.busy {
            VStack(alignment: .leading, spacing: 10) {
                ProgressView(value: Double(job.progress), total: 100).tint(.white)
                HStack {
                    Text(job.status).font(.system(size: 12.5)).foregroundStyle(Theme.muted).lineLimit(1)
                    Spacer()
                    Text(verbatim: "\(job.progress)%").font(.system(size: 13, weight: .semibold).monospacedDigit()).foregroundStyle(Theme.text)
                }
                Text(job.t("«Закрыть» вверху отменит экспорт", "«Close» above cancels the export", "«Fermer» en haut annule l’export"))
                    .font(.system(size: 11)).foregroundStyle(Theme.faint)
            }
            .padding(.top, 4)
        } else if let done = job.exportDone {
            VStack(alignment: .leading, spacing: 12) {
                Label(job.t("Готово: \(done.lastPathComponent)", "Done: \(done.lastPathComponent)", "Terminé : \(done.lastPathComponent)"), systemImage: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Color(red: 0.4, green: 0.88, blue: 0.5))
                HStack(spacing: 8) {
                    Pill(job.t("Показать в Finder", "Show in Finder", "Afficher dans le Finder"), icon: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([done])
                    }.fixedSize()
                    Pill(job.t("Экспортировать ещё", "Export again", "Exporter encore"), icon: "arrow.clockwise") { job.exportDone = nil }.fixedSize()
                }
            }
        } else {
            Button(action: start) {
                HStack(spacing: 10) {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 16, weight: .bold))
                    Text(job.t("Экспортировать", "Export", "Exporter")).font(.system(size: 17, weight: .bold))
                    Text(verbatim: "· \(Int(size.width))×\(Int(size.height))").font(.system(size: 14, weight: .semibold).monospacedDigit()).opacity(0.6)
                }
                .frame(maxWidth: .infinity).frame(height: 58)
                .foregroundStyle(.black)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .opacity(target == nil ? 0.35 : 1)
            }
            .buttonStyle(BouncyButtonStyle())
            .disabled(target == nil || mbps <= 0)
            .keyboardShortcut(.defaultAction)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder
        panel.prompt = job.t("Выбрать", "Choose", "Choisir")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = url
        UserDefaults.standard.set(url.path, forKey: "export.folder")
    }

    private func start() {
        guard let target else { return }
        let rate = min(200, max(0.2, mbps))
        if job.plainExport { job.exportPlain(to: target, size: size, mbps: rate) }
        else { job.exportProject(to: target, size: size, mbps: rate) }
    }
}
