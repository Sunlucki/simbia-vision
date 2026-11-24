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
}
