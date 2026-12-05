import AVFoundation
import CoreImage
import XCTest
@testable import SimbiaCore

/// What has broken before, kept from breaking again: caption sizes and entrances, motion blur across a clip's own cuts,
/// overlay videos' corners, the overall filter, and a build that must leave memory when it is replaced.
final class RenderTests: XCTestCase {
    private let size = CGSize(width: 540, height: 960)

    private func chunk(_ words: [String], start: Double = 1) throws -> Chunk {
        let list = words.enumerated().map { i, w in
            ["text": w, "start": start + Double(i) * 0.3, "end": start + Double(i + 1) * 0.3, "accent": false] as [String: Any]
        }
        let json: [String: Any] = ["id": "c1", "start": start, "end": start + Double(words.count) * 0.3 + 0.5, "words": list]
        return try JSONDecoder().decode(Chunk.self, from: JSONSerialization.data(withJSONObject: json))
    }

    /// The picture as RGBA bytes (top row first).
    private func pixels(_ image: CIImage) -> [UInt8] {
        let w = Int(size.width), h = Int(size.height)
        var out = [UInt8](repeating: 0, count: w * h * 4)
        RenderContext.sharedCI.render(image, toBitmap: &out, rowBytes: w * 4, bounds: CGRect(origin: .zero, size: size),
                                      format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return out
    }

    private func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var sum = 0
        for i in stride(from: 0, to: a.count, by: 4) { sum += abs(Int(a[i]) - Int(b[i])) + abs(Int(a[i + 1]) - Int(b[i + 1])) + abs(Int(a[i + 2]) - Int(b[i + 2])) }
        return Double(sum) / Double(a.count / 4 * 3)
    }

    /// A picture with soft shapes all over (a blurred checkerboard — footage has no hard-edged pattern: moved a little,
    /// it differs a little), moved `shift` px to the right.
    private func board(_ shift: Double, dark: CIColor = .black, light: CIColor = .white, cell: Double = 60) -> CIImage {
        CIFilter(name: "CICheckerboardGenerator", parameters: [
            "inputCenter": CIVector(x: shift, y: 0), "inputColor0": dark, "inputColor1": light, "inputWidth": cell, "inputSharpness": 1.0,
        ])!.outputImage!.cropped(to: CGRect(x: -200, y: -200, width: size.width + 400, height: size.height + 400))
            .applyingGaussianBlur(sigma: 9).cropped(to: CGRect(origin: .zero, size: size))
    }

    private func image(_ picture: CIImage) -> CGImage {
        RenderContext.sharedCI.createCGImage(picture, from: CGRect(origin: .zero, size: size))!
    }

    private func buffer(_ image: CIImage) throws -> CVPixelBuffer {
        let b = try XCTUnwrap(MotionBlur.buffer(Int(size.width), Int(size.height)))
        RenderContext.sharedCI.render(image, to: b, bounds: CGRect(origin: .zero, size: size), colorSpace: MotionBlur.srgb)
        return b
    }

    // MARK: Captions

    func testCaptionSizeFollowsTheTrackSize() throws {
        let c = try chunk(["Is", "anyone", "using", "this", "chair?"])
        for id in ["s2", "s5", "s7", "s11", "s12"] {
            let style = try XCTUnwrap(CaptionStyle(id: id))
            let full = CaptionPainter.layout(c, style: style, options: CaptionOptions()).size
            let half = CaptionPainter.layout(c, style: style, options: CaptionOptions(textSize: 0.5)).size
            XCTAssertEqual(half, full * 0.5, accuracy: 0.01, "style \(id)")
            // the «small text» check is about what had to shrink, not about the size the editor chose
            XCTAssertEqual(style.textScale(c, options: CaptionOptions(textSize: 0.5)), style.textScale(c, options: CaptionOptions()), accuracy: 0.001)
        }
    }

    func testRememberedSizeIsTheLayoutSize() throws {
        let c = try chunk(["You", "really", "don't", "know", "anything."])
        let style = try XCTUnwrap(CaptionStyle(id: "s7"))
        var options = CaptionOptions(uppercase: true, textSize: 0.8)
        let laid = CaptionPainter.layout(c, style: style, options: options).size
        XCTAssertEqual(CaptionPainter.fitSize(c, style: style, options: options), laid)
        XCTAssertEqual(CaptionPainter.fitSize(c, style: style, options: options), laid)        // from the cache
        let longer = try chunk(["You", "really", "don't", "know", "anything", "at", "all."])
        XCTAssertLessThan(CaptionPainter.fitSize(longer, style: style, options: options), laid)  // other words, another fit
    }

    /// Two-line styles: a caption stays on one line while it fits and only what does not fit goes down — the first
    /// line filled, the sentence not halved (Bogdan 03.12.2026).
    func testTwoLineStyleWrapsOnlyWhatDoesNotFit() throws {
        let style = try XCTUnwrap(CaptionStyle(id: "s7"))
        let short = try chunk(["Another", "box?"])
        let medium = try chunk(["You", "got", "all", "that", "in", "two", "boxes", "and", "her", "divorce?"])
        // the longest caption sets the one size for all («same size»): its own two lines fill the room either way
        let long = try chunk(["If", "your", "husband", "is", "going", "to", "notice", "somebody's", "smile,", "you", "make", "it", "yours."])
        var options = CaptionOptions(uppercase: true)
        options.fixedSize = CaptionPainter.uniformSize([short, medium, long], style: style, options: options)
        func lines(_ l: CaptionPainter.Layout) -> [[String]] {
            var out: [(Double, [String])] = []
            for w in l.words {
                if let i = out.firstIndex(where: { abs($0.0 - w.baseline) < 0.5 }) { out[i].1.append(w.text) } else { out.append((w.baseline, [w.text])) }
            }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        XCTAssertEqual(lines(CaptionPainter.layout(short, style: style, options: options)).count, 1)
        let both = lines(CaptionPainter.layout(medium, style: style, options: options))
        XCTAssertEqual(both.count, 2, "\(both)")
        XCTAssertGreaterThan(both[0].count, both[1].count + 2, "\(both)")           // the first line filled, not half
        XCTAssertEqual(lines(CaptionPainter.layout(long, style: style, options: options)).count, 2)
        // the editor's own break still wins
        var broken = medium
        broken.words[3].br = true
        XCTAssertEqual(lines(CaptionPainter.layout(broken, style: style, options: options)).first?.count, 4)
    }

    func testEntranceOfADesignedStyle() throws {
        let c = try chunk(["Go", "ahead."])
        let style = try XCTUnwrap(CaptionStyle(id: "s7"))
        // as designed: word by word
        let own = CaptionPainter.layout(c, style: style, options: CaptionOptions(entrance: .own))
        XCTAssertGreaterThan(own.words[1].start, own.words[0].start)
        // a chosen pop: the caption comes in whole
        let pop = CaptionPainter.layout(c, style: style, options: CaptionOptions(entrance: .pop))
        XCTAssertEqual(pop.words[1].start, pop.words[0].start)
        // word by word and karaoke keep each word's own start
        for entrance in [CaptionEntrance.words, .karaoke] {
            let l = CaptionPainter.layout(c, style: style, options: CaptionOptions(entrance: entrance))
            XCTAssertGreaterThan(l.words[1].start, l.words[0].start, "\(entrance)")
        }
        // the plain styles pop whole when nothing is chosen
        let plain = CaptionPainter.layout(c, style: try XCTUnwrap(CaptionStyle(id: "s11")), options: CaptionOptions(entrance: .own))
        XCTAssertEqual(plain.words[1].start, plain.words[0].start)
    }

    // MARK: Motion blur

    func testMotionIsBlurred() {
        let current = board(8), sharp = pixels(current)
        let blurred = pixels(MotionBlur.apply(current, previous: board(0), next: board(16), size: size, shutter: 0.5))
        XCTAssertGreaterThan(difference(sharp, blurred), 0.15, "a moving picture is blurred along its motion")
    }

    func testNoBlurAcrossACutInsideAClip() {
        // the frame before is another picture (the clip's own cut); the frame after is this picture, still
        let current = board(0), other = board(0, dark: CIColor(red: 0.8, green: 0.1, blue: 0.1), light: CIColor(red: 0.1, green: 0.2, blue: 0.7), cell: 90)
        let out = pixels(MotionBlur.apply(current, previous: other, next: current, size: size, shutter: 0.5))
        XCTAssertLessThan(difference(pixels(current), out), 0.05, "the shot's first frame stays sharp")
    }

    func testBlurAfterACutFollowsTheNextFrame() throws {
        // a cut before this frame, and the picture moves on from here: blurred by its own motion, not by the other angle
        let current = board(0), other = board(0, dark: CIColor(red: 0.8, green: 0.1, blue: 0.1), light: CIColor(red: 0.1, green: 0.2, blue: 0.7), cell: 90)
        let out = pixels(MotionBlur.apply(current, previous: other, next: board(8), size: size, shutter: 0.5))
        let own = pixels(MotionBlur.apply(current, previous: board(-8), next: board(8), size: size, shutter: 0.5))
        let smeared = pixels(MotionBlur.apply(current, flow: try XCTUnwrap(MotionBlur.flow(image(other), image(current))),
                                              scale: Double(size.width) / Double(size.width) * 0.5, size: size))
        XCTAssertLessThan(difference(out, own), 1.5, "as if the frame before were its own")
        XCTAssertGreaterThan(difference(smeared, own), difference(out, own) * 3, "the smear the other angle would have made")
    }

    func testNoInBetweenAcrossACut() throws {
        let a = try buffer(board(0)), b = try buffer(board(0, dark: CIColor(red: 0.8, green: 0.1, blue: 0.1), light: CIColor(red: 0.1, green: 0.2, blue: 0.7), cell: 90))
        XCTAssertNil(Tween.draw(a, b, at: 0.5, fine: false), "two angles have no frame between them")
        XCTAssertNotNil(Tween.draw(a, try buffer(board(4)), at: 0.5, fine: false), "two frames of one picture do")
    }

    // MARK: Overlay videos

    func testRoundedCornersOfAnOverlayVideo() {
        let picture = CIImage(color: .white).cropped(to: CGRect(origin: .zero, size: size))
        func alpha(_ corners: Double, x: Int, y: Int) -> UInt8 {
            let framed = Keyer.frame(picture, canvas: size, zoom: 1, pan: .zero, mirror: false, place: LayerTransform(scale: 0.5, corners: corners))
            return pixels(framed)[(y * Int(size.width) + x) * 4 + 3]
        }
        // the box is 270 × 480 in the middle: its top-left corner at (135, 240)
        XCTAssertGreaterThan(alpha(0, x: 137, y: 242), 245, "square corners: the corner is picture")
        XCTAssertEqual(alpha(0.5, x: 137, y: 242), 0, "round corners: the corner is see-through")
        XCTAssertGreaterThan(alpha(0.5, x: 270, y: 480), 245, "the middle stays")
        XCTAssertEqual(alpha(0.5, x: 100, y: 480), 0, "nothing outside the box")
        XCTAssertFalse(LayerTransform(corners: 0.2).isIdentity, "a video with only its corners rounded is still laid over")
    }

    // MARK: Colour

    func testBrightnessOfTheOverallFilter() {
        func middle(_ brightness: Double) -> Float {
            var look = ColourLook()
            look.brightness = brightness
            let n = ColourLook.cubeSize, k = (n / 2) * (n * n + n + 1) * 4
            return look.cube().withUnsafeBytes { $0.bindMemory(to: Float.self)[k] }
        }
        XCTAssertGreaterThan(middle(0.6), middle(0) + 0.05)
        XCTAssertLessThan(middle(-0.6), middle(0) - 0.05)
    }

    // MARK: Pipeline

    func testPipelineStagesMarksAndOrder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "simbia-pipeline-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func item(_ id: String, _ scene: String?, _ file: String = "a.png") -> Pipeline.Item {
            Pipeline.Item(id: id, scene: scene, label: id, takes: [Pipeline.Take(id: "1", path: file)])
        }
        // posted out of order: shown by scene, start to end; no scene last
        try Pipeline.post(stage: .mood, name: nil, items: [item("c", "S3"), item("x", nil), item("a", "S1"), item("b", "S2–S5"), item("a2", "S1")], root: root, ad: "VD 10")
        var board = Pipeline.load(root: root, ad: "VD 10")
        XCTAssertEqual(board.items(.mood).map(\.id), ["a", "a2", "b", "c", "x"])
        XCTAssertEqual(board.waiting(.mood), 5)
        XCTAssertEqual(Pipeline.ad(forProjectNamed: "VD 10 MICRODRAMA - PAIN"), "vd10")

        for i in board.items(.mood) { try Pipeline.save(Pipeline.Mark(item: i.id, stage: .mood, mark: .good, version: i.version), root: root, ad: "VD 10") }
        board = Pipeline.load(root: root, ad: "VD 10")
        XCTAssertTrue(board.canConfirm(.mood)); XCTAssertFalse(board.done(.mood))
        try Pipeline.confirm(.mood, true, root: root, ad: "VD 10")
        XCTAssertTrue(Pipeline.load(root: root, ad: "VD 10").done(.mood), "all good and confirmed: the tab is green")

        // the same takes posted again: the marks stand; other takes: a new version, the person is asked again
        try Pipeline.post(stage: .mood, name: nil, items: [item("a", "S1")], root: root, ad: "VD 10")
        XCTAssertEqual(Pipeline.load(root: root, ad: "VD 10").waiting(.mood), 0)
        try Pipeline.post(stage: .mood, name: nil, items: [item("a", "S1", "b.png")], root: root, ad: "VD 10")
        board = Pipeline.load(root: root, ad: "VD 10")
        XCTAssertEqual(board.items(.mood).first?.version, 2)
        XCTAssertEqual(board.waiting(.mood), 1)
        XCTAssertFalse(board.done(.mood), "a new version reopens the stage")
    }

    // MARK: Memory

    func testABuildWithOverlayVideosLeavesMemory() throws {
        let shot = try JSONDecoder().decode(Shot.self, from: Data(#"{"id":"v1","start":0,"end":1,"src":"still.png"}"#.utf8))
        weak var kept: RenderContext?
        autoreleasepool {
            let context = RenderContext(project: Project(), projectURL: nil, drawsOverlay: false)
            let range = CMTimeRange(start: .zero, duration: CMTime(seconds: 1, preferredTimescale: 600))
            context.layers = [ShotInstruction(range: range, shot: shot, track: kCMPersistentTrackID_Invalid, orientation: .identity,
                                              context: context, borrowsContext: true)]
            XCTAssertTrue(context.layers[0].context === context)
            kept = context
        }
        XCTAssertNil(kept, "the context and its overlay videos' instructions must not keep each other alive")
    }

    /// Clothes by measures: a brief's words as numbers, read from a partial file, and the first files' outfits still dressed.
    func testWearByMeasures() throws {
        let wear = try JSONDecoder().decode(BlockingScene.Wear.self, from: Data(#"{"top":{"sleeve":0.75,"neck":2},"bottom":{"skirt":true}}"#.utf8))
        XCTAssertEqual(wear.top?.neck, 1)                                   // kept within 0…1
        XCTAssertEqual(wear.bottom?.length, 0.32)                           // a skirt left unmeasured comes to the knee
        XCTAssertNil(wear.shoes)
        XCTAssertEqual(BlockingScene.Wear.reach(sleeve: 1) ?? 0, 0.362, accuracy: 0.001)
        XCTAssertNil(BlockingScene.Wear.reach(sleeve: 0))
        XCTAssertLessThan(BlockingScene.Wear(bottom: .init(length: 1)).hem, 0.06)
        var old = BlockingScene.Object(id: "o", kind: .person, name: "A")
        XCTAssertNil(old.clothes)
        old.outfit = .dress; old.top = "#112233"
        XCTAssertEqual(old.clothes?.bottom?.skirt, true)
        XCTAssertEqual(old.clothes?.bottom?.color, "#112233")
        // a layer from mid-thigh down hangs as its own shape; a short one does not
        XCTAssertTrue(BlockingScene.Wear(layer: .init(length: 0.62)).layerHangs)
        XCTAssertFalse(BlockingScene.Wear(layer: .init(length: 0.2)).layerHangs)
        XCTAssertFalse(BlockingScene.Wear().layerHangs)
        old.wear = BlockingScene.Wear()
        XCTAssertNil(old.clothes)                                           // undressed on purpose
    }

    /// A card's tabs are decided one by one: sheets added to an approved face leave the face's mark standing.
    func testMarksByTab() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "simbia-tabs-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let faces = [Pipeline.Take(id: "f1", path: "/a.jpg"), Pipeline.Take(id: "f2", path: "/b.jpg")]
        try Pipeline.post(stage: .cast, name: nil, items: [Pipeline.Item(id: "her", scene: "S1", label: "Она", takes: faces)], root: root, ad: "t1")
        try Pipeline.save(Pipeline.Mark(item: "her", stage: .cast, mark: .good, take: "f2", version: 1), root: root, ad: "t1")
        // the sheets come as a tab of the same card
        let sheet = Pipeline.Take(id: "s1", path: "/s.jpg", label: "лист", group: "Листы")
        try Pipeline.post(stage: .cast, name: nil, items: [Pipeline.Item(id: "her", scene: "S1", label: "Она", takes: faces + [sheet])], root: root, ad: "t1")
        var board = Pipeline.load(root: root, ad: "t1")
        var her = try XCTUnwrap(board.items(.cast).first)
        XCTAssertEqual(her.tabs, ["", "Листы"])
        XCTAssertEqual(board.mark(her, tab: "")?.take, "f2")                 // the face stays approved
        XCTAssertNil(board.mark(her, tab: "Листы"))
        XCTAssertNil(board.verdict(her))
        XCTAssertEqual(board.waiting(.cast), 1)
        try Pipeline.save(Pipeline.Mark(item: "her", stage: .cast, mark: .fix, take: "s1", version: her.version(of: "Листы"), tab: "Листы"), root: root, ad: "t1")
        board = Pipeline.load(root: root, ad: "t1")
        her = try XCTUnwrap(board.items(.cast).first)
        XCTAssertEqual(board.verdict(her), .fix)
        // a new sheet asks about the sheets again, not about the face
        let again = Pipeline.Take(id: "s2", path: "/s2.jpg", label: "лист", group: "Листы")
        try Pipeline.post(stage: .cast, name: nil, items: [Pipeline.Item(id: "her", scene: "S1", label: "Она", takes: faces + [again])], root: root, ad: "t1")
        board = Pipeline.load(root: root, ad: "t1")
        her = try XCTUnwrap(board.items(.cast).first)
        XCTAssertNil(board.mark(her, tab: "Листы"))
        XCTAssertEqual(board.mark(her, tab: "")?.mark, .good)
    }

    /// A tab with pairs of variants asks for a choice per pair: each is marked on its own, and a pair replaced is asked
    /// about again while the others stand.
    func testFrameFollowsAFace() throws {
        // a face that walks from the left of a 1920×1080 picture to the right in 4 s, with the detector's jitter
        let image = CGSize(width: 1920, height: 1080), canvas = CGSize(width: 1080, height: 1920)
        let samples = (0...40).map { i -> FaceTrack.Sample in
            let t = Double(i) * 0.1, x = 0.3 + 0.4 * t / 4 + (i % 2 == 0 ? 0.002 : -0.002)
            return FaceTrack.Sample(t: 10 + t, rect: CGRect(x: x - 0.05, y: 0.3, width: 0.1, height: 0.18))
        }
        // the box (607.5 px wide of 1920) starts centred on the face
        let ox = 1920 - 1080.0 * 1080 / 1920
        let pan0 = (0.3 * 1920 - 607.5 / 2) / ox * 2 - 1
        let keys = FaceTrack.keys(samples, seedTime: 10, scale: 1, panX: pan0, panY: 0, image: image, canvas: canvas)
        XCTAssertGreaterThanOrEqual(keys.count, 2)
        XCTAssertLessThan(keys.count, 12)                                 // thinned, not a key per sample
        XCTAssertTrue(keys.allSatisfy { $0.linear == true && $0.scale == 1 && $0.panY == 0 })
        XCTAssertEqual(keys.first!.t, 10, accuracy: 0.001)
        XCTAssertEqual(keys.last!.t, 14, accuracy: 0.001)
        // the frame's centre stays on the face all the way (within 2 % of the picture: the steadying rounds the ends)
        var shot = Shot(id: "s", start: 0, end: 4, src: "a.mov")
        shot.inPoint = 10; shot.keys = keys
        for i in stride(from: 0, through: 40, by: 5) {
            let f = shot.framing(at: Double(i) * 0.1)
            let centre = (ox * (1 + f.panX) / 2 + 607.5 / 2) / 1920
            XCTAssertEqual(centre, 0.3 + 0.4 * Double(i) / 40, accuracy: 0.02)
        }
        // a face at the picture's edge: the box stops at the edge
        let edge = FaceTrack.keys([FaceTrack.Sample(t: 0, rect: CGRect(x: 0.5, y: 0.3, width: 0.1, height: 0.2)),
                                   FaceTrack.Sample(t: 1, rect: CGRect(x: 0.93, y: 0.3, width: 0.1, height: 0.2))],
                                  seedTime: 0, scale: 1, panX: 0, panY: 0, image: image, canvas: canvas, smooth: 0)
        XCTAssertEqual(edge.last!.panX, 1, accuracy: 0.0001)
    }

    func testScriptSummaryIsKeptBesideItsScenes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "simbia-summary-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let scene = Pipeline.Item(id: "c1", scene: "C1", label: "C1 · 13 с", takes: [])
        try Pipeline.post(stage: .script, name: nil, items: [scene], root: root, ad: "VD 9")
        try Pipeline.post(stage: .script, name: nil, summary: "Она едет. Её догоняют.", items: [], root: root, ad: "VD 9")
        try Pipeline.post(stage: .script, name: "v2", items: [], root: root, ad: "VD 9")
        let file = Pipeline.load(root: root, ad: "vd9").stages[.script]
        XCTAssertEqual(file?.summary, "Она едет. Её догоняют.")
        XCTAssertEqual(file?.items.map(\.id), ["c1"])
    }

    func testLookByName() throws {
        let project = try JSONDecoder().decode(Project.self, from: Data(#"{"look": "film"}"#.utf8))
        XCTAssertEqual(project.look, .film)
        XCTAssertEqual(project.look?.soften, 1.1)
        let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(back.look, .film)
        XCTAssertThrowsError(try JSONDecoder().decode(Project.self, from: Data(#"{"look": "noir"}"#.utf8)))
        XCTAssertEqual(try JSONDecoder().decode(ColourLook.self, from: Data(#"{"grain": 0.5}"#.utf8)).soften, 0)
    }

    /// A filter over a stretch carries what the overall filter has; an overall preset lands on its own sliders and its look.
    func testFilterOverAStretchHasTheOverallSettings() throws {
        let json = #"{"filters": [{"id": "f1", "start": 1, "duration": 2, "look": {"on": true, "brightness": 0, "contrast": 0, "saturation": 1, "warmth": 0, "split": 0, "fade": 0, "vignette": 0, "grain": 0.4, "motionBlur": 0.5, "cutBlur": false}}, {"id": "f2", "start": 4, "duration": 1}]}"#
        let project = try JSONDecoder().decode(Project.self, from: Data(json.utf8))
        XCTAssertEqual(project.filters[0].look?.grain, 0.4)
        XCTAssertNil(project.filters[1].look)
        XCTAssertTrue(project.wantsPreviousFrame)
        let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
        XCTAssertEqual(back.filters, project.filters)
        XCTAssertFalse(String(data: try JSONEncoder().encode(project.filters[1]), encoding: .utf8)!.contains("look"))
        // the filter's own motion blur, unless the overall filter has one
        XCTAssertEqual(Colour.motion(grade: nil, filters: [project.filters[0]], look: nil)?.shutter, 0.5)
        var overall = ColourLook(); overall.motionBlur = 0.25
        XCTAssertEqual(Colour.motion(grade: nil, filters: [project.filters[0]], look: overall)?.shutter, 0.25)
        XCTAssertNil(Colour.motion(grade: nil, filters: [project.filters[1]], look: nil))
        var clip = project.filters[1]
        clip.take(.film)
        XCTAssertEqual(clip.grade.exposure, 0.035); XCTAssertEqual(clip.grade.saturation, 1.11)
        XCTAssertEqual(clip.look?.soften, 1.1); XCTAssertEqual(clip.look?.contrast, -0.2); XCTAssertEqual(clip.look?.saturation, 1)
        clip.take(.neutral)
        XCTAssertNil(clip.look)
        // the picture changes under the filter's look
        let size = CGSize(width: 108, height: 192)
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.4, blue: 0.3)).cropped(to: CGRect(origin: .zero, size: size))
        var faded = FilterClip(id: "f", start: 0, duration: 1); var l = ColourLook.neutral; l.fade = 1; faded.look = l
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        func red(_ image: CIImage) -> UInt8 {
            var px = [UInt8](repeating: 0, count: 4)
            context.render(image, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 50, y: 90, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            return px[0]
        }
        let plain = red(Colour.apply(grey, grade: nil, filters: [FilterClip(id: "n", start: 0, duration: 1)], look: nil, size: size, frame: 0, cube: { $0.cube() }))
        let lifted = red(Colour.apply(grey, grade: nil, filters: [faded], look: nil, size: size, frame: 0, cube: { $0.cube() }))
        XCTAssertEqual(Int(plain), 128, accuracy: 2)
        XCTAssertGreaterThan(Int(lifted), Int(plain) + 5)
        // a shot's own colour carries the same
        var own = Grade(); own.take(.film)
        XCTAssertEqual(own.exposure, 0.035); XCTAssertEqual(own.look?.grain, 0.13); XCTAssertFalse(own.untouched)
        XCTAssertEqual(try JSONDecoder().decode(Grade.self, from: JSONEncoder().encode(own)), own)
        XCTAssertFalse(String(data: try JSONEncoder().encode(Grade()), encoding: .utf8)!.contains("look"))
        var shotGrade = Grade(); shotGrade.look = l
        XCTAssertEqual(red(Colour.apply(grey, grade: shotGrade, filters: [], look: nil, size: size, frame: 0, cube: { $0.cube() })), lifted)
        var moving = Grade(); var m = ColourLook.neutral; m.motionBlur = 0.75; moving.look = m
        XCTAssertEqual(Colour.motion(grade: moving, filters: [], look: nil)?.shutter, 0.75)
        let shots = try JSONDecoder().decode(Project.self, from: Data(#"{"shots": [{"id": "a", "src": "a.mp4", "start": 0, "end": 1, "grade": {"look": {"motionBlur": 0.5}}}]}"#.utf8))
        XCTAssertTrue(shots.wantsPreviousFrame)
    }

    /// «Перенос по запятой»: a caption too long for one line breaks after its comma; one that fits stays whole.
    func testTwoLineStyleBreaksAtAComma() throws {
        let style = try XCTUnwrap(CaptionStyle(id: "s7"))
        let long = try chunk(["Too", "dark,", "too", "loud,", "like", "I", "was", "trying", "so", "hard."])
        let short = try chunk(["Oh", "my", "goodness,", "hi!"])
        let widest = try chunk(["If", "your", "husband", "is", "going", "to", "notice", "somebody's", "smile,", "you", "make", "it", "yours."])
        var options = CaptionOptions(uppercase: true)
        options.fixedSize = CaptionPainter.uniformSize([long, short, widest], style: style, options: options)
        func lines(_ l: CaptionPainter.Layout) -> [[String]] {
            var out: [(Double, [String])] = []
            for w in l.words {
                if let i = out.firstIndex(where: { abs($0.0 - w.baseline) < 0.5 }) { out[i].1.append(w.text) } else { out.append((w.baseline, [w.text])) }
            }
            return out.sorted { $0.0 < $1.0 }.map(\.1)
        }
        let greedy = lines(CaptionPainter.layout(long, style: style, options: options))
        XCTAssertEqual(greedy.count, 2, "\(greedy)")
        XCTAssertNotEqual(greedy[0].last?.last, ",", "\(greedy)")
        options.commaBreaks = true
        let broken = lines(CaptionPainter.layout(long, style: style, options: options))
        XCTAssertEqual(broken.count, 2, "\(broken)")
        XCTAssertEqual(broken[0].last?.last, ",", "\(broken)")
        XCTAssertGreaterThan(broken[0].count, 2, "\(broken)")                       // the last comma that fits, not the first
        XCTAssertEqual(lines(CaptionPainter.layout(short, style: style, options: options)).count, 1)
        // written only when set
        var track = CaptionTrack()
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(track), as: UTF8.self).contains("commaBreaks"))
        track.commaBreaks = true
        XCTAssertTrue(try JSONDecoder().decode(CaptionTrack.self, from: JSONEncoder().encode(track)).commaBreaks)
    }

    func testAdOfAProjectNamedWithARange() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "simbia-ad-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for ad in ["vd1", "vd5", "vd5-8firming", "vd5-8firming-afterweightloss", "vd10"] {
            let stages = Pipeline.folder(root: root, ad: ad).appending(path: "stages")
            if ad != "vd5-8firming-afterweightloss" { try FileManager.default.createDirectory(at: stages, withIntermediateDirectories: true) }
            else { try FileManager.default.createDirectory(at: stages.deletingLastPathComponent(), withIntermediateDirectories: true) }
        }
        XCTAssertEqual(Pipeline.ad(forProjectNamed: "VD 5-8 FIRMING - AFTER WEIGHT LOSS"), "vd5-8")
        XCTAssertEqual(Pipeline.ad(forProjectNamed: "VD 5-8 FIRMING - AFTER WEIGHT LOSS", root: root), "vd5-8firming")
        XCTAssertEqual(Pipeline.ad(forProjectNamed: "VD 10 MICRODRAMA - PAIN · FINAL 1080", root: root), "vd10")
        XCTAssertEqual(Pipeline.ad(forProjectNamed: "VD 12 MICRODRAMA - PAIN", root: root), "vd12")
        XCTAssertEqual(Pipeline.ad(forProjectNamed: "VD 5 LIPSTICK - HOOK", root: root), "vd5")
        XCTAssertEqual(Pipeline.known("VD 5-8 FIRMING - AFTER WEIGHT LOSS", root: root), "vd5-8firming")
        XCTAssertEqual(Pipeline.known("VD 5-8 FIRMING", root: root), "vd5-8firming")
        XCTAssertEqual(Pipeline.known("VD 20", root: root), "vd20")
    }

    func testChoicesOnATab() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "simbia-sets-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func take(_ id: String, _ label: String) -> Pipeline.Take { Pipeline.Take(id: id, path: "/\(id).jpg", label: label, group: "Одежда") }
        let face = Pipeline.Take(id: "f1", path: "/f.jpg")
        let park = [take("p1", "парковка, шарф · 1 ★"), take("p2", "парковка, шарф · 2")], home = [take("h1", "дом · 1"), take("h2", "дом · 2 ★")]
        try Pipeline.post(stage: .cast, name: nil, items: [Pipeline.Item(id: "d", scene: "S1", label: "Дениз", takes: [face] + park + home)], root: root, ad: "t2")
        var board = Pipeline.load(root: root, ad: "t2")
        var d = try XCTUnwrap(board.items(.cast).first)
        XCTAssertEqual(d.sets(of: "Одежда"), ["парковка, шарф", "дом"])
        XCTAssertEqual(d.sets(of: ""), [""])
        XCTAssertEqual(Pipeline.Take(id: "x", path: "", label: "после v1 · 2").choice, "после v1")
        XCTAssertEqual(Pipeline.Take(id: "x", path: "", label: "обратный план (B)").choice, "обратный план (B)")
        XCTAssertEqual(board.marks(d).count, 3)
        try Pipeline.save(Pipeline.Mark(item: "d", stage: .cast, mark: .good, take: "p2", version: 1, tab: "Одежда", set: "парковка, шарф"), root: root, ad: "t2")
        try Pipeline.save(Pipeline.Mark(item: "d", stage: .cast, mark: .fix, note: "темнее", take: "h1", version: 1, tab: "Одежда", set: "дом"), root: root, ad: "t2")
        board = Pipeline.load(root: root, ad: "t2")
        XCTAssertEqual(board.mark(d, tab: "Одежда", set: "парковка, шарф")?.take, "p2")
        XCTAssertEqual(board.verdict(d, tab: "Одежда"), .fix)
        XCTAssertNil(board.verdict(d))                                       // the face still waits
        // the home pair comes anew: only it is asked about again
        let home2 = [take("h3", "дом · 1"), take("h4", "дом · 2")]
        try Pipeline.post(stage: .cast, name: nil, items: [Pipeline.Item(id: "d", scene: "S1", label: "Дениз", takes: [face] + park + home2)], root: root, ad: "t2")
        board = Pipeline.load(root: root, ad: "t2")
        d = try XCTUnwrap(board.items(.cast).first)
        XCTAssertNil(board.mark(d, tab: "Одежда", set: "дом"))
        XCTAssertEqual(board.mark(d, tab: "Одежда", set: "парковка, шарф")?.mark, .good)
        // takes that are not variants of each other: the tab is decided as a whole, as before
        let sides = [take("s1", "обратный план (B)"), take("s2", "боковой справа (S)")]
        XCTAssertEqual(Pipeline.Item(id: "l", label: "L", takes: sides).sets(of: "Одежда"), [""])
    }

    /// The music's mini tracks: a clip's level is its own times its track's, a muted track (or one beside a solo) is
    /// silent, the voice is left alone; a plain project is written as before; a tempo set by hand holds the bars.
    func testMusicMiniTracks() throws {
        var p = Project()
        p.duration = 30
        var loop = AudioClip(id: "a1", role: .music, src: "loop.wav", start: 3, duration: 6, gain: 0.5)
        loop.lane = 1
        let voice = AudioClip(id: "v1", role: .voice, src: "vo.wav", gain: 1)
        let bed = AudioClip(id: "a0", role: .music, src: "bed.wav", gain: 0.2)
        p.audio = [voice, bed, loop]
        XCTAssertEqual(p.mixedAudio, p.audio)                                  // no mini tracks: as it was
        XCTAssertEqual(p.laneCount, 2)
        p.lanes = [SoundLane(), SoundLane(name: "Piano", gain: 0.5)]
        XCTAssertEqual(p.mixedAudio.map(\.gain), [1, 0.2, 0.25])
        p.lanes?[1].mute = true
        XCTAssertEqual(p.mixedAudio.map(\.gain), [1, 0.2, 0])
        p.lanes?[1].mute = false; p.lanes?[1].solo = true
        XCTAssertEqual(p.mixedAudio.map(\.gain), [1, 0, 0.25])                 // the voice is no part of it

        let back = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.lanes, p.lanes)
        XCTAssertEqual(back.audio.map(\.lane), [0, 0, 1])
        let plain = String(data: try JSONEncoder().encode(Project()), encoding: .utf8)!
        XCTAssertFalse(plain.contains("lanes"))
        XCTAssertFalse(String(data: try JSONEncoder().encode(bed), encoding: .utf8)!.contains("lane"))

        // 80 BPM by hand, a bar starting at 1 s: beats 0.75 s apart, bars 3 s
        p.grid = BeatGrid(bpm: 80, offset: 1, fixed: true)
        let spans = p.gridSpans { _ in Tempo.Found(bpm: 120, downbeat: 0) }
        XCTAssertEqual(spans.count, 1)
        XCTAssertEqual(spans.first?.grid.bpm, 80)
        let grid = try XCTUnwrap(p.grid)
        XCTAssertEqual(grid.snap(10.2, step: 1), 10.0, accuracy: 1e-9)
        XCTAssertEqual(grid.snap(11.6, step: 4), 13.0, accuracy: 1e-9)
        XCTAssertEqual(grid.snap(10.5, step: 0.5), 10.375, accuracy: 1e-9)
        XCTAssertTrue(String(data: try JSONEncoder().encode(grid), encoding: .utf8)!.contains("fixed"))
        XCTAssertFalse(String(data: try JSONEncoder().encode(BeatGrid(bpm: 80)), encoding: .utf8)!.contains("fixed"))
    }
}
