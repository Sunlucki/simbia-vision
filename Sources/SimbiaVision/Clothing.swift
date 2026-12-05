import AppKit
import SceneKit
import SimbiaCore

/// Clothes for the low-poly people, painted on the figure's own picture: the triangles of the body that a piece covers
/// (found by the bone each corner follows — torso, arm, leg — and where the corner is on the model at rest) are filled
/// with the cloth's colour where they lie on the picture. Each piece is cut by its measures (`BlockingScene.Wear`): how
/// long the sleeve, how deep the neck, where the hem. Close-fitting by nature; a skirt alone is a shape of its own.
@MainActor
enum Clothing {
    private static var made: [String: NSImage] = [:]

    private enum Limb { case arm, leg, head, body }

    private static func limb(_ bone: String) -> Limb {
        let b = bone.lowercased()
        if b.hasPrefix("upperarm") || b.hasPrefix("lowerarm") || b.hasPrefix("hand") || b.contains("index") || b.contains("middle")
            || b.contains("pinky") || b.contains("ring") || b.contains("thumb") { return .arm }
        if b.hasPrefix("thigh") || b.hasPrefix("calf") || b.hasPrefix("foot") || b.hasPrefix("ball") { return .leg }
        return b.hasPrefix("head") ? .head : .body
    }

    /// How far inside a piece a corner of the body is: positive under the cloth, negative outside, zero on its edge — so
    /// an edge (a hem, a cuff, a waist, a neckline) is a clean line, not the zigzag of the mesh's triangles. `x`, `y`,
    /// `z`: where the corner is on the model at rest, as shares of its height (x to the side, y up, z to the front).
    private typealias Depth = (Limb, Float, Float, Float) -> Float

    /// The pieces from the skin out, each with its colour. `collar`: the height of the base of the neck. `cone`: a skirt
    /// and a long layer hang as shapes of their own (someone upright), so under them only the hips, and the layer down
    /// to the belt, are painted.
    private static func pieces(_ wear: BlockingScene.Wear, collar: Float, cone: Bool) -> [(NSColor, Depth)] {
        var out: [(NSColor, Depth)] = []
        // the front of the body is all that lies before this (the neck stands a little behind the chest)
        let front: Float = -0.025
        func shoes(_ s: BlockingScene.Wear.Shoes) -> (NSColor, Depth) {
            let top = Float(wear.shoeTop)
            return (BlockingController.colour(s.color), { limb, _, y, _ in limb == .leg ? top - y : -1 })
        }
        if let s = wear.shoes, s.height <= 0.3 { out.append(shoes(s)) }
        if let b = wear.bottom {
            let waist = Float(wear.waist), hem = Float(wear.hem)
            let low = b.skirt && cone ? max(hem, Float(BlockingScene.Wear.Body.fork) + 0.03) : hem
            let skirt = b.skirt
            out.append((BlockingController.colour(b.color), { limb, _, y, _ in
                switch limb {
                case .arm, .head: return -1
                case .leg: return min(y - low, waist - y)
                case .body: return skirt ? min(y - low, waist - y) : waist - y
                }
            }))
        }
        if let s = wear.shoes, s.height > 0.3 { out.append(shoes(s)) }            // boots go over the trousers
        if let t = wear.top {
            let edge = Float(wear.topEdge), reach = BlockingScene.Wear.reach(sleeve: t.sleeve).map(Float.init)
            let high = t.neck < 0.25 ? Float((0.25 - t.neck) / 0.25 * 0.03) : 0
            let plunge = t.neck > 0.25 ? Float((t.neck - 0.25) / 0.75 * 0.10) : 0
            let half = 0.03 + plunge * 0.45, vee = t.vee
            out.append((BlockingController.colour(t.color), { limb, x, y, z in
                switch limb {
                case .arm: return reach.map { $0 - abs(x) } ?? -1
                case .head: return -1
                case .leg, .body:
                    var neck = collar + high
                    if plunge > 0, z > front {
                        let k = max(0, 1 - abs(x) / half)
                        neck -= plunge * (vee ? k : (k * (2 - k)).squareRoot())
                    }
                    return min(y - edge, neck - y)
                }
            }))
        }
        if let l = wear.layer {
            let hangs = cone && wear.layerHangs
            let edge = hangs ? Float(BlockingScene.Wear.Body.belt) - 0.012 : Float(wear.layerEdge)
            let reach = BlockingScene.Wear.reach(sleeve: l.sleeve).map(Float.init), open = Float(l.open)
            let narrow: Float = hangs ? 0.030 : 0.012
            out.append((BlockingController.colour(l.color), { limb, x, y, z in
                switch limb {
                case .arm: return reach.map { $0 - abs(x) } ?? -1
                case .head: return -1
                case .leg, .body:
                    var d = min(y - edge, collar + 0.008 - y)
                    if open > 0, z > front {
                        // open in front: a narrow gap at the hem that widens to the neck, like lapels
                        let up = min(1, max(0, (y - edge) / max(0.01, collar - edge)))
                        d = min(d, abs(x) - open * (narrow + (0.074 - narrow) * up))
                    }
                    return d
                }
            }))
        }
        return out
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

    /// The body's picture with the clothes on it. `base`: the skin's picture, or nil for a plain mannequin. `height`: the
    /// model's own height, metres. Kept per look.
    static func picture(key: String, base: NSImage?, surface: GLTF.Surface, height: Float, wear: BlockingScene.Wear, collar: Float, cone: Bool) -> NSImage? {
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
        let count = surface.positions.count / 3
        let limbs = (0..<count).map { limb(surface.bones[$0]) }
        // each piece in one go: the parts of the body's triangles it covers, on the picture (u right, v down), filled and
        // edged so no skin shows between them
        for (colour, depth) in pieces(wear, collar: collar, cone: cone) {
            let depths: [Float] = (0..<count).map { v in
                depth(limbs[v], surface.positions[v * 3] / height, surface.positions[v * 3 + 1] / height, surface.positions[v * 3 + 2] / height)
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

    // MARK: Shapes that hang

    /// A skirt's outline for someone upright: round the waist, out over the hips, then down to the hem as wide as its
    /// flare. Heights and radii as shares of the figure's height.
    private static func skirtLine(_ wear: BlockingScene.Wear) -> [(y: Double, r: Double)]? {
        guard let bottom = wear.bottom, bottom.skirt else { return nil }
        let hips = BlockingScene.Wear.Body.hips, hem = min(wear.hem, hips - 0.02)
        return [(wear.waist, 0.085), ((wear.waist + hips) / 2, 0.101), (hips, 0.108), (hem, 0.112 + bottom.flare * 0.28 * (hips - hem))]
    }

    /// A long layer's outline (a robe, a coat): from the belt down to its hem, always outside a skirt worn under it.
    private static func coatLine(_ wear: BlockingScene.Wear) -> [(y: Double, r: Double)]? {
        guard wear.layerHangs else { return nil }
        let belt = BlockingScene.Wear.Body.belt, hips = BlockingScene.Wear.Body.hips, hem = wear.layerEdge
        var line: [(y: Double, r: Double)] = [(belt, 0.094), ((belt + hips) / 2, 0.108), (hips, 0.116)]
        let under = skirtLine(wear)
        if let skirtHem = under?.last?.y, skirtHem > hem + 0.01, skirtHem < hips - 0.01 { line.append((skirtHem, 0.116 + 0.12 * (hips - skirtHem))) }
        line.append((hem, 0.116 + 0.12 * (hips - hem)))
        guard let under else { return line }
        /// The skirt's radius at a height (nil above its waist or below its hem).
        func skirt(at y: Double) -> Double? {
            for (a, b) in zip(under, under.dropFirst()) where y <= a.y && y >= b.y {
                return a.r + (b.r - a.r) * (a.y - y) / max(0.0001, a.y - b.y)
            }
            return nil
        }
        return line.map { p in (p.y, max(p.r, (skirt(at: p.y) ?? 0) + 0.007)) }
    }

    /// A surface turned about the figure's middle line along an outline, in the model's metres. `gap`: half the width
    /// left open in front at each height (shares of the height), nil = closed all round.
    private static func turned(_ line: [(y: Double, r: Double)], tall: Double, colour: String, gap: ((Double) -> Double)? = nil) -> SCNGeometry {
        let around = 32
        var points: [SCNVector3] = [], normals: [SCNVector3] = [], indices: [Int32] = []
        for (row, p) in line.enumerated() {
            // the cloth's slope here, for the light
            let a = line[max(0, row - 1)], b = line[min(line.count - 1, row + 1)]
            let slope = (b.r - a.r) / max(0.001, a.y - b.y)
            let open = gap.map { asin(min(0.95, $0(p.y) / p.r)) } ?? 0
            for k in 0...around {
                // from the front's left edge all the way round to its right edge (the front is +z)
                let angle = .pi / 2 + open + Double(k) / Double(around) * (2 * .pi - 2 * open)
                points.append(SCNVector3(cos(angle) * p.r * tall, p.y * tall, sin(angle) * p.r * tall))
                let n = simd_normalize(simd_double3(cos(angle), slope, sin(angle)))
                normals.append(SCNVector3(n.x, n.y, n.z))
            }
        }
        for row in 0..<(line.count - 1) {
            for k in 0..<around {
                let a = Int32(row * (around + 1) + k), b = a + Int32(around + 1)
                indices += [a, a + 1, b, a + 1, b + 1, b]
            }
        }
        let shape = SCNGeometry(sources: [SCNGeometrySource(vertices: points), SCNGeometrySource(normals: normals)],
                                elements: [SCNGeometryElement(indices: indices, primitiveType: .triangles)])
        let cloth = SCNMaterial()
        cloth.diffuse.contents = BlockingController.colour(colour); cloth.lightingModel = .lambert; cloth.isDoubleSided = true
        shape.materials = [cloth]
        return shape
    }

    /// A skirt as a shape of its own, for someone upright. `tall`: the model's height, metres.
    static func skirt(_ wear: BlockingScene.Wear, tall: Double) -> SCNGeometry? {
        guard let line = skirtLine(wear), let bottom = wear.bottom else { return nil }
        return turned(line, tall: tall, colour: bottom.color)
    }

    /// A long layer below the belt as a shape of its own, open in front as far as the layer is.
    static func coat(_ wear: BlockingScene.Wear, tall: Double) -> SCNGeometry? {
        guard let line = coatLine(wear), let layer = wear.layer else { return nil }
        let belt = BlockingScene.Wear.Body.belt, hem = wear.layerEdge
        return turned(line, tall: tall, colour: layer.color, gap: layer.open < 0.02 ? nil : { y in
            layer.open * (0.030 + 0.022 * (belt - y) / max(0.01, belt - hem))           // a little wider towards the hem
        })
    }

    // MARK: Skin and hair of any colour

    /// A picture of the models (a skin, a hair) brought to a colour: its own shading stays, its usual colour becomes
    /// `colour`. `skin`: only what is skin-coloured changes — the underwear and the whites of the eyes stay as drawn.
    static func tinted(_ url: URL, to colour: NSColor, skin: Bool) -> NSImage? {
        let key = "tint|\(url.lastPathComponent)|\(colour.description)|\(skin)"
        if let known = made[key] { return known }
        guard let source = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let w = source.width, h = source.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = ctx.data else { return nil }
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        /// How much a pixel is the picture's own stuff: skin is the coloured part of its picture, hair is all of it.
        func share(_ r: Float, _ g: Float, _ b: Float) -> Float {
            guard skin else { return 1 }
            let top = max(r, g, b)
            return top <= 0 ? 0 : min(1, max(0, ((top - min(r, g, b)) / top - 0.12) / 0.16))
        }
        var sum = (Float(0), Float(0), Float(0)), weight: Float = 0
        for i in stride(from: 0, to: w * h * 4, by: 16) {                       // every fourth pixel is enough for the mean
            let r = Float(px[i]), g = Float(px[i + 1]), b = Float(px[i + 2]), s = share(r, g, b)
            sum.0 += r * s; sum.1 += g * s; sum.2 += b * s; weight += s
        }
        guard weight > 0, let want = colour.usingColorSpace(.sRGB) else { return nil }
        let gain = (Float(want.redComponent) * 255 / max(1, sum.0 / weight), Float(want.greenComponent) * 255 / max(1, sum.1 / weight),
                    Float(want.blueComponent) * 255 / max(1, sum.2 / weight))
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let r = Float(px[i]), g = Float(px[i + 1]), b = Float(px[i + 2]), s = share(r, g, b)
            guard s > 0 else { continue }
            px[i] = UInt8(min(255, r + (r * gain.0 - r) * s)); px[i + 1] = UInt8(min(255, g + (g * gain.1 - g) * s)); px[i + 2] = UInt8(min(255, b + (b * gain.2 - b) * s))
        }
        guard let out = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: out, size: NSSize(width: w, height: h))
        if made.count > 60 { made.removeAll() }
        made[key] = image
        return image
    }
}
