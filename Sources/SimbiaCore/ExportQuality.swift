import AVFoundation
import ImageIO
import Foundation

/// The sizes a project can go out at, and what its footage actually is — the export window's two halves.
public enum ExportQuality {

    /// A size by its short side (the width of a vertical video), the long side from the canvas's proportions.
    public struct Preset: Hashable, Identifiable, Sendable {
        public let name: String
        public let shortSide: Int
        /// A sensible H.264 rate for this size, Mbit/s.
        public let mbps: Double
        public var id: Int { shortSide }
    }

    public static let presets: [Preset] = [
        Preset(name: "480p", shortSide: 480, mbps: 3),
        Preset(name: "720p", shortSide: 720, mbps: 6),
        Preset(name: "1080p", shortSide: 1080, mbps: 10),
        Preset(name: "2K", shortSide: 1440, mbps: 18),
        Preset(name: "4K", shortSide: 2160, mbps: 35),
    ]

    /// The picture size for a short side, with the canvas's proportions and even sides.
    public static func size(shortSide: Int, canvas: Canvas) -> CGSize {
        let w = Double(max(1, canvas.width)), h = Double(max(1, canvas.height))
        let short = Double(shortSide)
        let raw = w <= h ? CGSize(width: short, height: short * h / w) : CGSize(width: short * w / h, height: short)
        return Exporter.even(raw)
    }

    /// One file on the picture track as it was filmed.
    public struct Source: Hashable, Sendable {
        public var width: Int
        public var height: Int
        public var fps: Double
        /// bit/s; 0 = a still or unknown.
        public var bitrate: Double
        public var still: Bool
    }

    /// The footage under the shots (and layers), each file once, in timeline order; files that will not open are left out.
    public static func sources(of project: Project, projectURL: URL?) async -> [(name: String, source: Source)] {
        var seen = Set<String>(), out: [(String, Source)] = []
        let srcs = project.shots.sorted { $0.start < $1.start }.map(\.src) + project.layers.sorted { $0.start < $1.start }.map(\.src)
        for src in srcs where seen.insert(src).inserted {
            let url = Project.resolve(src, relativeTo: projectURL)
            if let s = await probe(url) { out.append((url.lastPathComponent, s)) }
        }
        return out
    }

    public static func probe(_ url: URL) async -> Source? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        if ["png", "jpg", "jpeg", "heic", "webp", "tif", "tiff", "gif"].contains(url.pathExtension.lowercased()) {
            guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
            return Source(width: w, height: h, fps: 0, bitrate: 0, still: true)
        }
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let (size, transform, fps, rate) = try? await track.load(.naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate)
        else { return nil }
        let turned = size.applying(transform)
        return Source(width: Int(abs(turned.width).rounded()), height: Int(abs(turned.height).rounded()),
                      fps: Double(fps), bitrate: Double(rate), still: false)
    }
}
