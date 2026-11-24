import AVFoundation
import AppKit
import SimbiaCore
import SwiftUI

// MARK: - A clip between the shots and the overlay track

extension Job {
    /// A shot dragged up onto «Наложение»: it lies over the picture from `time` with everything it had (colour, crop,
    /// speed); on the shot track its neighbours play on over its place (as «Удалить только видео»), so the timing, the
    /// voice and the captions stay. The last shot stays where it is: the edit needs one.
    func shotToLayer(_ id: String, at time: Double) {
        guard let before = project, before.shots.count > 1, let s = before.shots.first(where: { $0.id == id }) else { return }
        deleteShot(id, keepSound: true)                                  // one undo step: the history is taken here
        guard var p = project else { return }
        var layer = s
        layer.id = Project.newID("v")
        layer.start = max(0, min(time, p.duration - s.duration))
        layer.end = min(p.duration, layer.start + s.duration)
        p.layers.append(layer)
        p.layers.sort { $0.start < $1.start }
        project = p
        focus = .shot(layer.id)
    }

    /// A video dragged down from «Наложение» onto the shots: it becomes a shot at `time`, over the shots that were
    /// there (cut at its edges), so the edit keeps its length and its sound. Made smaller or keyed on the overlay, it
    /// fills the frame again as a shot.
    func layerToShot(_ id: String, at time: Double, undoable: Bool = true) {
        guard var p = project, let i = p.layers.firstIndex(where: { $0.id == id }), p.duration > 0.3 else { return }
        if undoable { pushHistory() }
        var v = p.layers.remove(at: i)
        let length = v.duration
        let a = max(0, min(time, p.duration - 0.2)), b = min(p.duration, a + length)
        v.id = Project.newID("s")
        v.start = a; v.end = b
        v.transform = nil; v.chromaKey = nil
        var kept: [Shot] = [], touched = Set<String>()
        for s in p.shots {
            guard s.end > a + 0.001, s.start < b - 0.001 else { kept.append(s); continue }
            touched.insert(s.id)
            if s.start < a - 0.05 { var left = s; left.end = a; kept.append(left) }
            else if s.start < a {                                       // a sliver before it: the new shot takes it in
                v.inPoint = max(0, v.inPoint - (a - s.start) * v.speed); v.start = s.start
            }
            if s.end > b + 0.05 {
                var right = s
                right.id = Project.newID("s"); right.start = b; right.inPoint = s.source(at: b)
                kept.append(right)
            } else if s.end > b { v.end = s.end }
        }
        p.shots = (kept + [v]).sorted { $0.start < $1.start }
        p.transitions.removeAll { touched.contains($0.after) }           // their cuts are gone or moved
        project = p
        focus = .shot(v.id)
    }
}

// MARK: - Sound put back under the picture

extension Job {
    /// What can go on an empty stretch [a, b) of the voice track: the sound of the video there, and each voice-over
    /// file of the project (audio files on the voice track, not a shot's own footage) carried on from its nearest piece.
    func soundChoices(from a: Double, to b: Double) async -> [(title: String, icon: String, clip: AudioClip)] {
        guard let p = project, b - a > 0.1 else { return [] }
        var out: [(String, String, AudioClip)] = []
        let mid = (a + b) / 2
        if let shot = p.shots.first(where: { mid >= $0.start && mid < $0.end }),
           !Project.stillTypes.contains((shot.src as NSString).pathExtension.lowercased()) {
            let url = Project.resolve(shot.src, relativeTo: projectURL)
            if let sound = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio), !sound.isEmpty {
                let from = max(a, shot.start), to = min(b, shot.end)
                var clip = AudioClip(id: Project.newID("a"), role: .voice, src: shot.src, start: from,
                                     inPoint: max(0, shot.source(at: from)), duration: to - from,
                                     gain: p.audio.first { $0.src == shot.src }?.gain ?? 1)
                clip.speed = shot.speed
                clip.label = t("Звук видео", "Video's sound", "Son de la vidéo") + " · " + (shot.label ?? url.deletingPathExtension().lastPathComponent)
                out.append((t("Оригинальный звук видео", "The video's own sound", "Le son d’origine de la vidéo"), "film", clip))
            }
        }
        let pictures = Set(p.shots.map(\.src) + p.layers.map(\.src))
        let sounds = ["wav", "mp3", "m4a", "aac", "aif", "aiff", "flac", "caf"]
        var seen = Set<String>()
        for c in p.audio where c.role == .voice && !pictures.contains(c.src)
            && sounds.contains((c.src as NSString).pathExtension.lowercased()) && seen.insert(c.src).inserted {
            // the file's piece nearest the gap says where in the file the gap falls
            let pieces = p.audio.filter { $0.role == .voice && $0.src == c.src }
            func distance(_ x: AudioClip) -> Double {
                let end = x.start + (x.duration ?? 0)
                return end <= a ? a - end : x.start >= b ? x.start - b : 0
            }
            guard let near = pieces.min(by: { distance($0) < distance($1) }) else { continue }
            let url = Project.resolve(c.src, relativeTo: projectURL)
            guard let length = try? await AVURLAsset(url: url).load(.duration).seconds, length > 0.1 else { continue }
            var from = a, inPoint = near.source(at: a)
            if inPoint < 0 { from = a - inPoint / near.speed; inPoint = 0 }
            let to = min(b, from + (length - inPoint) / near.speed)
            guard to - from > 0.1 else { continue }
            var clip = AudioClip(id: Project.newID("a"), role: .voice, src: c.src, start: from, inPoint: inPoint,
                                 duration: to - from, gain: near.gain)
            clip.speed = near.speed
            clip.label = "VO · " + url.deletingPathExtension().lastPathComponent
            out.append(("VO · " + url.deletingPathExtension().lastPathComponent, "mic", clip))
        }
        return out
    }

    func addVoice(_ clip: AudioClip) {
        guard var p = project else { return }
        pushHistory()
        p.audio.append(clip)
        project = p
        focus = .audio(clip.id)
    }
}

/// The voice track's empty stretches: under the pointer a dashed «+ Звук» cell, as on the other tracks; a click asks
/// which sound goes there — the video's own, or the voice-over.
struct SoundOffer: ViewModifier {
    @ObservedObject var job: Job
    let scale: TimeScale
    let height: CGFloat
    @State private var gap: (from: Double, to: Double)?
    /// The gap whose choice is open, and what it offers (nil while it is being looked up).
    @State private var asking = false
    @State private var choices: [(title: String, icon: String, clip: AudioClip)]?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                if let gap {
                    AddOffer.cell(job.t("+ Звук", "+ Sound", "+ Son"), width: max(8, scale.x(gap.to) - scale.x(gap.from) - 2), height: height)
                        .onTapGesture { ask(gap) }
                        .popover(isPresented: Binding(get: { asking }, set: { if !$0 { asking = false; choices = nil; self.gap = nil } }),
                                 arrowEdge: .bottom) { menu.preferredColorScheme(.dark) }
                        .offset(x: scale.x(gap.from))
                        .help(job.t("Поставить сюда звук: оригинальный из видео или VO", "Put sound here: the video's own or the voice-over", "Placer du son ici : celui de la vidéo ou la voix off"))
                }
            }
            .onContinuousHover { phase in
                guard !asking else { return }
                guard case .active(let point) = phase, let p = job.project else { gap = nil; return }
                let t = scale.time(at: point.x)
                let spans = p.audio.filter { $0.role == .voice }.map { ($0.start, $0.start + ($0.duration ?? p.duration)) }
                guard let shot = job.shots.first(where: { t >= $0.start && t < $0.end }),
                      !spans.contains(where: { t >= $0.0 && t < $0.1 }) else { gap = nil; return }
                let from = max(shot.start, spans.map(\.1).filter { $0 <= t }.max() ?? shot.start)
                let to = min(shot.end, spans.map(\.0).filter { $0 > t }.min() ?? shot.end)
                gap = to - from > 0.1 ? (from, to) : nil
            }
    }

    private func ask(_ gap: (from: Double, to: Double)) {
        choices = nil
        asking = true
        Task { choices = await job.soundChoices(from: gap.from, to: gap.to) }
    }

    private var menu: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(job.t("Какой звук поставить", "Which sound goes here", "Quel son placer ici")).font(.system(size: 13, weight: .bold)).foregroundStyle(Theme.text)
            if let choices {
                if choices.isEmpty {
                    Text(job.t("В видео здесь нет звука, и в проекте нет VO", "The video here has no sound and the project has no voice-over", "La vidéo n’a pas de son ici et le projet n’a pas de voix off"))
                        .font(.system(size: 12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(choices.enumerated()), id: \.offset) { k, choice in
                            Pill(choice.title, icon: choice.icon, primary: k == 0) {
                                job.addVoice(choice.clip)
                                asking = false; self.choices = nil; gap = nil
                            }
                        }
                    }
                }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(14)
        .frame(minWidth: 240, alignment: .leading)
    }
}

/// A track's clip: the rounded edge it is drawn in, opened up while one of its clips is dragged to another track.
struct LaneClip: Shape {
    let radius: CGFloat
    let open: Bool
    func path(in rect: CGRect) -> Path {
        open ? Path(rect.insetBy(dx: -4000, dy: -4000)) : Path(roundedRect: rect, cornerRadius: radius, style: .continuous)
    }
}
