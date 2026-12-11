import SwiftUI
import AppKit
import AVFoundation
import CoreImage
import Foundation
import SimbiaCore

/// Test hook for working on the app without screen access: with SIMBIA_DEBUG set
/// (`open --env SIMBIA_DEBUG=1 -a "Simbia Vision" …`) the app reads commands from
/// Portable/Logs/debug-command.txt, runs them, deletes the file and logs what happened.
///
///   snapshot <png path>        the window as the user sees it (the video layer may come out black)
///   seek <seconds> | play | pause | undo | redo | wait <seconds>
///   select <caption #>         captions counted from 0 in time order
///   accent <caption #> <word #>
///   text <caption #> <new text>
///   style <s1…s10 | legacy>    tab <text | captions | titles | classic>
///   range <a> <b> | add <caption #> | selectall | collapse | selpara <caption #>
///   join | splitword <caption #> <word #> | para <caption #> | delete | splitplay
///   tools <caption #> <word #> | shottools <shot #> | close | wordtext <caption #> <word #> <text>
///   break <caption #> <word #> | parword <caption #> <word #> | snapshotpop <png path> (the open tools window)
///   click <x> <y> [shift] [cmd] | drag <x1> <y1> <x2> <y2> [hold] | release <x> <y> | key <keycode> [cmd]   (points, top-left)
///   dump                       captions, selection, paragraphs, undo, revision
///   checks | fixall | fix <kind> | checkspanel | exportcheck      the checks before export (exportcheck as Export does)
///   panel find|glossary|pauses|none | glossary [add|remove <word>] | replace <find> => <with>
///   pauses <seconds> | cutpauses <seconds> (logged when the voice is read) | shuttle -1|0|1
///   wordstart <caption #> <word #> <seconds> | nudgeword <caption #> <word #> start|end <frames>
///   suggest <shot #> | usesuggest <shot #> <n>                   footage from the library's index
///   exportwin [close]          the export window (as «Экспорт» after the checks) / its «Закрыть»
///   music <seconds> <path>     a track dropped on the music track | audio   the sound clips
@MainActor final class DebugBridge {
    private var timer: Timer?
    private let command: URL

    init?(job: Job) {
        guard ProcessInfo.processInfo.environment["SIMBIA_DEBUG"] != nil else { return nil }
        command = job.logFile.deletingLastPathComponent().appending(path: "debug-command.txt")
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self, weak job] _ in
            MainActor.assumeIsolated {
                guard let self, let job else { return }
                self.poll(job)
            }
        }
        job.appendLog("Debug bridge on: \(command.path)")
    }

    private func poll(_ job: Job) {
        guard let text = try? String(contentsOf: command, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: command)
        execute(text.split(separator: "\n").map(String.init), job)
    }

    /// Runs lines in order; `wait` lets the UI catch up before the rest.
    private func execute(_ lines: [String], _ job: Job) {
        var rest = lines[...]
        while let line = rest.popFirst() {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if line.hasPrefix("wait"), let seconds = Double(line.dropFirst(4).trimmingCharacters(in: .whitespaces)) {
                let remaining = Array(rest)
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self, weak job] in
                    MainActor.assumeIsolated { if let self, let job { self.execute(remaining, job) } }
                }
                return
            }
            job.appendLog("debug> \(line): \(run(line, job))")
        }
    }

    private func run(_ line: String, _ job: Job) -> String {
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        let words = line.split(separator: " ").map(String.init)
        let ordered = job.orderedCues
        func cue(_ s: String) -> Cue? { Int(s).flatMap { ordered.indices.contains($0) ? ordered[$0] : nil } }
        func number(_ i: Int) -> Double? { words.indices.contains(i) ? Double(words[i]) : nil }
        switch parts[0] {
        case "snapshot":
            guard parts.count > 1 else { return "path?" }
            return snapshot(to: parts.dropFirst().joined(separator: " "))
        case "player":                         // the preview player's state
            let item = job.player.currentItem
            let status = item.map { $0.status == .readyToPlay ? "ready" : $0.status == .failed ? "FAILED" : "unknown" } ?? "no item"
            let error = (item?.error as NSError?).map { "\($0.domain) \($0.code) \($0.localizedDescription)" } ?? "-"
            return "item \(status), error \(error), control \(job.player.timeControlStatus.rawValue), waiting \(job.player.reasonForWaitingToPlay?.rawValue ?? "-"), "
                + "rate \(job.player.rate), t \(String(format: "%.2f", job.player.currentTime().seconds)), playhead \(String(format: "%.2f", job.currentTime)), size \(item?.presentationSize ?? .zero), "
                + "instructions \(item?.videoComposition?.instructions.count ?? 0), tracks \(item?.asset.tracks.count ?? 0)"
        case "videoframe":                     // what the player is showing, straight from the composition
            guard parts.count > 1, let item = job.player.currentItem else { return "no player item" }
            return videoFrame(item, at: job.player.currentTime(), to: parts.dropFirst().joined(separator: " "))
        case "media":                          // what the timeline's media cache holds
            let m = MediaCache.shared
            let env = m.envelopes.map { key, v in "\((key as NSString).lastPathComponent): \(v.count) values, max \(v.max() ?? 0), mean \(v.isEmpty ? 0 : v.reduce(0, +) / Float(v.count))" }
            return "thumbnails \(m.thumbnails.count); envelopes [\(env.joined(separator: "; "))]; duck \(m.duck.values.map(\.count))"
        case "exportto":                       // the app's export path without the save panel
            guard parts.count > 1 else { return "path?" }
            let out = URL(fileURLWithPath: parts.dropFirst().joined(separator: " "))
            let doc = job.document(), base = job.projectURL
            job.work {
                try await Exporter.export(doc, projectURL: base, to: out) { p in Task { @MainActor in job.progress = Int(p * 100) } }
                job.appendLog("debug export done: \(out.path)")
            }
            return "exporting to \(out.path)"
        case "exportwin":                      // exportwin [close]: the export window as «Экспорт» opens it (after the checks) / «Закрыть»
            if parts.count > 1, parts[1] == "close" { job.closeExport(); return "closed, busy \(job.busy)" }
            job.export(checked: true); return "export window \(job.exportOpen), done \(job.exportDone?.path ?? "-")"
        case "open":
            guard parts.count > 1 else { return "path?" }
            job.open(URL(fileURLWithPath: parts.dropFirst().joined(separator: " "))); return "opened"
        case "music":                          // music <seconds> <path>: a track dropped on the music track there
            guard parts.count > 2, let t = Double(parts[1]) else { return "music <seconds> <path>" }
            job.addMusic(URL(fileURLWithPath: parts[2]), at: t); return "adding"
        case "fold":                           // the right-hand panel folded away / opened again
            job.libraryCollapsed.toggle(); return job.libraryCollapsed ? "folded" : "open"
        case "crop":                           // crop <shot id>: the crop window on that shot | crop: which shot is in it
            if parts.count > 1 { job.beginCrop(parts[1]) }
            return job.cropShot ?? "none"
        case "follow":                         // follow <shot id> [face #] [scale]: the frame follows a face of the frame at the playhead
            guard words.count > 1, let s = job.shot(words[1]) else { return "follow <shot id> [face #] [scale]" }
            let n = words.dropFirst(2).compactMap { Double($0) }
            Task { @MainActor in
                let url = Project.resolve(s.src, relativeTo: job.projectURL)
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.appliesPreferredTrackTransform = true
                generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
                let at = s.inPoint + max(0, min(s.duration, job.currentTime - s.start)) * s.speed
                guard let still = try? await generator.image(at: CMTime(seconds: at, preferredTimescale: 600)).image,
                      let canvas = job.project?.canvas else { job.appendLog("follow: no picture"); return }
                let image = CropOverlay.turned(still, s.rotation, aspect: Double(canvas.width) / Double(canvas.height)) ?? still
                let faces = FaceTrack.faces(in: image)
                guard faces.indices.contains(Int(n.first ?? 0)) else { job.appendLog("follow: \(faces.count) face(s)"); return }
                let f = s.framing(at: job.currentTime)
                let count = await job.followFace(s.id, face: faces[Int(n.first ?? 0)], scale: n.count > 1 ? n[1] : f.scale, panX: s.flip ? -f.panX : f.panX, panY: f.panY,
                                                 rotation: s.rotation, image: CGSize(width: image.width, height: image.height))
                job.appendLog("follow: \(faces.count) face(s), keys \(count.map(String.init) ?? "none"): "
                    + (job.shot(s.id)?.keys ?? []).map { String(format: "%.2f:%.2f,%.2f", $0.t, $0.panX, $0.panY) }.joined(separator: " "))
            }
            return "following"
        case "cropkey":                        // cropkey <shot id> key <scale> <panX> <panY> | move <index> <time> | delete <index>: crop keys
            guard words.count > 2, let s = job.shot(words[1]) else { return "cropkey <shot id> key|move|delete …" }
            let n = words.dropFirst(3).compactMap { Double($0) }
            switch words[2] {
            case "key" where n.count == 3: job.setCropKey(s.id, scale: n[0], panX: n[1], panY: n[2], rotation: s.rotation)
            case "move" where n.count == 2: job.moveCropKey(s.id, Int(n[0]), to: n[1])
            case "delete" where n.count == 1: job.deleteCropKey(s.id, Int(n[0]))
            default: return "?"
            }
            return (job.shot(s.id)?.keys ?? []).map { String(format: "%.3f:%.2f/%.2f,%.2f", $0.t, $0.scale, $0.panX, $0.panY) }.joined(separator: " ")
        case "audio":                          // the sound clips: role, span, gain
            return (job.project?.audio ?? []).map { String(format: "%@ %@ %.2f+%.2f g%.3f %@", $0.id, $0.role.rawValue, $0.start, $0.duration ?? -1, $0.gain, ($0.src as NSString).lastPathComponent) }.joined(separator: " | ")
        case "seek":
            guard parts.count > 1, let t = Double(parts[1]) else { return "time?" }
            job.seek(t); return "at \(t)"
        case "soundreport": job.reportSound(); return "reported"
        case "play": job.play(); return "playing"
        case "pause": job.player.pause(); return "paused"
        case "undo": job.undo(); return "undone"
        case "redo": job.redo(); return "redone"
        case "select":
            guard parts.count > 1, let c = cue(parts[1]) else { return "caption?" }
            job.select(c); return "selected \"\(c.text)\""
        case "range":
            guard words.count > 2, let a = cue(words[1]), let b = cue(words[2]) else { return "range <a> <b>" }
            job.select(a); job.click(b, extend: true); return "selection \(job.selection.count)"
        case "add":
            guard parts.count > 1, let c = cue(parts[1]) else { return "caption?" }
            job.click(c, toggle: true); return "selection \(job.selection.count)"
        case "selectall": job.selectAllCaptions(); return "selection \(job.selection.count)"
        case "collapse": job.collapseSelection(); return "selection \(job.selection.count)"
        case "selpara":
            guard parts.count > 1, let c = cue(parts[1]) else { return "caption?" }
            job.selectParagraph(containing: c.id); return "selection \(job.selection.count)"
        case "join": job.mergeSelection(); return "\(job.cues.count) captions"
        case "splitword":
            guard words.count > 2, let c = cue(words[1]), let w = Int(words[2]) else { return "splitword <caption> <word>" }
            job.splitCaption(c.id, beforeWord: w); return "\(job.cues.count) captions"
        case "splitplay": job.splitAtPlayhead(); return "\(job.cues.count) captions"
        case "para":
            guard parts.count > 1, let c = cue(parts[1]) else { return "caption?" }
            job.toggleParagraph(at: c.id); return "\(job.paragraphs.count) paragraphs"
        case "delete": job.deleteSelection(); return "\(job.cues.count) captions"
        case "accent":
            guard parts.count > 2, let c = cue(parts[1]), let w = Int(parts[2]) else { return "accent <caption> <word>" }
            job.toggleWordAccent(c.id, word: w)
            return "\"\(c.text)\" word \(w) accent=\(job.isAccent(c.id, word: w))"
        case "text":
            guard parts.count > 2, let c = cue(parts[1]) else { return "text <caption> <text>" }
            job.pushHistory(); job.updateText(of: c.id, to: parts[2]); return "now \"\(parts[2])\""
        case "style":
            guard parts.count > 1 else { return "style?" }
            job.applyCaptionStyle(parts[1]); return "style \(parts[1]): \(job.cues.count) captions"
        case "drawer":                         // drawer captions|shots|…|off: the settings under a track
            let lane = Lane.allCases.first { "\($0)" == words[safe: 1] }
            job.focus = .caption; job.openDrawer(lane); return "drawer \(lane.map { "\($0)" } ?? "closed")"
        case "linebreak":                      // the paragraph panel's «Новая строка» on the caption under the playhead
            guard let cue = job.cues.first(where: { job.currentTime >= $0.start && job.currentTime < $0.end }) else { return "no caption here" }
            let word = job.lineBreakWord(cue.id).map { job.timedWords(of: cue)[$0].text } ?? "-"
            job.toggleLineBreakAtPlayhead(cue.id)
            return "caption \"\(cue.text)\", word \(word), break \(job.hasLineBreak(cue.id))"
        case "tab":
            guard parts.count > 1, let tab = LibraryTab(rawValue: parts[1]) else { return "tab?" }
            job.libraryTab = tab; return "tab \(tab.rawValue)"
        case "click":
            guard let x = number(1), let y = number(2) else { return "click <x> <y> [shift] [cmd]" }
            var flags: NSEvent.ModifierFlags = []
            if words.contains("shift") { flags.insert(.shift) }
            if words.contains("cmd") { flags.insert(.command) }
            return click(CGPoint(x: x, y: y), flags: flags, count: words.contains("double") ? 2 : 1)
        case "drag":
            guard let x1 = number(1), let y1 = number(2), let x2 = number(3), let y2 = number(4) else { return "drag x1 y1 x2 y2" }
            return drag(from: CGPoint(x: x1, y: y1), to: CGPoint(x: x2, y: y2), release: words.last != "hold")
        case "seektime":                       // seektime <out> <t> <t> …: each seek's time until its picture is drawn; "rebuild" in place of a time rebuilds the preview first
            guard words.count > 2 else { return "seektime <out> <t|rebuild> …" }
            let out = words[1], steps = Array(words[2...])
            Task { @MainActor in
                var lines: [String] = []
                for step in steps {
                    let began = ProcessInfo.processInfo.systemUptime
                    let before = SimbiaCompositor.framesDrawn
                    if step == "rebuild" {
                        let item = job.player.currentItem
                        job.rebuildComposition()
                        while job.player.currentItem === item, ProcessInfo.processInfo.systemUptime - began < 30 { try? await Task.sleep(for: .milliseconds(2)) }
                        let swapped = ProcessInfo.processInfo.systemUptime
                        let then = SimbiaCompositor.framesDrawn
                        while SimbiaCompositor.framesDrawn == then, ProcessInfo.processInfo.systemUptime - swapped < 30 { try? await Task.sleep(for: .milliseconds(2)) }
                        lines.append(String(format: "rebuild: built in %.0f ms, then no picture for %.0f ms", (swapped - began) * 1000, (ProcessInfo.processInfo.systemUptime - swapped) * 1000))
                    } else if let t = Double(step) {
                        job.seek(t)
                        let called = ProcessInfo.processInfo.systemUptime
                        while SimbiaCompositor.framesDrawn == before, ProcessInfo.processInfo.systemUptime - began < 30 { try? await Task.sleep(for: .milliseconds(2)) }
                        lines.append(String(format: "seek %.1f: call %.0f ms, picture after %.0f ms", t, (called - began) * 1000, (ProcessInfo.processInfo.systemUptime - began) * 1000))
                    }
                    try? await Task.sleep(for: .milliseconds(700))
                }
                try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            }
            return "timing"
        case "lanes":                          // lanes open|close|add | lanes: what there is
            if words[safe: 1] == "open" { job.lanesOpen = true } else if words[safe: 1] == "close" { job.lanesOpen = false } else if words[safe: 1] == "add" { job.addLane() }
            return "open \(job.lanesOpen), \(job.laneCount) tracks: " + (0..<job.laneCount).map { i in
                "\(i) \(job.laneName(i)) \(decibels(job.lane(i).gain))\(job.lane(i).mute ? " M" : "")\(job.lane(i).solo ? " S" : "") [\((job.project?.audio ?? []).filter { $0.role != .voice && $0.lane == i }.map { String(format: "%@ %.3f", $0.id, $0.start) }.joined(separator: ", "))]" }.joined(separator: "; ")
        case "lane":                           // lane <#> gain <dB> | mute | solo | remove | align | tools
            guard let i = number(1).map(Int.init), words.count > 2 else { return "lane <#> gain <dB>|mute|solo|remove|align|tools" }
            switch words[2] {
            case "gain": if let v = number(3) { job.updateLane(i) { $0.gain = pow(10, v / 20) } }
            case "mute": job.updateLane(i) { $0.mute.toggle() }
            case "solo": job.updateLane(i) { $0.solo.toggle() }
            case "remove": job.removeLane(i)
            case "align": job.alignToGrid(lane: i)
            case "tools": job.laneTools = i
            default: return "lane <#> gain <dB>|mute|solo|remove|align|tools"
            }
            return "lane \(i): \(decibels(job.lane(i).gain)) mute \(job.lane(i).mute) solo \(job.lane(i).solo)"
        case "sounds":                         // sounds <lane> <time> <file>|<file>…: files dropped on a mini track
            guard let i = number(1).map(Int.init), let t = number(2), words.count > 3 else { return "sounds <lane> <time> <file>|<file>…" }
            let files = words[3...].joined(separator: " ").split(separator: "|").map { URL(fileURLWithPath: String($0)) }
            job.addSounds(files, at: t, lane: i); return "adding \(files.count)"
        case "taplevels":                      // taplevels <seconds>: what each sound track of the playing preview lets through, dB
            guard let taps = job.sync.built?.taps else { return "no taps" }
            let seconds = Double(words[safe: 1] ?? "") ?? 3
            for tap in taps.values { _ = tap.takeRecorded(); tap.record = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak job] in
                MainActor.assumeIsolated {
                    var lines: [String] = []
                    for (id, tap) in taps.sorted(by: { $0.key < $1.key }) {
                        tap.record = false
                        let all = tap.takeRecorded()
                        let n = all.reduce(0) { $0 + $1.samples.count }
                        let power = all.reduce(Float(0)) { $0 + $1.samples.reduce(0) { $0 + $1 * $1 } }
                        if n > 0, power > 0 { lines.append(String(format: "%d %.1f dB", id, 10 * log10(power / Float(n)))) }
                    }
                    job?.appendLog("taplevels at \(String(format: "%.1f", job?.currentTime ?? 0)) s, same taps \(job?.sync.built?.taps.count == taps.count): " + lines.joined(separator: ", "))
                }
            }
            return "recording \(taps.count) taps"
        case "framenote":                      // framenote open | close | list | next | prev | delete | add <x,y;x,y;…|-> <words…>: «Пометка» at the playhead
            switch words[safe: 1] ?? "list" {
            case "open": job.beginNote()
            case "close": job.frameNoting = false
            case "next": job.jumpNote(1)
            case "prev": job.jumpNote(-1)
            case "delete": if let n = job.noteHere { job.deleteNote(n.id) }
            case "add":
                let line = (words[safe: 2] ?? "-").split(separator: ";").flatMap { $0.split(separator: ",").compactMap { Double($0) } }
                job.saveNote(job.noteHere?.id, text: words.dropFirst(3).joined(separator: " "), strokes: line.count >= 2 ? [line] : [])
            default: break
            }
            return "noting \(job.frameNoting), " + job.frameNotes.map { "\($0.id) \(String(format: "%.2f", job.noteTime($0))) lines \($0.strokes.count) «\($0.text)»" }.joined(separator: " | ")
        case "loopdrag":                       // loopdrag <clip id> <until s>: its right edge dragged with ⌥ to there
            guard words.count > 2, let end = Double(words[2]), let c = job.audioClip(words[1]), let d = c.duration else { return "loopdrag <clip id> <until s>" }
            job.pushHistory()
            var ids = job.loopAudio(c.id, from: c.start + d, until: c.start + d + 0.4, replacing: [], fadeOut: c.fadeOut)      // a drag passes through places
            ids = job.loopAudio(c.id, from: c.start + d, until: end, replacing: ids, fadeOut: c.fadeOut)
            return "copies: " + ids.compactMap { job.audioClip($0) }.map { String(format: "%.3f+%.3f", $0.start, $0.duration ?? 0) }.joined(separator: " ")
        case "setlane":                        // setlane <clip id> <lane>
            guard words.count > 2, let i = Int(words[2]) else { return "setlane <clip id> <lane>" }
            job.pushHistory(); job.setLane(of: words[1], to: i); return "lane \(job.audioClip(words[1])?.lane ?? -1)"
        case "tempo":                          // tempo <bpm> [downbeat s] | tempo auto | tempo step <beats> | tempo tools
            if words[safe: 1] == "auto" { job.autoTempo() } else if words[safe: 1] == "tools" { job.tempoTools = true }
            else if words[safe: 1] == "step", let v = number(2) { job.gridStep = v }
            else if let bpm = number(1) { job.setTempo(bpm, downbeat: number(2)) }
            return "grid \(job.grid.map { String(format: "%.2f BPM, offset %.3f, fixed %@", $0.bpm, $0.offset, $0.fixed ? "yes" : "no") } ?? "none"), step \(job.gridStep)"
        case "playtime":                       // playtime <out> <t> …: at each time, how long after play() the picture and the sound start moving
            guard words.count > 2 else { return "playtime <out> <t> …" }
            let out = words[1], steps = words[2...].compactMap(Double.init)
            Task { @MainActor in
                let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "measuring")
                defer { ProcessInfo.processInfo.endActivity(awake) }
                var lines: [String] = []
                for t in steps {
                    job.player.pause()
                    job.seek(t)
                    try? await Task.sleep(for: .milliseconds(1500))
                    let before = SimbiaCompositor.framesDrawn
                    let at = job.player.currentTime().seconds
                    let began = ProcessInfo.processInfo.systemUptime
                    job.play()
                    let called = ProcessInfo.processInfo.systemUptime
                    var playing = -1.0, picture = -1.0, moved = -1.0, waited = ""
                    while ProcessInfo.processInfo.systemUptime - began < 10, playing < 0 || picture < 0 || moved < 0 {
                        let now = ProcessInfo.processInfo.systemUptime - began
                        if playing < 0, job.player.timeControlStatus == .playing { playing = now }
                        if playing < 0, let why = job.player.reasonForWaitingToPlay?.rawValue, !waited.contains(why) { waited += why + " " }
                        if picture < 0, SimbiaCompositor.framesDrawn > before { picture = now }
                        if moved < 0, job.player.currentTime().seconds > at + 0.04 { moved = now }
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                    let mark = SimbiaCompositor.framesDrawn, from = job.player.currentTime().seconds
                    try? await Task.sleep(for: .milliseconds(2000))
                    let fps = Double(SimbiaCompositor.framesDrawn - mark) / 2, ran = job.player.currentTime().seconds - from
                    job.player.pause()
                    lines.append(String(format: "play at %.1f: call %.0f ms, playing after %.0f ms, new picture after %.0f ms, time moves after %.0f ms; then %.1f pictures/s, %.2f s of film in 2 s; waited: %@",
                                        t, (called - began) * 1000, playing * 1000, picture * 1000, moved * 1000, fps, ran, waited.isEmpty ? "-" : waited))
                    try? await Task.sleep(for: .milliseconds(500))
                }
                try? lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
            }
            return "timing"
        case "scrub":                          // scrub <from> <to> <steps> <ms> <out>: seeks as a drag does, one every <ms>; latencies written to <out>
            guard let a = number(1), let b = number(2), let n = number(3).map(Int.init), let ms = number(4), words.count > 5, n > 1 else { return "scrub <from> <to> <steps> <ms> <out>" }
            let raw = words[5] == "raw"                 // without reading back what the player shows at each step (that costs time itself)
            let out = words[(raw ? 6 : 5)...].joined(separator: " ")
            Task { @MainActor in
                let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "measuring")   // no App Nap: it held a background copy's timers back
                defer { ProcessInfo.processInfo.endActivity(awake) }
                SimbiaCompositor.resetStats()
                let began = ProcessInfo.processInfo.systemUptime
                final class Tally: @unchecked Sendable { var done: [Double] = [], dropped = 0, finishedAll = 0.0, black = 0, pictures = 0, none = 0, inSeek = 0.0, overslept = 0.0 }
                let tally = Tally()
                for i in 0..<n {
                    let asked = ProcessInfo.processInfo.systemUptime
                    let t = a + (b - a) * Double(i) / Double(n - 1)
                    job.seek(t)
                    let called = ProcessInfo.processInfo.systemUptime
                    tally.inSeek += called - asked
                    try? await Task.sleep(for: .milliseconds(Int(ms)))
                    tally.overslept += ProcessInfo.processInfo.systemUptime - called - ms / 1000
                    // what the player has to show now: nothing, a black picture, or a picture
                    if !raw, let item = job.player.currentItem {
                        if scrubOutput == nil || !item.outputs.contains(where: { $0 === scrubOutput }) {
                            let o = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                            item.add(o); scrubOutput = o
                        } else if let o = scrubOutput, o.hasNewPixelBuffer(forItemTime: item.currentTime()),
                                  let buffer = o.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil) {
                            CVPixelBufferLockBaseAddress(buffer, .readOnly)
                            if let base = CVPixelBufferGetBaseAddress(buffer) {
                                let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), row = CVPixelBufferGetBytesPerRow(buffer)
                                var sum = 0, count = 0
                                for y in stride(from: h / 10, to: h, by: h / 10) { for x in stride(from: w / 10, to: w, by: w / 10) {
                                    let px = base.advanced(by: y * row + x * 4).assumingMemoryBound(to: UInt8.self)
                                    sum += Int(px[0]) + Int(px[1]) + Int(px[2]); count += 3
                                } }
                                if count > 0, sum / count < 4 { tally.black += 1 } else { tally.pictures += 1 }
                            }
                            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
                        } else { tally.none += 1 }
                    }
                }
                let asked = ProcessInfo.processInfo.systemUptime
                var settled = SimbiaCompositor.framesDrawn, quiet = 0
                while quiet < 15, ProcessInfo.processInfo.systemUptime - asked < 20 {       // until no new picture for 150 ms
                    try? await Task.sleep(for: .milliseconds(10))
                    if SimbiaCompositor.framesDrawn == settled { quiet += 1 } else { settled = SimbiaCompositor.framesDrawn; quiet = 0; tally.finishedAll = ProcessInfo.processInfo.systemUptime }
                }
                let s = SimbiaCompositor.currentStats
                let text = String(format: "seeks %d every %.0f ms (%.2f s): pictures drawn %d (%.1f ms each, slowest %.0f ms), black (no footage) %d, cancelled %d; the loop took %.2f s (inside seek calls %.2f s, late wake-ups %.2f s); at the steps: new picture %d, black %d, none %d",
                                  n, ms, Double(n) * ms / 1000, s.frames, s.frames > 0 ? s.seconds / Double(s.frames) * 1000 : 0, s.slowest * 1000, s.empty, s.cancelled,
                                  asked - began, tally.inSeek, tally.overslept, tally.pictures, tally.black, tally.none)
                try? text.write(toFile: out, atomically: true, encoding: .utf8)
            }
            return "scrubbing"
        case "drawn":                          // frames the compositor has drawn so far (two calls a few seconds apart: the preview's fps)
            return "drawn \(SimbiaCompositor.framesDrawn) at \(String(format: "%.3f", ProcessInfo.processInfo.systemUptime))"
        case "stage":                          // stage <script|mood|…|edit|check>: a tab of the ad's pipeline | stage: where it is
            if let stage = words[safe: 1].flatMap(Pipeline.Stage.init(rawValue:)) { job.setStage(stage) }
            job.refreshPipeline()
            let b = job.board
            return "ad \(job.pipelineAd ?? "-"), stage \(job.pipelineStage.rawValue), item \(job.pipelineItem ?? "-") take \(job.pipelineTake ?? "-"); "
                + Pipeline.Stage.allCases.filter { b?.stages[$0] != nil }.map { "\($0.rawValue) \(b!.waiting($0))/\(b!.items($0).count)\(b!.done($0) ? " done" : "")" }.joined(separator: ", ")
        case "stagepick":                      // stagepick <item id> [take id]
            guard let item = job.board?.items(job.pipelineStage).first(where: { $0.id == words[safe: 1] }) else { return "no such item" }
            job.select(item, take: words[safe: 2]); return "picked \(item.id) take \(job.pipelineTake ?? "-")"
        case "stagemark":                      // stagemark good|fix|reject [note…]
            guard let verdict = words[safe: 1].flatMap(Pipeline.Verdict.init(rawValue:)) else { return "stagemark good|fix|reject [note]" }
            job.markPipeline(verdict, note: words.dropFirst(2).joined(separator: " ")); return "marked, now at \(job.pipelineItem ?? "-")"
        case "stagemenu":                      // stagemenu good|fix|reject <item #, from 1> [take #]: as from a card's own menu
            guard let verdict = words[safe: 1].flatMap(Pipeline.Verdict.init(rawValue:)), let n = Int(words[safe: 2] ?? ""),
                  let item = job.board?.items(job.pipelineStage)[safe: n - 1] else { return "stagemenu good|fix|reject <item #> [take #]" }
            job.markPipeline(verdict, on: item, take: Int(words[safe: 3] ?? "").flatMap { item.takes[safe: $0 - 1]?.id })
            return "menu \(verdict.rawValue) on \(item.id), now at \(job.pipelineItem ?? "-") take \(job.pipelineTake ?? "-"), mark \(job.board?.mark(item)?.mark.rawValue ?? "-")"
        case "stagepress":                     // stagepress good|fix|reject|off: the mark's field opened, as a press on its icon
            job.pipelinePending = words[safe: 1].flatMap(Pipeline.Verdict.init(rawValue:)); return "pending \(job.pipelinePending?.rawValue ?? "-")"
        case "block":                          // the 3D stage: add <kind> [model] | sel <#>|cam|off | set <#> x|z|turn|h <v> | cam x|z|y|turn|fov <v> | aim <x> <z> |
                                               // frame wide|medium|close|free | key add|del | seek <t> | shot add | scene add | mode plan|3d | take | view <path> | list
            let c = job.blocking
            let k = Int(words[safe: 2] ?? "") ?? -1
            let objects = c.scene?.objects ?? []
            switch words[safe: 1] {
            case "add": if let kind = words[safe: 2].flatMap(BlockingScene.Kind.init(rawValue:)) { c.add(kind, named: words[safe: 2] ?? "", model: words[safe: 3]) }
            case "sel": c.select(words[safe: 2] == "cam" ? .camera : objects[safe: k].map { .object($0.id) })
            case "set":
                if let o = objects[safe: k], let v = Double(words[safe: 4] ?? "") {
                    c.update(o.id) { o in
                        switch words[safe: 3] { case "x": o.x = v; case "z": o.z = v; case "y": o.y = v; case "turn": o.turn = v; case "h": o.h = v; case "w": o.w = v; default: break }
                    }
                }
            case "who":                        // block who <#> hair|skin|model <value>
                if let o = objects[safe: k], let v = words[safe: 4] {
                    c.update(o.id) { o in switch words[safe: 3] { case "hair": o.hair = v == "none" ? "" : v; case "skin": o.skin = v; case "haircolor": o.hairColor = v == "none" ? nil : v; case "model": o.model = v; case "pose": o.pose = BlockingScene.Pose(rawValue: v); case "outfit": o.outfit = BlockingScene.Outfit(rawValue: v); case "top": o.top = "#" + v; case "bottom": o.bottom = "#" + v
                        case "wear": o.wear = try? JSONDecoder().decode(BlockingScene.Wear.self, from: Data(v.utf8)); o.outfit = nil      // json without spaces
                        default: break } }
                }
            case "cam":
                if let v = Double(words[safe: 3] ?? "") {
                    c.setCamera { key in
                        switch words[safe: 2] { case "x": key.x = v; case "z": key.z = v; case "y": key.y = v; case "turn": key.turn = v; case "tilt": key.tilt = v; case "fov": key.fov = v; default: break }
                    }
                }
            case "aim": if let x = Double(words[safe: 2] ?? ""), let z = Double(words[safe: 3] ?? "") { c.aim(x: x, z: z) }
            case "ots": if let a = objects[safe: k], let b = objects[safe: Int(words[safe: 3] ?? "") ?? -1] { c.overShoulder(of: a.id, at: b.id) }
            case "line":                       // block line <person #|-> <text…>: a line said in the shot
                let who = objects[safe: k]?.id
                c.updateShot { $0.lines.append(BlockingScene.Line(who: who, text: words.dropFirst(3).joined(separator: " "))) }
            case "animatic": job.buildAnimatic(); return "building"
            case "swap":                       // block swap <animatic #> <file>: a clip in a 3D shot's place
                if let a = job.animaticShots[safe: k], words.count > 3 { job.replaceAnimatic(a.id, with: URL(fileURLWithPath: words[3...].joined(separator: " "))) }
                return job.animaticShots.map { "\($0.shot.label ?? "") \($0.drawn ? "3D" : "video")" }.joined(separator: " | ")
            case "look": if let x = Double(words[safe: 2] ?? ""), let y = Double(words[safe: 3] ?? "") { c.look(dx: x, dy: y) }
            case "frame": if let f = words[safe: 2].flatMap(BlockingScene.Framing.init(rawValue:)) { c.setFraming(f) }
            case "key": if words[safe: 2] == "del" { c.removeKey() } else { c.addKey() }
            case "seek": if let t = Double(words[safe: 2] ?? "") { c.seek(t) }
            case "shot": c.addShot()
            case "scene": c.addScene()
            case "mode": c.plan = words[safe: 2] != "3d"
            case "orbit": c.orbit(Double(words[safe: 2] ?? "") ?? 0)
            case "dolly": c.dolly(Double(words[safe: 2] ?? "") ?? 1)
            case "take": return "shot \(c.takeShot()?.path ?? "none")"
            case "view":                       // the editor's own view (the plan or 3D), drawn off screen
                guard words.count > 2, let tiff = c.editorPicture().tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return "block view <path>" }
                try? png.write(to: URL(fileURLWithPath: words[2...].joined(separator: " "))); return "wrote"
            default: break
            }
            let shot = c.shot
            return "scene \(c.scene?.name ?? "-") shot \(shot?.name ?? "-") t \(c.time) framing \(shot?.framing.rawValue ?? "-") target \(shot?.target ?? "-") keys \(shot?.keys.map { String(format: "%.2f", $0.t) }.joined(separator: ",") ?? "") cam \(c.view.map { String(format: "%.2f,%.2f,%.2f turn %.0f tilt %.0f fov %.0f", $0.x, $0.y, $0.z, $0.turn, $0.tilt, $0.fov) } ?? "-") | "
                + (c.scene?.objects ?? []).enumerated().map { "\($0.offset) \($0.element.kind.rawValue) «\($0.element.name)» \($0.element.x),\($0.element.z)" }.joined(separator: " | ")
        case "stagefull":                      // stagefull [off]: the picked take across the whole window
            job.pipelineFull = words[safe: 1] != "off"; return "full \(job.pipelineFull)"
        case "stageconfirm":                   // stageconfirm [off]
            job.confirmPipelineStage(words[safe: 1] != "off"); return "done \(job.board?.done(job.pipelineStage) ?? false)"
        case "moveall":                        // the «Все» button of the window a dragged caption brings up
            guard job.moveAllOffer != nil else { return "no offer" }
            job.moveAllCaptions(); return "moved all"
        case "viewdrag":                       // viewdrag x1 y1 x2 y2: a drag handed straight to the view under the point (window inactive)
            guard let x1 = number(1), let y1 = number(2), let x2 = number(3), let y2 = number(4), let window,
                  let root = window.contentView else { return "viewdrag x1 y1 x2 y2" }
            func event(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: location(CGPoint(x: x, y: y), in: window), modifierFlags: [],
                                   timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                   context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            }
            guard let target = root.hitTest(root.convert(location(CGPoint(x: x1, y: y1), in: window), from: nil)),
                  let down = event(.leftMouseDown, x1, y1) else { return "nothing there" }
            target.mouseDown(with: down)
            for k in 1...12 {
                let t = Double(k) / 12
                if let e = event(.leftMouseDragged, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t) { target.mouseDragged(with: e) }
            }
            if let up = event(.leftMouseUp, x2, y2) { target.mouseUp(with: up) }
            return "viewdrag on \(type(of: target))"
        case "sound":                          // sound <from> <to> [k]: what «+ Звук» offers there; with k, that choice put in
            guard let a = number(1), let b = number(2) else { return "sound from to [k]" }
            let pick = words.count > 3 ? Int(words[3]) : nil
            Task { @MainActor in
                let choices = await job.soundChoices(from: a, to: b)
                job.appendLog("sound choices: " + choices.map { "\($0.title) [\($0.clip.src.split(separator: "/").last ?? "") in \(String(format: "%.2f", $0.clip.inPoint)) at \(String(format: "%.2f", $0.clip.start)) for \(String(format: "%.2f", $0.clip.duration ?? 0))]" }.joined(separator: " | "))
                if let pick, choices.indices.contains(pick) { job.addVoice(choices[pick].clip); job.appendLog("sound added \(choices[pick].title)") }
            }
            return "looking"
        case "hover":                          // hover <x> <y>: the pointer moved there, no button down
            guard let x = number(1), let y = number(2), let window else { return "hover x y" }
            mouse(.mouseMoved, CGPoint(x: x, y: y), flags: [], count: 0, in: window); return "hovered"
        case "release":                        // release <x> <y>: lets go of a `drag … hold`
            guard let x = number(1), let y = number(2), let window else { return "release x y" }
            mouse(.leftMouseUp, CGPoint(x: x, y: y), flags: [], count: 1, in: window); return "released"
        case "key":
            guard words.count > 1, let code = UInt16(words[1]) else { return "key <code> [cmd]" }
            return key(code, flags: words.contains("cmd") ? .command : [])
        case "dump":
            return dump(job)
        case "covers":                         // covers <shot id>: «Закрыть текст» on that shot | covers: which shot is in it
            if words.count > 1 { job.beginCovers(words[1]) }
            return job.coverShot ?? "none"
        case "browser":                        // browser [close]: the project browser
            if words.count > 1 { job.closeBrowser(); return "closed" }
            job.openBrowser(); return "open"
        case "drawer":                         // drawer <titles|graphics|look|filters|shots|captions|close>: a track's drawer
            let lane = Lane.allCases.first { "\($0)" == words[safe: 1] }
            job.openDrawer(lane); return "drawer \(lane.map { "\($0)" } ?? "closed")"
        case "brief":                          // brief [close]: the project's brief and tasks
            if words.count > 1 { job.closeBrief(); return "closed" }
            job.openBrief(); return job.briefOpen ? "open" : "no project"
        case "clipscut":                       // clipscut <shot id>: the clip window for the cut after that shot
            guard words.count > 1 else { return "clipscut <shot id>" }
            job.openClips(insertingAfter: words[1]); return "open"
        case "rippleend":                      // rippleend <shot id> <time>: the shot's end ripple-trimmed to there
            guard words.count > 2, let t = Double(words[2]) else { return "rippleend <shot id> <time>" }
            job.rippleEnd(of: words[1], to: t); return "\(job.cues.count) captions"
        case "syncwords":                      // syncwords [<caption #>]: «Пересчитать по словам», all without a number
            job.syncToVoice(cue(words[safe: 1] ?? "").map { [$0.id] }); return "syncing"
        case "words":                          // words <from> <to>: the captions' words in that stretch
            guard let a = number(1), let b = number(2) else { return "words <from> <to>" }
            return ordered.filter { $0.end > a && $0.start < b }.map { c in
                job.timedWords(of: c).map { String(format: "%@@%.2f", $0.text, $0.start) }.joined(separator: " ")
            }.joined(separator: " | ")
        case "tools":
            guard words.count > 2, let c = cue(words[1]), let w = Int(words[2]) else { return "tools <caption> <word>" }
            job.clickWord(c, w); return "tools for \"\(job.timedWords(of: c)[safe: w]?.text ?? "?")\""
        case "audiotools":                     // audiotools <clip id>: the window a click on that sound clip opens
            guard parts.count > 1, job.audioClip(parts[1]) != nil else { return "clip?" }
            job.focus = .audio(parts[1]); job.audioTools = parts[1]; return "audio tools \(parts[1])"
        case "captionsfrom":                   // captionsfrom <clip id>: «Создать субтитры по звуку»
            guard parts.count > 1, job.audioClip(parts[1]) != nil else { return "clip?" }
            job.captionsFromVoice(parts[1]); return "listening to \(parts[1])"
        case "transition":                     // transition <id>: that transition picked (its settings under the shots)
            guard parts.count > 1, job.transitionClip(parts[1]) != nil else { return "transition?" }
            job.focus = .transition(parts[1]); return "transition \(parts[1])"
        case "pushword":                       // pushword <caption #> <word #> <time>: a word dragged in the captions drawer
            guard words.count > 3, let c = cue(words[1]), let w = Int(words[2]), let t = number(3) else { return "pushword <caption> <word> <time>" }
            job.pushWord(c.id, word: w, to: t, base: job.timedWords(of: c)); return "pushed"
        case "captionsin":                     // captionsin <from> <to>: «+ Субтитры по голосу» on that stretch
            guard let a = number(1), let b = number(2) else { return "captionsin <from> <to>" }
            job.captionsFromVoice(in: a, b); return "listening \(a)–\(b)"
        case "corners":                        // corners <#> <0…0.5> [all]: rounded corners of a video on the overlay track (or of all)
            guard let k = number(1).map(Int.init), job.layers.indices.contains(k), let v = number(2) else { return "corners <#> <v> [all]" }
            job.setCorners(v, of: job.layers[k].id, all: words.contains("all"), undoable: true)
            return job.layers.map { String(format: "%.2f", $0.transform?.corners ?? 0) }.joined(separator: " ")
        case "layertools":                     // layertools <#>: the window of a video on the overlay track
            guard parts.count > 1, let k = Int(parts[1]), let v = job.layers[safe: k] else { return "layer?" }
            job.focus = .shot(v.id); job.shotTools = v.id; return "layer tools \(v.id)"
        case "matte":                          // matte <#> | matte off: «Показать маску» for that overlay-track video
            let v = Int(words[safe: 1] ?? "").flatMap { job.layers[safe: $0] }
            job.showMatte(v?.id); return "matte \(v?.id ?? "off")"
        case "shottools":
            guard parts.count > 1, let k = Int(parts[1]), job.shots.indices.contains(k) else { return "shot?" }
            job.focus = .shot(job.shots[k].id); job.shotTools = job.shots[k].id; return "shot tools \(job.shots[k].id)"
        case "edges":                          // edges <shot #> first|last|both|cut|off: the frames a trim / slip / roll there shows over the picture
            guard let k = Int(words[safe: 1] ?? ""), let shot = job.shots[safe: k] else { return "edges <shot #> first|last|both|cut|off" }
            switch words[safe: 2] {
            case "first": job.showEdges(.first, of: shot.id)
            case "last": job.showEdges(.last, of: shot.id)
            case "both": job.showEdges(.both, of: shot.id)
            case "cut": job.showEdges(.cut, of: shot.id)
            default: EdgePreview.shared.clear()
            }
            return "edges \(shot.id) \(words[safe: 2] ?? "off")"
        case "picturemenu":                    // picturemenu <stage x> <stage y> [pick]: the right-click menu on the picture there (pick = its first item)
            guard let x = number(1), let y = number(2), let window else { return "picturemenu <x> <y> [pick]" }
            func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
            guard let view = window.contentView.map(views)?.first(where: { String(describing: type(of: $0)) == "DragView" }) else { return "no picture view" }
            let s = min(view.bounds.width / 1080, view.bounds.height / 1920)
            let at = view.convert(NSPoint(x: (view.bounds.width - 1080 * s) / 2 + x * s, y: view.isFlipped ? y * s : view.bounds.height - y * s), to: nil)
            guard let event = NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                  let menu = view.menu(for: event) else { return "no menu" }
            if words.contains("pick"), let item = menu.items.first, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
            return menu.items.map { "\($0.title)\($0.isEnabled ? "" : " (off)")" }.joined(separator: " | ") + " · focus \(job.focus)"
        case "scenevariants":                  // scenevariants <scene #> [<name>]: «Заменить на…» on that scene (with a name: picks it)
            guard let k = Int(words[safe: 1] ?? ""), let clip = job.overlays[safe: k] else { return "scenevariants <scene #> [<name>]" }
            let variants = job.overlayVariants(clip)
            if let name = words[safe: 2], let url = variants.first(where: { $0.lastPathComponent == name }) { job.replaceOverlay(clip.id, with: url) }
            let now = job.overlay(clip.id)
            return variants.map(\.lastPathComponent).joined(separator: ", ") + " · now \(now?.label ?? "-") glass \(now?.glass.map { ($0.mask as NSString).lastPathComponent } ?? "none")"
        case "musiclib":                       // musiclib | musiclib list | musiclib use <words of a track's name> | musiclib close
            switch words[safe: 1] {
            case "close": job.closeMusic(); return "closed"
            case "list", "use":
                guard let root = MusicLibrary.find(near: job.projectURL) else { return "no _ASSETS/MUSIC" }
                let all = MusicLibrary.tracks(in: root)
                let usage = job.projectURL.map { MusicLibrary.usage(projectsIn: $0.deletingLastPathComponent()) } ?? [:]
                if words[safe: 1] == "use" {
                    let want = words.dropFirst(2).map { $0.lowercased() }
                    guard let t = all.first(where: { t in want.allSatisfy { t.name.lowercased().contains($0) } }) else { return "no such track" }
                    job.useMusic(t); return "putting in \(t.name)"
                }
                return "\(all.count) tracks: " + all.map { "\($0.title) [\((usage[$0.url.standardizedFileURL.path] ?? []).joined(separator: ","))]" }.joined(separator: " | ")
            default: job.openMusic(); return "music library open"
            }
        case "aligntitles":                    // aligntitles <title #>: «Выровнять все заголовки по этому»; then every title's y
            guard let k = Int(words[safe: 1] ?? ""), let title = (job.project?.titles ?? [])[safe: k] else { return "aligntitles <title #>" }
            job.focus = .title(title.id)
            job.alignTitles(to: title.id)
            return (job.project?.titles ?? []).map { "\($0.id) y \($0.y.map { String(format: "%.0f", $0) } ?? "-")" }.joined(separator: ", ")
        case "speed":                          // speed <shot #> <x>: «Скорость» in the shot window; then the shot and its own sound
            guard let k = Int(words[safe: 1] ?? ""), let shot = job.shots[safe: k], let x = number(2) else { return "speed <shot #> <x>" }
            job.setSpeed(shot.id, x)
            let now = job.shot(shot.id)
            let sound = (job.project?.audio ?? []).filter { $0.src == shot.src }.map { String(format: "%@ ×%.3f in %.3f", $0.id, $0.speed, $0.inPoint) }
            return String(format: "%@ ×%.3f in %.3f · ", shot.id, now?.speed ?? 0, now?.inPoint ?? 0) + sound.joined(separator: ", ")
        case "menu":                           // the items of one menu in the menu bar
            guard parts.count > 1, let menu = NSApp.mainMenu?.items.first(where: { $0.title == parts.dropFirst().joined(separator: " ") })?.submenu else { return "menu?" }
            menu.delegate?.menuNeedsUpdate?(menu)             // as when it opens: SwiftUI fills its menus then
            menu.update()
            func keys(_ i: NSMenuItem) -> String {
                guard !i.keyEquivalent.isEmpty else { return "" }
                let m = i.keyEquivalentModifierMask
                return " [" + (m.contains(.shift) || i.keyEquivalent != i.keyEquivalent.lowercased() ? "⇧" : "") + (m.contains(.option) ? "⌥" : "") + (m.contains(.command) ? "⌘" : "") + i.keyEquivalent.uppercased() + "]"
            }
            return menu.items.map { $0.isSeparatorItem ? "—" : "\($0.state == .on ? "✓ " : "")\($0.title)\(keys($0))\($0.isEnabled ? "" : " (off)")" }.joined(separator: " | ")
        case "windows":                        // what is on screen: every visible window
            let list = NSApp.windows.filter(\.isVisible)
            return "\(list.count) visible: " + list.map { "\(type(of: $0)) \(Int($0.frame.width))×\(Int($0.frame.height))" }.joined(separator: ", ")
        case "title":
            guard parts.count > 1, let k = Int(parts[1]), job.titles.indices.contains(k) else { return "title?" }
            job.focus = .title(job.titles[k].id); job.titleTools = job.titles[k].id; return "title \(job.titles[k].text)"
        case "sticker":                        // emoji on title #: add <#> <emoji> | pick <#> <k> | set <#> <k> size|rot|x|y <v> | remove <#> <k> | list <#>
            guard let k = Int(words[safe: 2] ?? ""), let t = job.titles[safe: k] else { return "sticker add|pick|set|remove|list <title#> …" }
            switch words[safe: 1] {
            case "add": if let e = words[safe: 3] { job.addSticker(e, to: t.id); job.titleTools = t.id }
            case "pick": if let i = Int(words[safe: 3] ?? "") { job.focus = .title(t.id); job.sticker = StickerRef(title: t.id, index: i) }
            case "set":
                guard let i = Int(words[safe: 3] ?? ""), let v = number(5) else { return "sticker set <#> <k> size|rot|x|y <v>" }
                job.updateSticker(t.id, i) { s in
                    switch words[safe: 4] { case "size": s.size = v; case "rot": s.rotation = v; case "x": s.x = v; default: s.y = v }
                }
            case "remove": if let i = Int(words[safe: 3] ?? "") { job.removeSticker(t.id, i) }
            default: break
            }
            let list = (job.title(t.id)?.stickers ?? []).map { "\($0.emoji) \(Int($0.x)),\(Int($0.y)) \(Int($0.size))px \(Int($0.rotation))°" }
            return "\(list.joined(separator: " | ")) picked \(job.sticker.map { "\($0.index)" } ?? "-")"
        case "emojipack":                      // the title window's pack chips
            if let pack = words[safe: 1] { job.setEmojiPack(pack) }
            return "\(job.emojiPack) of \(AnimatedEmoji.packs), \(AnimatedEmoji.index(job.emojiPack).count) emoji"
        case "addtitle":                       // the timeline's "+ Title"
            job.ensureProject(); job.addTitle(at: job.currentTime)
            if case .title(let id) = job.focus, let t = job.title(id) { return "\(t.id) \(t.style) at \(t.start)" }
            return "?"
        case "shotset":                        // what the shot window's controls do
            let w = line.split(separator: " ").map(String.init)
            guard w.count > 2, let k = Int(w[1]), job.shots.indices.contains(k) else { return "shotset <shot> zoom in|out|none | dim | in <delta> | split" }
            let id = job.shots[k].id
            switch w[2] {
            case "zoom": if w.count > 3, let z = Shot.Zoom(rawValue: w[3]) { job.updateShot(id) { $0.zoom = z } }
            case "dim": job.updateShot(id) { $0.dim.toggle() }
            case "flip": job.updateShot(id) { $0.flip.toggle() }
            case "in": if w.count > 3, let d = Double(w[3]) { job.updateShot(id) { $0.inPoint += d } }
            case "split": job.splitShotAtPlayhead(id)
            case "scale": if w.count > 3, let v = Double(w[3]) { job.updateShot(id) { $0.scale = v } }
            case "crop": job.beginCrop(id)
            case "pan": if w.count > 4, let x = Double(w[3]), let y = Double(w[4]) { job.updateShot(id) { $0.panX = x; $0.panY = y } }
            default: return "?"
            }
            let s = job.shot(id)
            return "shot \(id): zoom \(s?.zoom.rawValue ?? "-"), scale \(s?.scale ?? 1) pan \(s?.panX ?? 0),\(s?.panY ?? 0), dim \(s?.dim ?? false), in \(s?.inPoint ?? -1); \(job.shots.count) shots"
        case "quit":                           // the normal way out: ends text editing, saves, quits
            DispatchQueue.main.async { NSApp.terminate(nil) }; return "quitting"
        case "close":
            job.editingWord = nil; job.shotTools = nil; job.audioTools = nil; job.overlayTools = nil; job.titleTools = nil; job.toolPanel = nil; job.checksOpen = false; return "closed"
        case "wordtext":
            let all = line.split(separator: " ", maxSplits: 3).map(String.init)
            guard all.count > 3, let c = cue(all[1]), let w = Int(all[2]) else { return "wordtext <caption> <word> <text>" }
            job.updateWord(c.id, word: w, to: all[3]); return "now \"\(job.cues.first { $0.id == c.id }?.text ?? "-")\""
        case "break":
            guard words.count > 2, let c = cue(words[1]), let w = Int(words[2]) else { return "break <caption> <word>" }
            job.toggleBreak(c.id, word: w); return "\(job.cues.count) captions"
        case "parword":
            guard words.count > 2, let c = cue(words[1]), let w = Int(words[2]) else { return "parword <caption> <word>" }
            job.toggleParagraph(at: c.id, word: w); return "\(job.paragraphs.count) paragraphs, \(job.cues.count) captions"
        case "shotcolour":                     // shotcolour <shot #> <path>: the shot window's colour part, drawn off screen
            guard words.count > 2, let k = Int(words[1]), job.shots.indices.contains(k) else { return "shotcolour <shot #> <path>" }
            let view: AnyView = AnyView(ShotColour(job: job, shot: job.shots[k]).padding(16).frame(width: 520)
                .background(Color(white: 0.12)).environment(\.colorScheme, .dark))
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return "no image" }
            do { try png.write(to: URL(fileURLWithPath: words[2...].joined(separator: " "))); return "wrote" } catch { return error.localizedDescription }
        case "filterpanel":                    // filterpanel <path>: the Filters panel (the picked filter's or the overall one's), drawn off screen
            guard words.count > 1 else { return "filterpanel <path>" }
            let view: AnyView = AnyView(FiltersPanel(job: job).padding(16).frame(width: 760)
                .background(Color(white: 0.12)).environment(\.colorScheme, .dark))
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return "no image" }
            do { try png.write(to: URL(fileURLWithPath: words[1...].joined(separator: " "))); return "wrote" } catch { return error.localizedDescription }
        case "layercutout":                    // layercutout <#> <path>: the overlay video window's place part, drawn off screen
            guard words.count > 2, let k = Int(words[1]), job.layers.indices.contains(k) else { return "layercutout <#> <path>" }
            let view: AnyView = AnyView(LayerCutout(job: job, shot: job.layers[k]).padding(16).frame(width: 520)
                .background(Color(white: 0.12)).environment(\.colorScheme, .dark))
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return "no image" }
            do { try png.write(to: URL(fileURLWithPath: words[2...].joined(separator: " "))); return "wrote" } catch { return error.localizedDescription }
        case "shotfilm":                       // shotfilm <shot #>: «Плёнка · как Seedance» as that shot's own colour
            guard words.count > 1, let k = Int(words[1]), job.shots.indices.contains(k) else { return "shotfilm <shot #>" }
            job.applyLookPreset(.film, toShot: job.shots[k].id); return "film on \(k)"
        case "shotpreset":                     // shotpreset <shot #> <preset id>: a saved shot filter as that shot's colour
            guard words.count > 2, let k = Int(words[1]), job.shots.indices.contains(k) else { return "shotpreset <shot #> <id>" }
            FilterPresets.shared.load(job.workspace)
            guard let preset = FilterPresets.shared.filters.first(where: { $0.id == words[2] }) else { return "no preset" }
            job.applyShotPreset(preset, to: job.shots[k].id); return "applied \(preset.name)"
        case "snapshotpop":
            guard parts.count > 1 else { return "path?" }
            return snapshot(to: parts.dropFirst().joined(separator: " "), popover: true)
        case "checks":
            job.refreshIssues()
            return "\(job.issues.count) issues: " + job.issues.map { "[\($0.kind.rawValue) \(String(format: "%.2f", $0.time))] \(job.describe($0))" }.joined(separator: " | ")
        case "fixall":
            job.fixAll(); job.refreshIssues(); return "\(job.issues.count) left, \(job.cues.count) captions"
        case "fix":
            guard words.count > 1, let kind = Issue.Kind(rawValue: words[1]) else { return "fix <kind>" }
            job.refreshIssues(); job.fix(job.issues.filter { $0.kind == kind }); return "\(job.issues.count) left"
        case "checkspanel":
            job.refreshIssues(); job.exportAfterChecks = false; job.checksOpen = true; return "\(job.issues.count) issues"
        case "exportcheck":                    // what Export does first; without issues it would open the save panel
            job.refreshIssues()
            guard job.issues.contains(where: \.fixable) else { return "nothing to check: Export goes straight on" }
            job.export(); return "checks open: \(job.checksOpen), before export \(job.exportAfterChecks)"
        case "panel":
            job.toolPanel = words.count > 1 ? ["find": .find, "glossary": .glossary, "pauses": .pauses][words[1]] : nil
            if job.toolPanel == .pauses { job.ensureProject() }
            return "panel \(String(describing: job.toolPanel))"
        case "glossary":
            if words.count > 2, words[1] == "add" { job.addToGlossary(words[2...].joined(separator: " ")) }
            if words.count > 2, words[1] == "remove" { job.removeFromGlossary(words[2...].joined(separator: " ")) }
            return "glossary \(job.glossary.words) → \(Glossary.file.path)"
        case "replace":
            let pair = line.dropFirst("replace ".count).components(separatedBy: " => ")
            guard pair.count == 2 else { return "replace <find> => <with>" }
            return "replaced \(job.replaceAll(pair[0], with: pair[1], wholeWords: true))"
        case "pauses", "cutpauses":
            guard let minimum = number(1) else { return "\(parts[0]) <seconds>" }
            let cut = parts[0] == "cutpauses"
            Task { @MainActor [weak job] in
                guard let job else { return }
                let voice = await job.voiceActivity()
                let found = job.document().pauses(minimum: minimum, voice: voice)
                job.appendLog("debug> pauses \(minimum): \(found.count), " + found.map { String(format: "%.2f–%.2f", $0.lowerBound, $0.upperBound) }.joined(separator: " "))
                if cut {
                    job.removePauses(found)
                    job.appendLog("debug> cut: \(String(format: "%.2f", job.duration)) s, \(job.shots.count) shots, \(job.project?.audio.count ?? 0) sound clips, \(job.cues.count) captions")
                }
            }
            return "listening (voice \(job.sync.voice == nil ? "not read yet" : "ready"))"
        case "grid":                           // the beat grid the timeline shows, and the magnet
            guard let g = job.grid else { return "no grid" }
            return String(format: "%.2f bpm, offset %.3f, magnet %@, file grid %@", g.bpm, g.offset, job.magnet ? "on" : "off",
                          job.project?.grid.map { String(format: "%.2f/%.3f", $0.bpm, $0.offset) } ?? "-")
        case "insertclip":                     // insertclip <shot id> <file>: the «+» on the cut after that shot → «Видео»
            guard words.count > 2 else { return "insertclip <shot id> <file>" }
            job.insertClip(URL(fileURLWithPath: words.dropFirst(2).joined(separator: " ")), after: words[1])
            return "inserting after \(words[1])"
        case "audiomove":                      // audiomove <id> <start>: a sound clip dragged along the timeline
            guard words.count > 2, let t = number(2) else { return "audiomove <id> <start>" }
            job.moveAudio(words[1], to: t)
            return "\(words[1]) at \(job.audioClip(words[1])?.start ?? -1)"
        case "audiotools":                     // the volume window of a sound clip, as a click on its track opens it
            guard words.count > 1, let clip = job.project?.audio.first(where: { $0.role.rawValue == words[1] || $0.id == words[1] }) else { return "audiotools voice|music|<id>" }
            job.audioTools = clip.id
            if let db = number(2) { job.updateAudio(clip.id) { $0.gain = pow(10, db / 20) } }
            return "\(clip.id) gain \(job.project?.audio.first { $0.id == clip.id }?.gain ?? 0)"
        case "shotedit":                       // shots: list | ripple <id> <end> | head <id> <start> | roll <id> <end> | move <id> <index> [video] | flag <id> <key> | note <id> <text>
            let id = words.count > 2 ? words[2] : ""
            switch words.count > 1 ? words[1] : "list" {
            case "ripple": if let t = number(3) { job.rippleEnd(of: id, to: t) }
            case "head": if let t = number(3) { job.rippleStart(of: id, to: t) }
            case "roll": if let t = number(3) { job.moveCut(after: id, to: t) }
            case "move": if let k = number(3) { job.moveShot(id, toIndex: Int(k), videoOnly: words[safe: 4] == "video") }
            case "delete": job.deleteShot(id, keepSound: words[safe: 3] == "keep")
            case "flag": if words.count > 3 { let k = words[3]; job.updateShot(id) { s in if s.issues.contains(k) { s.issues.removeAll { $0 == k } } else { s.issues.append(k) } } }
            case "note": job.updateShot(id) { $0.note = words.dropFirst(3).joined(separator: " ") }
            default: break
            }
            let shots = (job.project?.shots ?? []).map { s in
                "\(s.id) \(String(format: "%.2f-%.2f", s.start, s.end)) in \(String(format: "%.2f", s.inPoint))" + (s.flagged ? " ⚑\(s.issues)\(s.note ?? "")" : "")
            }.joined(separator: " | ")
            let audio = (job.project?.audio ?? []).map { c in
                "\(c.id) at \(String(format: "%.2f", c.start)) in \(String(format: "%.2f", c.inPoint)) for \(c.duration.map { String(format: "%.2f", $0) } ?? "–")"
            }.joined(separator: " | ")
            let caps = job.cues.map { String(format: "%.2f", $0.start) }.joined(separator: ",")
            return "SHOTS \(shots) || AUDIO \(audio) || CUES \(caps) || dur \(String(format: "%.2f", job.project?.duration ?? 0))"
        case "transition":                     // transitions: add <shot#> | set <#> kind|dur|dir <v> | focus <#> | delete <#> | list
            let list = job.transitions
            let k = Int(words[safe: 2] ?? "") ?? -1
            switch words[safe: 1] ?? "" {
            case "add" where job.shots.indices.contains(k): job.addTransition(after: job.shots[k].id)
            case "focus" where list.indices.contains(k): job.focus = .transition(list[k].id); job.libraryTab = .transitions
            case "set" where list.indices.contains(k):
                let v = words[safe: 4] ?? ""
                job.updateTransition(list[k].id) { c in
                    switch words[safe: 3] {
                    case "kind": if let kind = TransitionClip.Kind(rawValue: v) { c.kind = kind }
                    case "dir": if let d = TransitionClip.Direction(rawValue: v) { c.direction = d }
                    default: if let x = Double(v) { c.duration = x }
                    }
                }
            case "delete" where list.indices.contains(k): job.deleteTransition(list[k].id)
            default: break
            }
            return job.transitions.map { "\($0.id) after \($0.after) \($0.kind.rawValue) \($0.duration) \($0.direction.rawValue)" }.joined(separator: " | ")
        case "filter":                         // filters: add | focus <#> | set <#> exposure|contrast|saturation|warmth|tint <v> | move <#> <start> <length> | delete <#> | look
            let list = job.filters
            let k = Int(words[safe: 2] ?? "") ?? -1
            switch words[safe: 1] ?? "" {
            case "add": job.addFilter()
            case "look": job.focus = .look; job.libraryTab = .filters; if job.project?.look == nil { job.updateLook { _ in } }
            case "focus" where list.indices.contains(k): job.focus = .filter(list[k].id); job.libraryTab = .filters
            case "set" where list.indices.contains(k):
                if let v = number(4) {
                    job.updateFilter(list[k].id) { f in
                        switch words[safe: 3] {
                        case "exposure": f.grade.exposure = v; case "contrast": f.grade.contrast = v; case "saturation": f.grade.saturation = v
                        case "warmth": f.grade.warmth = v; case "tint": f.grade.tint = v
                        case "film": f.take(.film)
                        default:                   // curve | split | fade | vignette | grain | chromatic | soften | motion
                            var l = f.look ?? .neutral
                            switch words[safe: 3] {
                            case "curve": l.contrast = v; case "split": l.split = v; case "fade": l.fade = v; case "vignette": l.vignette = v
                            case "grain": l.grain = v; case "chromatic": l.chromatic = v; case "soften": l.soften = v; case "motion": l.motionBlur = v
                            default: break
                            }
                            f.look = l
                        }
                    }
                }
            case "move" where list.indices.contains(k): if let a = number(3), let b = number(4) { job.updateFilter(list[k].id) { $0.start = a; $0.duration = b } }
            case "delete" where list.indices.contains(k): job.deleteFilter(list[k].id)
            default: break
            }
            return job.filters.map { String(format: "%@ %.2f-%.2f e%.2f w%.2f", $0.id, $0.start, $0.end, $0.grade.exposure, $0.grade.warmth) }.joined(separator: " | ")
        case "capmove":                        // a caption dragged on the timeline: capmove <#> <start> [<#> <start> … one drag]
            let ordered = job.orderedCues
            guard words.count > 2, let k = Int(words[1]), ordered.indices.contains(k) else { return "capmove <#> <start>…" }
            let cue = ordered[k], base = job.cues
            job.pushHistory()
            for t in words.dropFirst(2).compactMap(Double.init) { job.move(cue.id, to: t, keeping: cue.end - cue.start, base: base) }
            return job.orderedCues[max(0, k - 1)...min(ordered.count - 1, k + 1)].map { c in
                String(format: "%.2f-%.2f ", c.start, c.end) + c.text + " [" + c.words.map { String(format: "%.2f", $0.start) }.joined(separator: ",") + "]"
            }.joined(separator: " | ")
        case "audioedit":                      // sound clips: list | move <id> <start> | trim <id> <from> <to> | split <id> <t> | delete <id>
            let id = words.count > 2 ? words[2] : ""
            switch words.count > 1 ? words[1] : "list" {
            case "move": if let t = number(3) { job.moveAudio(id, to: t) }
            case "trim": if let a = number(3), let b = number(4) { job.trimAudio(id, from: a, to: b) }
            case "split": if let t = number(3) { job.focus = .audio(id); job.seek(t); job.splitAtPlayhead() }
            case "delete": job.focus = .audio(id); job.deleteAudio(id)
            default: break
            }
            return (job.project?.audio ?? []).map { c in
                "\(c.id) \(c.role.rawValue) at \(c.start) in \(c.inPoint) for \(c.duration.map { String(format: "%.3f", $0) } ?? "–")"
            }.joined(separator: " | ")
        case "review":                         // the Graphics tab: a review's card at the playhead ("own" = one to fill in)
            if job.reviews == nil { job.loadReviews() }
            guard words.count > 1 else { return "review <#>|own — \(job.reviews?.reviews.count ?? 0) in \(job.reviews?.folder.path ?? "none")" }
            if words[1] == "own" { job.addReview(nil) } else {
                guard let i = Int(words[1]), let r = job.reviews?.reviews[safe: i] else { return "no review \(words[1])" }
                job.addReview(r)
            }
            if case .title(let id) = job.focus, let t = job.title(id) { return "\(t.id) \(t.style) \(t.kicker ?? "") photo \(t.image ?? "-")" }
            return "?"
        case "collage", "slider":              // the Graphics tab's two buttons
            job.addReviewGraphic(style: words[0] == "collage" ? "T9" : "T10")
            if case .title(let id) = job.focus, let t = job.title(id) { return "\(t.id) \(t.style) \(t.reviews?.map(\.name) ?? [])" }
            return "?"
        case "togglereview":                   // a click on a review with a collage or slider selected
            guard case .title(let id) = job.focus, let i = Int(words[safe: 1] ?? ""), let r = job.reviews?.reviews[safe: i] else { return "togglereview <#> (a collage/slider selected)" }
            job.toggleReview(r, in: id)
            return "\(job.title(id)?.reviews?.map(\.name) ?? [])"
        case "scene":                          // a kit scene at the playhead
            if job.motionScenes == nil { job.loadMotion() }
            guard let name = words[safe: 1], let scene = job.motionScenes?.first(where: { $0.name == name }) else {
                return "scene <name> — \(job.motionScenes?.map(\.name) ?? [])"
            }
            job.addOverlay(scene)
            return "\(job.overlays.count) overlays"
        case "overlaylength":                  // the right edge of a scene dragged: overlaylength <#> <seconds> | overlaylength <#> reset
            guard let k = Int(words[safe: 1] ?? ""), let clip = job.overlays[safe: k] else { return "overlaylength <#> <seconds|reset>" }
            if words[safe: 2] == "reset" { job.updateOverlay(clip.id) { $0.duration = nil } }
            else if let s = number(2) { job.updateOverlay(clip.id) { $0.duration = max(0.3, s) } }
            job.rebuildIfPictureChanged()
            let now = job.overlay(clip.id) ?? clip
            return "\(clip.id) \(now.start) + \(MotionLibrary.duration(now, projectURL: job.projectURL)) (set \(now.duration.map { "\($0)" } ?? "-"))"
        case "overlaytools":                   // a click on a scene in the Graphics track
            guard let k = Int(words[safe: 1] ?? ""), let clip = job.overlays[safe: k] else { return "overlaytools <#>" }
            job.focus = .overlay(clip.id); job.overlayTools = clip.id
            return "\(clip.id) \(clip.label ?? "") at \(clip.start)"
        case "dragpiece":                      // a drag on the picture: from stage point (x, y) by (dx, dy); "reset" = double click
            guard let x = number(1), let y = number(2) else { return "dragpiece <x> <y> <dx> <dy> | dragpiece <x> <y> reset" }
            guard let hit = job.overlayRenderer.piece(at: CGPoint(x: x, y: y), time: job.currentTime) else { return "nothing there" }
            if words[safe: 3] == "reset" { job.setOffset(hit, nil); return "\(hit) reset" }
            let from = job.offset(of: hit) ?? .zero
            job.setOffset(hit, CGPoint(x: from.x + (number(3) ?? 0), y: from.y + (number(4) ?? 0)))
            job.rebuildIfPictureChanged()
            return "\(hit) -> \(job.offset(of: hit).map { "\($0.x), \($0.y)" } ?? "-")"
        case "gallery":                        // the footage library for shot # (from the shot window's button)
            guard let k = Int(words[safe: 1] ?? ""), let shot = job.shots[safe: k] else { job.closeGallery(); return "closed" }
            job.openGallery(for: shot.id)
            return "gallery for \(shot.id): \(job.galleryMoments.count) moments"
        case "clips":                          // clips <shot #> [<file>]: the double click on a shot; with a file, puts it in
            guard let k = Int(words[safe: 1] ?? ""), let shot = job.shots[safe: k] else { job.closeClips(); return "closed" }
            if words.count > 2 { job.putClip(URL(fileURLWithPath: words.dropFirst(2).joined(separator: " ")), into: shot.id); return "\(shot.id) <- \(job.shot(shot.id)?.src ?? "-")" }
            job.openClips(for: shot.id)
            return "clips for \(shot.id), folder \(job.clipsFolder?.path ?? "none")"
        case "layers":                         // layers | layers add <time> <file> | layers del <#>: the overlay track
            if words[safe: 1] == "add", let t = number(2), words.count > 3 {
                job.addLayer(URL(fileURLWithPath: words.dropFirst(3).joined(separator: " ")), at: t); return "adding at \(t)"
            }
            if words[safe: 1] == "del", let k = Int(words[safe: 2] ?? ""), let v = job.layers[safe: k] { job.deleteLayer(v.id); return "deleted \(v.id)" }
            return job.layers.map { String(format: "%@ %.2f-%.2f in %.2f %@", $0.id, $0.start, $0.end, $0.inPoint, $0.label ?? $0.src) }
                .joined(separator: " | ")
        case "galleryhide":                    // "Hide from the library" on the picked moment
            guard let m = job.galleryPicked else { return "pick first" }
            job.hideMoment(m, why: words[safe: 1] ?? "pink tip")
            return "hidden \(m.clip) \(m.from)-\(m.to); \(job.galleryMoments.count) moments left"
        case "gallerypick", "galleryuse":      // a click (or double click) on moment # of the open category
            let list = job.galleryMoments.filter { $0.category == job.galleryCategory }
            guard let k = Int(words[safe: 1] ?? ""), let m = list[safe: k] else { return "\(job.galleryCategory.rawValue): \(list.count) moments" }
            job.galleryPicked = m
            if words[0] == "galleryuse", let id = job.galleryShot { job.useMoment(m, for: id); job.closeGallery() }
            return "\(m.clip) \(m.from)-\(m.to)"
        case "capopt":                         // the caption settings: capitals, italic, how plain captions come in
            guard words.count > 1 else { return "capopt upper | italic | accents | entrance pop|words|rise|fade" }
            switch words[1] {
            case "upper": job.setCaptions { $0.uppercase.toggle() }
            case "italic": job.setCaptions { $0.italic.toggle() }
            case "accents": job.setCaptions { $0.accents.toggle() }
            case "entrance":
                guard words.count > 2, let e = CaptionEntrance(rawValue: words[2]) else { return "entrance?" }
                job.setCaptions { $0.entrance = e == .own ? nil : e }
            default: return "?"
            }
            let c = job.project?.captions
            return "upper \(c?.uppercase ?? false), italic \(c?.italic ?? false), accents \(c?.accents ?? true), entrance \(c?.entrance?.rawValue ?? "own")"
        case "zoom":                           // the timeline's zoom and where it starts, in seconds
            guard let z = number(1) else { return "zoom <factor> [start]" }
            job.timelineZoom = z; job.timelineOffset = number(2) ?? job.timelineOffset
            return "zoom \(job.timelineZoom) from \(job.timelineOffset)"
        case "shuttle":
            guard words.count > 1, let d = Int(words[1]) else { return "shuttle -1|0|1" }
            job.shuttle(d); return "rate \(job.player.rate), reverse \(job.player.currentItem?.canPlayReverse ?? false)"
        case "wordstart":
            guard words.count > 3, let c = cue(words[1]), let w = Int(words[2]), let t = Double(words[3]) else { return "wordstart <caption> <word> <seconds>" }
            job.pushHistory(); job.moveWordStart(c.id, word: w, to: t)
            return job.timedWords(of: job.cues.first { $0.id == c.id }!).map { "\($0.text)@\(String(format: "%.3f-%.3f", $0.start, $0.end))" }.joined(separator: " ")
        case "nudgeword":
            guard words.count > 4, let c = cue(words[1]), let w = Int(words[2]), let f = Double(words[4]) else { return "nudgeword <caption> <word> start|end <frames>" }
            job.nudgeWord(c.id, word: w, start: words[3] == "start", frames: f)
            let now = job.cues.first { $0.id == c.id }!
            return String(format: "caption %.3f-%.3f: ", now.start, now.end) + job.timedWords(of: now).map { "\($0.text)@\(String(format: "%.3f-%.3f", $0.start, $0.end))" }.joined(separator: " ")
        case "suggest":
            guard words.count > 1, let k = Int(words[1]), job.shots.indices.contains(k) else { return "suggest <shot>" }
            job.loadFootage()
            guard job.footageState == .ready else { return "footage \(job.footageState) — ask again" }
            return job.suggestions(for: job.shots[k]).map { "\($0.clip) @\(String(format: "%.1f", $0.from)) \($0.tag) [\($0.who)] used \($0.usedIn)" }.joined(separator: " | ")
        case "usesuggest":
            guard words.count > 2, let k = Int(words[1]), let n = Int(words[2]), job.shots.indices.contains(k) else { return "usesuggest <shot> <n>" }
            let shot = job.shots[k]
            let list = job.suggestions(for: shot)
            guard list.indices.contains(n) else { return "no suggestion \(n)" }
            job.useFootage(list[n], for: shot.id)
            let now = job.shot(shot.id)
            return "shot \(k): \(now?.label ?? "-") in \(now?.inPoint ?? -1)"
        case "simclaude":                      // the file changes on disk the way Claude changes it
            guard parts.count > 1, let url = job.projectURL, var p = try? Project.load(from: url), !p.titles.isEmpty else { return "no project with titles" }
            p.titles[0].text = parts.dropFirst().joined(separator: " ")
            p.revision += 1
            p.savedBy = "claude"
            do { try p.save(to: url); return "wrote revision \(p.revision)" } catch { return error.localizedDescription }
        default:
            return "unknown command"
        }
    }

    // MARK: State

    private func dump(_ job: Job) -> String {
        let ordered = job.orderedCues
        let index = { (id: Cue.ID?) in ordered.firstIndex { $0.id == id }.map(String.init) ?? "-" }
        let picked = ordered.indices.filter { job.selection.contains(ordered[$0].id) }
        let sizes = job.paragraphs.map(\.count)
        return "captions \(ordered.count), selected \(index(job.selected)), selection \(picked.prefix(12))\(picked.count > 12 ? "…" : "") (\(picked.count)), "
            + "focus \(job.focus), style \(job.captionStyle), paragraphs \(sizes.count) \(sizes.prefix(12)), marked \(job.cues.filter(\.paragraph).count), "
            + "undo \(job.canUndo), revision \(job.syncStatus?.revision ?? -1), tab \(job.libraryTab?.rawValue ?? "auto"), t \(String(format: "%.2f", job.currentTime)), "
            + "active \(NSApp.isActive), key \(window?.isKeyWindow ?? false)"
    }

    // MARK: Synthetic input

    /// The editor window: the largest visible one (a tools popover is a small window of its own).
    private var window: NSWindow? {
        NSApp.windows.filter { $0.isVisible && $0.contentView != nil }.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// Window points from the top-left, as in a snapshot divided by its scale.
    private func location(_ p: CGPoint, in window: NSWindow) -> NSPoint {
        NSPoint(x: p.x, y: (window.contentView?.bounds.height ?? 0) - p.y)
    }

    private func mouse(_ type: NSEvent.EventType, _ p: CGPoint, flags: NSEvent.ModifierFlags, count: Int, in window: NSWindow) {
        guard let event = NSEvent.mouseEvent(with: type, location: location(p, in: window), modifierFlags: flags,
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: count, pressure: type == .leftMouseUp ? 0 : 1) else { return }
        NSApp.postEvent(event, atStart: false)
    }

    private func click(_ p: CGPoint, flags: NSEvent.ModifierFlags, count: Int) -> String {
        guard let window else { return "no window" }
        for n in 1...count {
            mouse(.leftMouseDown, p, flags: flags, count: n, in: window)
            mouse(.leftMouseUp, p, flags: flags, count: n, in: window)
        }
        return "clicked \(p)"
    }

    private func drag(from a: CGPoint, to b: CGPoint, release: Bool = true) -> String {
        guard let window else { return "no window" }
        mouse(.leftMouseDown, a, flags: [], count: 1, in: window)
        for k in 1...12 {
            let t = Double(k) / 12
            mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), flags: [], count: 1, in: window)
        }
        if release { mouse(.leftMouseUp, b, flags: [], count: 1, in: window) }
        return "dragged \(a) → \(b)" + (release ? "" : ", held")
    }

    private func key(_ code: UInt16, flags: NSEvent.ModifierFlags) -> String {
        guard let window,
              let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)
        else { return "no event" }
        NSApp.postEvent(event, atStart: false)
        return "key \(code)"
    }

    // MARK: Pictures

    private var output: AVPlayerItemVideoOutput?
    private var scrubOutput: AVPlayerItemVideoOutput?

    private func videoFrame(_ item: AVPlayerItem, at time: CMTime, to path: String) -> String {
        if output == nil || !item.outputs.contains(where: { $0 === output }) {
            let o = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            item.add(o)
            output = o
            item.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: nil)
            return "output attached — run videoframe again"
        }
        guard let buffer = output?.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return "no frame at \(time.seconds)" }
        let image = CIImage(cvPixelBuffer: buffer)
        guard let cg = CIContext().createCGImage(image, from: image.extent) else { return "no image" }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return "no png" }
        do { try png.write(to: URL(fileURLWithPath: path)); return "wrote \(path) @\(time.seconds)" } catch { return error.localizedDescription }
    }

    private func snapshot(to path: String, popover: Bool = false) -> String {
        let pick = popover ? NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0 !== window }.last : window
        guard let pick, let view = pick.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return "no window" }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return "no image" }
        do {
            try png.write(to: URL(fileURLWithPath: path))
            return "wrote \(path) — \(Int(view.bounds.width))×\(Int(view.bounds.height)) pt, \(rep.pixelsWide)×\(rep.pixelsHigh) px"
        } catch { return error.localizedDescription }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
