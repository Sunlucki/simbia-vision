import AVFoundation
import AppKit
import SceneKit
import SimbiaCore

// MARK: - The 3D shots as an edit

/// Before anything is generated the edit is made of the 3D shots themselves: each shot of each scene drawn through its
/// camera into a small video, laid on the timeline one after another in the order of the story — the order the prompts
/// will be written in — with its lines as captions while they are said. The person approves the edit as shots; then, as
/// the generated clips come, each one takes its 3D shot's place.

extension BlockingController {
    /// One shot of the 3D stage drawn to a file.
    struct Drawn {
        let scene: BlockingScene.Scene
        let shot: BlockingScene.Shot
        let url: URL
    }

    /// Every shot of every scene as a video (540 × 960, 30 fps) in the ad's folder, in the order of the story. The scene
    /// on show changes while it draws and comes back when it is done.
    func drawShots(progress: (Int, Int) -> Void) async -> [Drawn] {
        guard let folder = animaticFolder else { return [] }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        stop()
        let wasScene = sceneID, wasShot = shotID, wasTime = time
        defer { if let wasScene { pick(scene: wasScene) }; if let wasShot { shotID = wasShot }; seek(wasTime) }
        let total = file.scenes.reduce(0) { $0 + $1.shots.count }
        var out: [Drawn] = [], done = 0
        let renderer = SCNRenderer(device: nil, options: nil)
        renderer.scene = scn
        let eye = SCNNode()
        eye.camera = SCNCamera()
        eye.camera?.zNear = 0.05; eye.camera?.zFar = 200; eye.camera?.categoryBitMask = Self.solid
        scn.rootNode.addChildNode(eye)
        defer { eye.removeFromParentNode() }
        renderer.pointOfView = eye
        for scene in file.scenes {
            pick(scene: scene.id)                                   // its things become the scene's nodes
            for shot in scene.shots {
                progress(done, total)
                let url = folder.appending(path: "\(scene.id)_\(shot.id).mp4")
                if await draw(shot, in: scene, to: url, with: renderer, eye: eye) { out.append(Drawn(scene: scene, shot: shot, url: url)) }
                done += 1
            }
        }
        progress(total, total)
        return out
    }

    private func draw(_ shot: BlockingScene.Shot, in scene: BlockingScene.Scene, to url: URL, with renderer: SCNRenderer, eye: SCNNode) async -> Bool {
        let size = CGSize(width: 540, height: 960), fps = 30
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_500_000],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)
        let frames = max(1, Int((shot.duration * Double(fps)).rounded()))
        for f in 0..<frames {
            let key = BlockingScene.view(shot, in: scene, at: Double(f) / Double(fps))
            eye.position = SCNVector3(key.x, key.y, key.z)
            eye.simdOrientation = Self.facing(key)
            eye.camera?.fieldOfView = key.fov
            let image = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling2X)
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), let pool = adaptor.pixelBufferPool else { continue }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                ctx.draw(cg, in: CGRect(origin: .zero, size: size))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            while !input.isReadyForMoreMediaData { try? await Task.sleep(for: .milliseconds(4)) }
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: CMTimeScale(fps)))
            if f % 8 == 0 { await Task.yield() }                    // the window stays alive while it draws
        }
        input.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed
    }
}

extension Job {
    /// A project shot that stands for a 3D shot carries the 3D shot's id in its note, so it is found again when the edit is
    /// made anew and when its generated clip arrives.
    static let animaticMark = "3d:"

    /// The edit's shots that are (or were) 3D shots, in time order: the 3D shot's id and whether its picture is still the
    /// 3D drawing.
    var animaticShots: [(shot: Shot, id: String, drawn: Bool)] {
        shots.compactMap { s in
            guard let note = s.note, note.hasPrefix(Self.animaticMark) else { return nil }
            return (s, String(note.dropFirst(Self.animaticMark.count)), s.src.contains("/blocking/animatic/"))
        }
    }

    /// Makes the edit out of the 3D shots: each one drawn to a video and laid on the timeline in the story's order, its
    /// lines as captions while they are said. A shot whose generated clip already took its place keeps the clip. An edit
    /// that has footage of its own (not from 3D shots) is left alone.
    func buildAnimatic() {
        guard let url = projectURL, let current = project else { return }
        let own = current.shots.filter { !($0.note ?? "").hasPrefix(Self.animaticMark) }
        guard own.isEmpty else {
            show(t("В монтаже уже есть свои шоты — собрать его из 3D можно только в пустом проекте.", "The edit already has shots of its own — it can be made from 3D only in an empty project.",
                   "Le montage a déjà ses propres plans — on ne peut le faire depuis la 3D que dans un projet vide."), isError: true)
            return
        }
        guard !busy else { return }
        saveIfChanged()
        busy = true; progress = 0
        status = t("Рисую 3D-шоты…", "Drawing the 3D shots…", "Dessin des plans 3D…")
        Task { [weak self] in
            guard let self else { return }
            defer { self.busy = false }
            let drawn = await self.blocking.drawShots { done, total in
                self.progress = total > 0 ? Int(Double(done) / Double(total) * 100) : 0
            }
            guard !drawn.isEmpty, var project = try? Project.load(from: url) else {
                self.show(self.t("Не удалось нарисовать 3D-шоты.", "The 3D shots could not be drawn.", "Impossible de dessiner les plans 3D."), isError: true)
                return
            }
            // the clips that already took a 3D shot's place stay
            let kept = Dictionary(project.shots.compactMap { s -> (String, Shot)? in
                guard let note = s.note, note.hasPrefix(Self.animaticMark), !s.src.contains("/blocking/animatic/") else { return nil }
                return (String(note.dropFirst(Self.animaticMark.count)), s)
            }, uniquingKeysWith: { a, _ in a })
            var shots: [Shot] = [], chunks: [Chunk] = [], at = 0.0
            for d in drawn {
                let end = at + d.shot.duration
                var shot = kept[d.shot.id] ?? Shot(id: Project.newID("s"), start: at, end: end, src: d.url.path, label: "\(d.scene.name) · \(d.shot.name)")
                shot.start = at; shot.end = end
                shot.label = "\(d.scene.name) · \(d.shot.name)"
                shot.note = Self.animaticMark + d.shot.id
                shots.append(shot)
                chunks += Self.captions(of: d.shot, in: d.scene, from: at)
                at = end
            }
            project.shots = shots
            project.transitions = []
            project.captions.chunks = chunks
            project.duration = at
            project.revision += 1
            project.savedBy = "app"
            do { try project.save(to: url) } catch { self.show(error.localizedDescription, isError: true); return }
            self.checkFile()
            self.setStage(.edit)
            self.show(self.t("Монтаж собран из 3D: шотов \(shots.count)", "The edit is made from 3D: \(shots.count) shot(s)", "Montage fait depuis la 3D : \(shots.count) plan(s)"), isError: false)
        }
    }

    /// A shot's lines as captions: they share the shot's length by their word counts (a short pause between speakers), each
    /// cut into captions of a few words, every word with its own moment.
    static func captions(of shot: BlockingScene.Shot, in scene: BlockingScene.Scene, from start: Double) -> [Chunk] {
        let lines = shot.lines.map { (line: $0, words: $0.text.split(whereSeparator: \.isWhitespace).map(String.init)) }.filter { !$0.words.isEmpty }
        let total = lines.reduce(0) { $0 + $1.words.count }
        guard total > 0 else { return [] }
        let pause = lines.count > 1 ? min(0.3, shot.duration * 0.05) : 0
        let lead = min(0.2, shot.duration * 0.05)
        let speaking = max(0.2, shot.duration - lead * 2 - pause * Double(lines.count - 1))
        let perWord = min(0.42, speaking / Double(total))                 // never slower than speech
        var out: [Chunk] = [], t = start + lead
        for (line, words) in lines {
            let speaker = scene.objects.first { $0.id == line.who }?.name
            // captions of about the same length — never a last word left on its own
            let pieces = Int((Double(words.count) / 5).rounded(.up)), each = Int((Double(words.count) / Double(pieces)).rounded(.up))
            var k = 0
            while k < words.count {
                let piece = Array(words[k..<min(words.count, k + each)])
                let timed = piece.enumerated().map { i, w in ChunkWord(text: w, start: t + Double(i) * perWord, end: t + Double(i + 1) * perWord) }
                var chunk = Chunk(id: Project.newID("c"), start: t, end: t + Double(piece.count) * perWord, words: timed, paragraph: k == 0)
                chunk.speaker = speaker
                out.append(chunk)
                t += Double(piece.count) * perWord
                k += piece.count
            }
            t += pause
        }
        return out
    }

    /// A generated clip takes its 3D shot's place on the timeline: the shot keeps its place and length.
    func replaceAnimatic(_ id: String, with clip: URL) {
        guard let target = animaticShots.first(where: { $0.id == id }) else { return }
        updateShot(target.shot.id) { s in
            s.src = clip.path
            s.inPoint = 0
        }
        show(t("Видео поставлено вместо 3D-шота «\(target.shot.label ?? "")»", "The clip took the place of the 3D shot “\(target.shot.label ?? "")”",
               "Le clip remplace le plan 3D « \(target.shot.label ?? "") »"), isError: false)
    }
}
