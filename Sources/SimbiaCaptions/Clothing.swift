import AppKit
import SimbiaCore

/// Clothes for the low-poly people, painted on the figure's own picture: the triangles of the body that an outfit covers
/// (found by the bone each corner follows — torso, upper arm, thigh…) are filled with the cloth's colour where they lie on
/// the picture. Close-fitting by nature, but a top, trousers, a dress and shoes read as what they are.
@MainActor
enum Clothing {
    private static var made: [String: NSImage] = [:]

    private enum Part { case top, bottom, shoes }

    /// How far inside a piece of clothing a corner of the body is: positive under the cloth, negative outside, zero on its
    /// edge — so an edge (a hem, a cuff, a waist, a collar) is a straight line at one height, not the zigzag of the mesh's
    /// triangles. `x`, `y`: where the corner is on the model at rest, as shares of the model's height (the same lines
    /// hold for both models); the bone tells an arm from the body from a leg.
    private static func depth(_ kind: Part, _ bone: String, x: Float, y: Float, outfit: BlockingScene.Outfit, collar: Float, skirt: Bool) -> Float {
        let b = bone.lowercased()
        let arm = b.hasPrefix("upperarm") || b.hasPrefix("lowerarm") || b.hasPrefix("hand") || b.contains("index") || b.contains("middle")
            || b.contains("pinky") || b.contains("ring") || b.contains("thumb")
        let leg = b.hasPrefix("thigh") || b.hasPrefix("calf") || b.hasPrefix("foot") || b.hasPrefix("ball")
        let waist: Float = 0.60
        switch kind {
        case .top:
            if arm { return (outfit == .shirt ? 0.362 : 0.165) - abs(x) }                 // to the wrist, or half way down the upper arm
            // a dress: under its skirt only the hips are painted; without the skirt (seated) the cloth lies on the thighs
            if outfit == .dress { return leg ? y - (skirt ? 0.50 : 0.345) : collar - y }
            return leg ? -1 : min(y - waist, collar - y)
        case .bottom:
            if arm || outfit == .dress { return -1 }
            if leg { return y - (outfit == .shorts ? 0.40 : 0.048) }
            return waist - y
        case .shoes:
            return leg ? 0.052 - y : -1
        }
    }

    /// The part of a triangle (on the picture) where `depth` is not negative: the triangle cut along the cloth's edge.
    private static func covered(_ p: [CGPoint], _ d: [Float]) -> [CGPoint] {
        var out: [CGPoint] = []
        for i in 0..<3 {
            let k = (i + 1) % 3
            if d[i] >= 0 { out.append(p[i]) }
            if (d[i] >= 0) != (d[k] >= 0) {
                let t = CGFloat(d[i] / (d[i] - d[k]))
                out.append(CGPoint(x: p[i].x + (p[k].x - p[i].x) * t, y: p[i].y + (p[k].y - p[i].y) * t))
            }
        }
        return out
    }

    /// The body's picture with the outfit on it. `base`: the skin's picture, or nil for a plain mannequin. `height`: the
    /// model's own height, metres. Kept per look.
    static func picture(key: String, base: NSImage?, surface: GLTF.Surface, height: Float, outfit: BlockingScene.Outfit, top: NSColor, bottom: NSColor,
                        collar: Float, skirt: Bool) -> NSImage? {
        if let known = made[key] { return known }
        let side = 1024
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let whole = CGRect(x: 0, y: 0, width: side, height: side)
        if let cg = base?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            ctx.draw(cg, in: whole)
        } else {
            ctx.setFillColor(NSColor(white: 0.78, alpha: 1).cgColor); ctx.fill(whole)
        }
        let shoes = outfit == .shorts ? NSColor(white: 0.93, alpha: 1) : NSColor(white: 0.13, alpha: 1)
        // each kind of cloth in one go: the parts of the body's triangles it covers, on the picture (u right, v down), filled
        // and edged so no skin shows between them
        for (kind, colour) in [(Part.shoes, shoes), (.bottom, bottom), (.top, top)] {
            let count = surface.positions.count / 3
            let depths: [Float] = (0..<count).map { v in
                depth(kind, surface.bones[v], x: surface.positions[v * 3] / height, y: surface.positions[v * 3 + 1] / height, outfit: outfit,
                      collar: collar, skirt: skirt)
            }
            let path = CGMutablePath()
            for t in stride(from: 0, to: surface.indices.count - 2, by: 3) {
                let corners = [Int(surface.indices[t]), Int(surface.indices[t + 1]), Int(surface.indices[t + 2])]
                let d = corners.map { depths[$0] }
                guard d.contains(where: { $0 >= 0 }) else { continue }
                let on = corners.map { CGPoint(x: CGFloat(surface.uvs[$0 * 2]) * CGFloat(side), y: (1 - CGFloat(surface.uvs[$0 * 2 + 1])) * CGFloat(side)) }
                let shape = covered(on, d)
                guard shape.count >= 3 else { continue }
                path.addLines(between: shape); path.closeSubpath()
            }
            guard !path.isEmpty else { continue }
            ctx.addPath(path); ctx.setFillColor(colour.cgColor); ctx.fillPath()
            ctx.addPath(path); ctx.setStrokeColor(colour.cgColor); ctx.setLineWidth(2.5); ctx.setLineJoin(.round); ctx.strokePath()
        }
        guard let out = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: out, size: NSSize(width: side, height: side))
        if made.count > 60 { made.removeAll() }
        made[key] = image
        return image
    }
}
