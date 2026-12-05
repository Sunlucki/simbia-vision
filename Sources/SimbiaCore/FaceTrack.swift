import AVFoundation
import CoreImage
import Foundation
import Vision

/// A face followed through a shot's footage (Apple's Vision), and the crop keys that keep the frame on it.
///
/// Rectangles are in the picture as the edit frames it — turned by the shot's `rotation` — normalised 0…1 with the
/// origin at the top left.
public enum FaceTrack {
    /// Where the face is at a moment of the footage.
    public struct Sample: Equatable, Sendable {
        public var t: Double
        public var rect: CGRect
        /// Found by the face detector at this moment; false = carried by the object tracker (the head turned away).
        public var seen: Bool
        public init(t: Double, rect: CGRect, seen: Bool = true) { self.t = t; self.rect = rect; self.seen = seen }
    }

    /// The faces in a picture, the largest first.
    public static func faces(in image: CGImage) -> [CGRect] {
        let request = VNDetectFaceRectanglesRequest()
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil else { return [] }
        return (request.results ?? []).map { top($0.boundingBox) }.sorted { $0.width * $0.height > $1.width * $1.height }
    }

    /// Vision's rectangle (origin at the bottom left) the other way up, and back.
    private static func top(_ r: CGRect) -> CGRect { CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height) }

    private static let ci = CIContext(options: [.workingColorSpace: NSNull()])

    /// The footage's frame as the edit frames it: upright and turned by `rotation`.
    private static func turned(_ still: CGImage, _ degrees: Double, _ aspect: Double) -> CGImage {
        guard abs(degrees) > 0.001 else { return still }
        let out = Rotation.apply(CIImage(cgImage: still), degrees: degrees, aspect: aspect)
        return ci.createCGImage(out, from: out.extent.integral) ?? still
    }

    /// A picture as 24 × 24 greys: two of them far apart are two different scenes.
    private static func thumb(_ image: CGImage) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: 24 * 24)
        px.withUnsafeMutableBytes { raw in
            guard let c = CGContext(data: raw.baseAddress, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 24,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            c.interpolationQuality = .low
            c.draw(image, in: CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        return px
    }

    /// How far apart two such pictures are, 0…1 (the mean difference of their greys).
    static func apart(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count) / 255
    }

    /// Above this two neighbouring samples are a cut in the footage (a pan or a walk stays well under it).
    static let cut = 0.11

    /// The face `seed` (as it is at `seedTime`) through the footage from `from` to `to` (s of the file), a sample
    /// every `step` s. Each frame the detector's faces are matched to the one before (nearest, of a like size);
    /// where the detector loses it — a head turned away, a hand over it — Vision's object tracker carries the
    /// rectangle on until the face is found again. A cut inside the footage ends the following on that side (the
    /// frame holds there): past it is another scene, and the nearest face would be someone else. `progress` 0…1 as it goes; nil when cancelled or unreadable.
    public static func follow(url: URL, seed: CGRect, seedTime: Double, from: Double, to: Double, step: Double = 0.1,
                              rotation: Double = 0, aspect: Double = 9.0 / 16.0,
                              progress: (@Sendable (Double) -> Void)? = nil) async -> [Sample]? {
        guard to > from, seed.width > 0, seed.height > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: step / 3, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: step / 3, preferredTimescale: 600)
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        // the moments: the seed's own, and every `step` from it both ways to the ends of the footage used
        let at = min(to, max(from, seedTime))
        var forward: [Double] = [], back: [Double] = []
        var t = at + step
        while t < to - step / 4 { forward.append(t); t += step }
        if to - at > step / 4 { forward.append(to) }
        t = at - step
        while t > from + step / 4 { back.append(t); t -= step }
        if at - from > step / 4 { back.append(from) }
        let total = Double(forward.count + back.count + 1)
        var done = 0.0

        func picture(_ time: Double) async -> CGImage? {
            guard let still = try? await generator.image(at: CMTime(seconds: max(0, time), preferredTimescale: 600)).image else { return nil }
            return turned(still, rotation, aspect)
        }

        func run(_ times: [Double], from start: CGRect) async -> [Sample]? {
            var out: [Sample] = []
            var last = start, missed = 0
            var before: [UInt8]?
            let sequence = VNSequenceRequestHandler()
            var tracker: VNTrackObjectRequest?
            for time in times {
                if Task.isCancelled { return nil }
                done += 1; progress?(done / total)
                guard let image = await picture(time) else { missed += 1; continue }
                let grey = thumb(image)
                if let before, apart(before, grey) > cut { break }
                before = grey
                // the tracker sees every frame, so it is where the face is when the detector is not
                var carried: CGRect?
                if let request = tracker {
                    if (try? sequence.perform([request], on: image)) != nil,
                       let seen = request.results?.first as? VNDetectedObjectObservation, seen.confidence > 0.35 {
                        request.inputObservation = seen
                        carried = top(seen.boundingBox)
                    } else { tracker = nil }
                }
                let reach = (1.1 + 0.7 * Double(missed)) * max(last.width, last.height)        // the longer lost, the wider the look
                let near = faces(in: image).filter { f in
                    let size = (f.width * f.height) / max(last.width * last.height, 1e-9)
                    return hypot(f.midX - last.midX, f.midY - last.midY) < reach && size > 0.3 && size < 3.3
                }.min { hypot($0.midX - last.midX, $0.midY - last.midY) < hypot($1.midX - last.midX, $1.midY - last.midY) }
                if let near {
                    out.append(Sample(t: time, rect: near))
                    last = near; missed = 0
                    let box = VNDetectedObjectObservation(boundingBox: top(near))
                    if let tracker { tracker.inputObservation = box } else {
                        let request = VNTrackObjectRequest(detectedObjectObservation: box)
                        request.trackingLevel = .accurate
                        _ = try? sequence.perform([request], on: image)
                        tracker = request
                    }
                } else if let carried, missed < Int(2.5 / step) {
                    // the tracker's box drifts in size: the face's own size stays, its place moves
                    let r = CGRect(x: carried.midX - last.width / 2, y: carried.midY - last.height / 2, width: last.width, height: last.height)
                    out.append(Sample(t: time, rect: r, seen: false))
                    last = r; missed += 1
                } else { missed += 1 }
            }
            if let tracker { tracker.isLastFrame = true }
            return out
        }

        guard let first = await picture(at) else { return nil }
        // the seed as the detector sees it on its own frame (a click a little off still starts on the face)
        let start = faces(in: first).min { hypot($0.midX - seed.midX, $0.midY - seed.midY) < hypot($1.midX - seed.midX, $1.midY - seed.midY) }
            .flatMap { hypot($0.midX - seed.midX, $0.midY - seed.midY) < max(seed.width, seed.height) ? $0 : nil } ?? seed
        done = 1; progress?(1 / total)
        guard let after = await run([at] + forward, from: start), let before = await run([at] + back, from: start) else { return nil }
        var samples = before.dropFirst().reversed() + [Sample(t: at, rect: start)] + after.dropFirst()
        samples.sort { $0.t < $1.t }
        return Array(samples)
    }

    /// The crop keys that follow the face: the frame keeps its size (`scale`) and the face stays where it is in the
    /// frame at `seedTime` (`panX` / `panY` there, as the renderer reads them — before a mirrored shot's flip). The
    /// path is steadied (a camera operator's hand, not the detector's jitter) and thinned to the keys a straight
    /// run between them needs; every key is `linear`, so the frame doesn't stop at each. `image` is the turned
    /// picture's size in px.
    public static func keys(_ samples: [Sample], seedTime: Double, scale: Double, panX: Double, panY: Double,
                            image: CGSize, canvas: CGSize, smooth: Double = 0.35) -> [CropKey] {
        guard samples.count > 1, image.width > 0, image.height > 0 else { return [] }
        let k = max(canvas.width / image.width, canvas.height / image.height) * max(1, scale)
        let w = canvas.width / k, h = canvas.height / k
        let ox = image.width - w, oy = image.height - h
        // the face's centre in px, steadied: a Gaussian over time (σ = `smooth` s), so uneven samples weigh right
        let raw = samples.map { CGPoint(x: $0.rect.midX * image.width, y: $0.rect.midY * image.height) }
        // (past either end the path is carried on mirrored through its end point, so a steady walk is not held back there)
        let t0 = samples[0].t, t1 = samples[samples.count - 1].t, p0 = raw[0], p1 = raw[raw.count - 1]
        let steady: [CGPoint] = samples.indices.map { i in
            guard smooth > 0.001 else { return raw[i] }
            var sx = 0.0, sy = 0.0, sw = 0.0
            func add(_ t: Double, _ x: Double, _ y: Double) {
                let d = (t - samples[i].t) / smooth
                guard abs(d) < 3 else { return }
                let g = exp(-d * d / 2)
                sx += x * g; sy += y * g; sw += g
            }
            for j in samples.indices {
                add(samples[j].t, raw[j].x, raw[j].y)
                if j > 0 { add(2 * t0 - samples[j].t, 2 * p0.x - raw[j].x, 2 * p0.y - raw[j].y) }
                if j < samples.count - 1 { add(2 * t1 - samples[j].t, 2 * p1.x - raw[j].x, 2 * p1.y - raw[j].y) }
            }
            return CGPoint(x: sx / sw, y: sy / sw)
        }
        // where the face sits in the frame at the seed: kept through the shot
        let seed = samples.indices.min { abs(samples[$0].t - seedTime) < abs(samples[$1].t - seedTime) } ?? 0
        var dx = ox * (1 + panX) / 2 + w / 2 - steady[seed].x, dy = oy * (1 + panY) / 2 + h / 2 - steady[seed].y
        // the face outside the box there: the box goes to it — the face in the middle, a little above the centre
        if abs(dx) > w / 2 || abs(dy) > h / 2 { dx = 0; dy = h * 0.12 }
        let corner = steady.map { c in
            CGPoint(x: min(max(0, c.x + dx - w / 2), max(0, ox)), y: min(max(0, c.y + dy - h / 2), max(0, oy)))
        }
        // thinned (Ramer–Douglas–Peucker over time): a key where a straight run would be off by more than 0.4 % of the frame
        var keep = Set([0, samples.count - 1])
        let tolerance = 0.004 * w
        func thin(_ a: Int, _ b: Int) {
            guard b > a + 1 else { return }
            var worst = 0.0, at = a
            for i in (a + 1)..<b {
                let u = (samples[i].t - samples[a].t) / max(samples[b].t - samples[a].t, 1e-9)
                let off = hypot(corner[a].x + (corner[b].x - corner[a].x) * u - corner[i].x, corner[a].y + (corner[b].y - corner[a].y) * u - corner[i].y)
                if off > worst { worst = off; at = i }
            }
            if worst > tolerance { keep.insert(at); thin(a, at); thin(at, b) }
        }
        thin(0, samples.count - 1)
        func round4(_ v: Double) -> Double { (v * 10_000).rounded() / 10_000 }
        return keep.sorted().map { i in
            var key = CropKey(t: (samples[i].t * 1000).rounded() / 1000, scale: scale,
                              panX: round4(ox > 0.5 ? corner[i].x / ox * 2 - 1 : 0), panY: round4(oy > 0.5 ? corner[i].y / oy * 2 - 1 : 0))
            key.linear = true
            return key
        }
    }
}
