import AppKit
import SimbiaCore
import SwiftUI

/// «Пометка»: on the paused picture the editor writes what is wrong at this moment and draws on the frame — for Claude,
/// who reads the notes from the project file (`Project.frameNotes`, `simbia notes`) and takes each out once it is fixed.
extension Job {
    var frameNotes: [FrameNote] { project?.frameNotes ?? [] }

    func noteTime(_ note: FrameNote) -> Double { project?.time(of: note) ?? note.time }

    /// The note on the frame at the playhead (within a frame and a half of it).
    var noteHere: FrameNote? {
        let reach = 1.5 / max(project?.canvas.fps ?? 30, 1)
        return frameNotes.min { abs(noteTime($0) - currentTime) < abs(noteTime($1) - currentTime) }
            .flatMap { abs(noteTime($0) - currentTime) <= reach ? $0 : nil }
    }

    func beginNote() {
        guard project != nil else { return }
        player.pause()
        shotTools = nil; cropShot = nil; coverShot = nil
        frameNoting = true
    }

    /// Keeps the note on the frame at the playhead (`id`: the one being changed). Nothing written or drawn = no note.
    func saveNote(_ id: String?, text: String, strokes: [[Double]]) {
        guard var p = project else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = p.frameNotes ?? []
        let old = list.first { $0.id == id }
        if text.isEmpty, strokes.isEmpty {
            guard old != nil else { return }
            list.removeAll { $0.id == id }
        } else if let k = list.firstIndex(where: { $0.id == id }) {
            guard list[k].text != text || list[k].strokes != strokes else { return }
            list[k].text = text; list[k].strokes = strokes
        } else {
            let t = currentTime
            let on = p.layers.last { $0.start <= t && t < $0.end } ?? p.shots.first { $0.start <= t && t < $0.end }
            let stamp = ISO8601DateFormatter().string(from: Date())
            list.append(FrameNote(id: Project.newID("n"), time: (t * 1000).rounded() / 1000, shot: on?.id,
                                  into: on.map { ((t - $0.start) * 1000).rounded() / 1000 }, text: text, strokes: strokes, at: stamp))
        }
        pushHistory()
        list.sort { p.time(of: $0) < p.time(of: $1) }
        p.frameNotes = list.isEmpty ? nil : list
        project = p
    }

    func deleteNote(_ id: String) { saveNote(id, text: "", strokes: []) }

    /// The playhead to the next (+1) or the previous (−1) note.
    func jumpNote(_ direction: Int) {
        let times = frameNotes.map(noteTime).sorted()
        let frame = 1 / max(project?.canvas.fps ?? 30, 1)
        let to = direction > 0 ? times.first { $0 > currentTime + frame } ?? times.first
                               : times.last { $0 < currentTime - frame } ?? times.last
        if let to { seek(to) }
    }
}

enum NoteInk {
    static let colour = Color(red: 1, green: 0.23, blue: 0.19)
    /// The line's width for a picture that wide on screen.
    static func width(_ w: CGFloat) -> CGFloat { max(2.5, w * 0.008) }

    static func path(_ stroke: [Double], in size: CGSize) -> Path {
        var path = Path()
        var k = 0
        while k + 1 < stroke.count {
            let p = CGPoint(x: stroke[k] * size.width, y: stroke[k + 1] * size.height)
            if k == 0 { path.move(to: p) } else { path.addLine(to: p) }
            k += 2
        }
        if stroke.count == 2 { path.addLine(to: CGPoint(x: stroke[0] * size.width + 0.5, y: stroke[1] * size.height)) }   // a dot
        return path
    }

    static func draw(_ strokes: [[Double]], in context: inout GraphicsContext, size: CGSize) {
        let style = StrokeStyle(lineWidth: width(size.width), lineCap: .round, lineJoin: .round)
        for s in strokes {
            let p = path(s, in: size)
            context.stroke(p, with: .color(.black.opacity(0.45)), style: StrokeStyle(lineWidth: style.lineWidth + 2, lineCap: .round, lineJoin: .round))
            context.stroke(p, with: .color(colour), style: style)
        }
    }
}

/// Top left of the paused picture: «Пометка» — a note for Claude on this frame; with a number when the edit has notes.
struct NoteButton: View {
    @ObservedObject var job: Job
    @ObservedObject var clock: PlayClock

    var body: some View {
        if !clock.playing {
            let count = job.frameNotes.count
            Button { job.beginNote() } label: {
                Label(job.t("Пометка", "Note", "Note") + (count > 0 ? " · \(count)" : ""), systemImage: "pencil.tip.crop.circle")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(job.noteHere != nil ? NoteInk.colour : Theme.text)
                    .padding(.horizontal, 12).frame(height: 30)
                    .glassBar(15)
            }
            .buttonStyle(BouncyButtonStyle())
            .help(job.t("Написать и нарисовать на этом кадре, что не так, — Claude прочитает и исправит",
                        "Write and draw on this frame what is wrong — Claude reads it and fixes it", "Écrire et dessiner sur cette image ce qui ne va pas — Claude le lit et corrige"))
        }
    }
}

/// The note of the frame at the playhead, shown on the paused picture: its lines and its words.
struct NoteMarks: View {
    @ObservedObject var job: Job
    @ObservedObject var clock: PlayClock

    var body: some View {
        if !clock.playing, let note = job.noteHere {
            ZStack(alignment: .topLeading) {
                Canvas { context, size in NoteInk.draw(note.strokes, in: &context, size: size) }
                if !note.text.isEmpty {
                    Text(note.text)
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.white)
                        .lineLimit(4).multilineTextAlignment(.leading)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(NoteInk.colour.opacity(0.92)))
                        .padding(.top, 52).padding(.horizontal, 12)
                }
            }
        }
    }
}

/// Over the picture while a note is made: drag to draw, the field takes the words. «Готово» / ↩ keeps it, «Отмена» /
/// Esc leaves the frame as it was; «Стереть» takes the lines off, «Удалить» the whole note; ‹ › go to the other notes.
struct NoteOverlay: View {
    @ObservedObject var job: Job
    @State private var id: String?
    @State private var text = ""
    @State private var strokes: [[Double]] = []
    @State private var drawing: [Double]?
    @State private var loadedAt = -1.0
    @FocusState private var typing: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                Canvas { context, size in
                    NoteInk.draw(strokes + (drawing.map { [$0] } ?? []), in: &context, size: size)
                }
                .allowsHitTesting(false)
                InkPad { point, phase in
                    let px = (Double(point.x) * 10000).rounded() / 10000, py = (Double(point.y) * 10000).rounded() / 10000
                    switch phase {
                    case .down: drawing = [px, py]; typing = false
                    case .move:
                        guard var line = drawing else { return }
                        let n = line.count
                        let far = abs(line[n - 2] - px) * proxy.size.width + abs(line[n - 1] - py) * proxy.size.height
                        if far >= 2.5 { line += [px, py]; drawing = line }
                    case .up:
                        if let line = drawing { strokes.append(line) }
                        drawing = nil
                    }
                }

                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "pencil.tip.crop.circle").foregroundStyle(NoteInk.colour)
                        TextField(job.t("Что не так в этом кадре…", "What is wrong in this frame…", "Ce qui ne va pas sur cette image…"), text: $text, axis: .vertical)
                            .textFieldStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.text)
                            .lineLimit(1...4).focused($typing)
                            .onSubmit { done() }
                            .onExitCommand { job.frameNoting = false }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(.black.opacity(0.5)))
                    .glassBar(15)
                    HStack(spacing: 6) {
                        if job.frameNotes.count > (id == nil ? 0 : 1) {
                            Pill("", icon: "chevron.left") { keep(); job.jumpNote(-1) }.fixedSize()
                            Pill("", icon: "chevron.right") { keep(); job.jumpNote(1) }.fixedSize()
                        }
                        if !strokes.isEmpty { Pill(job.t("Стереть", "Erase", "Effacer"), icon: "eraser") { strokes = [] }.fixedSize() }
                        if let id { Pill(job.t("Удалить", "Delete", "Supprimer"), icon: "trash", destructive: true) { job.deleteNote(id); job.frameNoting = false }.fixedSize() }
                        Spacer(minLength: 0)
                        Pill(job.t("Отмена", "Cancel", "Annuler")) { job.frameNoting = false }.fixedSize()
                        Pill(job.t("Готово", "Done", "Terminé"), primary: true) { done() }.fixedSize()
                    }
                    Text(job.t("Рисуйте по кадру мышью", "Draw on the frame with the mouse", "Dessinez sur l’image à la souris"))
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.75))
                        .shadow(color: .black.opacity(0.7), radius: 3)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4)
                        .opacity(strokes.isEmpty && drawing == nil ? 1 : 0)
                }
                .padding(12)
            }
        }
        .onAppear { load(); typing = true }
        .onChange(of: job.currentTime) { _, t in if abs(t - loadedAt) > 0.0005 { load() } }
        .onChange(of: job.noteCommit) { _, _ in done() }
        .onChange(of: job.clock.playing) { _, playing in if playing { job.frameNoting = false } }
    }

    /// The note of the frame at the playhead into the fields (none: an empty one).
    private func load() {
        let note = job.noteHere
        id = note?.id; text = note?.text ?? ""; strokes = note?.strokes ?? []; drawing = nil
        loadedAt = job.currentTime
    }

    private func keep() { job.saveNote(id, text: text, strokes: strokes) }

    private func done() { keep(); job.frameNoting = false }
}

/// The picture as a pad to draw on: the mouse down, dragged and up, each as a point in 0…1 of the pad from its top left.
struct InkPad: NSViewRepresentable {
    enum Phase { case down, move, up }
    let touch: (CGPoint, Phase) -> Void

    func makeNSView(context: Context) -> Pad { Pad() }
    func updateNSView(_ view: Pad, context: Context) { view.touch = touch }

    final class Pad: NSView {
        var touch: ((CGPoint, Phase) -> Void)?
        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

        private func point(_ event: NSEvent) -> CGPoint {
            let p = convert(event.locationInWindow, from: nil)
            return CGPoint(x: min(max(p.x / max(bounds.width, 1), 0), 1), y: min(max(p.y / max(bounds.height, 1), 0), 1))
        }
        override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(nil); touch?(point(event), .down) }
        override func mouseDragged(with event: NSEvent) { touch?(point(event), .move) }
        override func mouseUp(with event: NSEvent) { touch?(point(event), .up) }
    }
}
