import CoreImage
import Foundation

/// The colour of one shot: an automatic match to its scene (per-channel gain and offset, written by Claude
/// to bring the shot to the scene's reference frame) plus the editor's own adjustments. Values work on the
/// picture as decoded (gamma-encoded RGB, 0…1), like everything else the compositor does.
public struct Grade: Codable, Equatable, Sendable {
    /// Off = the footage as it is: no match, no adjustments, no project look.
    public var on = true
    /// The match: out = in × gain + offset, per channel (r, g, b).
    public var gain: [Double] = [1, 1, 1]
    public var offset: [Double] = [0, 0, 0]
    /// How much of the match is used, 0…1.
    public var match = 1.0
    /// −1…1: darker…brighter (±41 %).
    public var exposure = 0.0
    /// Multipliers, 1 = unchanged.
    public var contrast = 1.0
    public var saturation = 1.0
    /// −1…1: cooler…warmer, green…magenta.
    public var warmth = 0.0
    public var tint = 0.0
    /// Scene the match was made for (shown in the shot window), e.g. "garage night".
    public var scene: String?
    /// Lipstick, for a take whose lips came out paler than the story needs: 0 = off … 1 = the colour fully
    /// (the lips are found on every frame, see `Lips`).
    public var lips = 0.0
    /// The lipstick colour, "#RRGGBB" — only its hue and saturation count, the lips keep their own light.
    public var lipColour = "#C85A68"
    /// 0…1: how soft the edge of the lips is.
    public var lipSoftness = 0.5
    /// 0…1: how much of the near-white is kept off (teeth): higher spares greyer whites too, at 1 the palest lip edges go as well.
    public var lipTeeth = 0.6
    /// A split-face take: the lipstick on one half of the mouth only, "left" or "right" of the picture, cut at the
    /// face's middle line; nil = the whole mouth.
    public var lipSide: String?
    /// A shot's own colour only: everything else the overall filter has, on this shot alone — the curve (`contrast`),
    /// `split`, `fade`, `vignette`, `grain`, `chromatic`, `soften`, `motionBlur`, `cutBlur` (its `on` is not read).
    /// nil = none. A filter over a stretch keeps its own in `FilterClip.look`.
    public var look: ColourLook?

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Grade()
        on = try c.value(.on, d.on)
        gain = try c.value(.gain, d.gain)
        offset = try c.value(.offset, d.offset)
        match = try c.value(.match, d.match)
        exposure = try c.value(.exposure, d.exposure)
        contrast = try c.value(.contrast, d.contrast)
        saturation = try c.value(.saturation, d.saturation)
        warmth = try c.value(.warmth, d.warmth)
        tint = try c.value(.tint, d.tint)
        scene = try c.decodeIfPresent(String.self, forKey: .scene)
        lips = try c.value(.lips, d.lips)
        lipColour = try c.value(.lipColour, d.lipColour)
        lipSoftness = try c.value(.lipSoftness, d.lipSoftness)
        lipTeeth = try c.value(.lipTeeth, d.lipTeeth)
        lipSide = try c.decodeIfPresent(String.self, forKey: .lipSide)
        look = try c.decodeIfPresent(ColourLook.self, forKey: .look)
    }

    /// An overall filter's settings as this colour's: brightness, saturation, warmth and tint go to the sliders a shot
    /// always had, the rest stays a look. The match and the lipstick stay.
    public mutating func take(_ preset: ColourLook) {
        exposure = preset.brightness; contrast = 1; saturation = preset.saturation; warmth = preset.warmth; tint = preset.tint
        var l = preset
        l.on = true; l.brightness = 0; l.saturation = 1; l.warmth = 0; l.tint = 0
        look = l == .neutral ? nil : l
    }

    /// Has a match from Claude (not just hand adjustments).
    public var hasMatch: Bool { gain != [1, 1, 1] || offset != [0, 0, 0] }

    /// The hand adjustments are all at their defaults.
    public var untouched: Bool { exposure == 0 && contrast == 1 && saturation == 1 && warmth == 0 && tint == 0 && lips == 0 && look == nil }

    func applied(to image: CIImage) -> CIImage {
        func channel(_ k: Int) -> Double { 1 + ((gain[safe: k] ?? 1) - 1) * match }
        let light = pow(2, exposure * 0.5)
        let r = channel(0) * light * (1 + 0.08 * warmth) * (1 + 0.03 * tint)
        let g = channel(1) * light * (1 - 0.06 * tint)
        let b = channel(2) * light * (1 - 0.08 * warmth) * (1 + 0.03 * tint)
        var out = image
        if r != 1 || g != 1 || b != 1 || hasMatch {
            out = out.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBiasVector": CIVector(x: (offset[safe: 0] ?? 0) * match, y: (offset[safe: 1] ?? 0) * match,
                                            z: (offset[safe: 2] ?? 0) * match, w: 0),
            ])
        }
        if contrast != 1 || saturation != 1 {
            out = out.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: saturation, kCIInputContrastKey: contrast, kCIInputBrightnessKey: 0.0])
        }
        return out
    }
}

/// The look of the whole project, laid over every shot whose colour is on: one curve, one warmth, teal
/// shadows / warm highlights, lifted blacks, vignette and film grain — what makes footage from different
/// generators read as one film.
public struct ColourLook: Codable, Equatable, Sendable {
    public var on = true
    /// −1…1: darker…brighter (±41 %, as a shot's own brightness), before the curve.
    public var brightness = 0.0
    /// 0…1: how strong the S-curve is. Below 0 the picture is flattened evenly around mid grey instead (−1 = contrast
    /// ×0.65), as footage that came out too hard needs.
    public var contrast = 0.3
    /// Multiplier, 1 = unchanged.
    public var saturation = 0.92
    /// −1…1: cooler…warmer, green…magenta.
    public var warmth = 0.1
    public var tint = 0.0
    /// 0…1: teal in the shadows, warm in the highlights.
    public var split = 0.3
    /// 0…1: blacks lifted (a soft, filmic floor).
    public var fade = 0.2
    /// 0…1.
    public var vignette = 0.18
    /// 0…1: film grain, a new pattern every frame.
    public var grain = 0.2
    /// 0…1: the shutter angle of the motion blur as a share of a full turn (0.5 = 180°, like a film camera).
    public var motionBlur = 0.5
    /// 0…1: lateral chromatic aberration, as a real lens has it — red drawn slightly outward and blue inward, so
    /// contrasty edges get thin colour fringes that grow toward the frame's edges and corners (none in the middle).
    public var chromatic = 0.0
    /// The blur goes across the cuts: a shot that ends moving fast carries its smear into the next one (fading over
    /// ~6 frames), and a shot that starts with a whip builds it up over the last 3 frames before it.
    public var cutBlur = true
    /// Softness: a light blur over the picture, its radius (σ) in px of a 1080-wide frame. It takes the digital
    /// sharpness off generated footage; 0 = none. Captions and titles lie over it, sharp.
    public var soften = 0.0

    public init() {}

    /// Nothing changed: what a filter over a stretch starts from (the overall filter starts from `ColourLook()`).
    public static let neutral: ColourLook = {
        var l = ColourLook()
        l.brightness = 0; l.contrast = 0; l.saturation = 1; l.warmth = 0; l.tint = 0; l.split = 0; l.fade = 0
        l.vignette = 0; l.grain = 0; l.motionBlur = 0; l.chromatic = 0; l.cutBlur = false; l.soften = 0
        return l
    }()

    /// The curve and the colour of the lookup table change nothing (the table can be skipped).
    var cubeIsNeutral: Bool {
        brightness == 0 && contrast == 0 && saturation == 1 && warmth == 0 && tint == 0 && split == 0 && fade == 0
    }

    /// «Плёнка · как Seedance»: generated footage (MAGI-2) made to sit like film — a light blur over the digital
    /// sharpness, contrast −7 %, saturation −4 %, mid tones a touch lighter, fine grain; nothing else of the look. In a
    /// project's JSON `"look": "film"` stands for it.
    public static let film: ColourLook = {
        var l = ColourLook()
        l.brightness = 0.035; l.contrast = -0.2; l.saturation = 1.11       // (the curve flattens colour with the light: 1.11 lands on −4 %)
        l.warmth = 0; l.tint = 0; l.split = 0; l.fade = 0; l.vignette = 0; l.chromatic = 0
        l.grain = 0.13; l.motionBlur = 0; l.cutBlur = false; l.soften = 1.1
        return l
    }()

    public init(from decoder: Decoder) throws {
        // a preset by its name
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            guard name == "film" else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "look \"\(name)\": the only preset by name is \"film\""))
            }
            self = .film; return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ColourLook()
        on = try c.value(.on, d.on)
        brightness = try c.value(.brightness, d.brightness)
        contrast = try c.value(.contrast, d.contrast)
        saturation = try c.value(.saturation, d.saturation)
        warmth = try c.value(.warmth, d.warmth)
        tint = try c.value(.tint, d.tint)
        split = try c.value(.split, d.split)
        fade = try c.value(.fade, d.fade)
        vignette = try c.value(.vignette, d.vignette)
        grain = try c.value(.grain, d.grain)
        motionBlur = try c.value(.motionBlur, d.motionBlur)
        chromatic = try c.value(.chromatic, d.chromatic)
        cutBlur = try c.value(.cutBlur, d.cutBlur)
        soften = try c.value(.soften, d.soften)
    }

    static let cubeSize = 33

    /// The curve, warmth, split toning, fade and saturation as one 3D lookup table (RGBA floats).
    func cube() -> Data {
        let n = Self.cubeSize
        var values = [Float](repeating: 0, count: n * n * n * 4)
        let s = contrast * 0.7
        let light = pow(2, brightness * 0.5)
        let wr = (1 + 0.08 * warmth + 0.03 * tint) * light, wg = (1 - 0.06 * tint) * light, wb = (1 - 0.08 * warmth + 0.03 * tint) * light
        let floor = fade * 0.09
        func curve(_ x: Double) -> Double {
            let x = min(1, max(0, x))
            if contrast < 0 { return 0.5 + (x - 0.5) * (1 + contrast * 0.35) } // flattened evenly around mid grey
            return (1 - s) * x + s * x * x * (3 - 2 * x)                     // blend toward smoothstep: an S around 0.5
        }
        var k = 0
        for bi in 0..<n {
            for gi in 0..<n {
                for ri in 0..<n {
                    var r = Double(ri) / Double(n - 1) * wr, g = Double(gi) / Double(n - 1) * wg, b = Double(bi) / Double(n - 1) * wb
                    r = curve(r); g = curve(g); b = curve(b)
                    let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    let shadow = (1 - luma) * (1 - luma) * split * 0.06, light = luma * luma * split * 0.05
                    r += -0.6 * shadow + 0.6 * light
                    g += 0.15 * shadow + 0.15 * light
                    b += 0.6 * shadow - 0.6 * light
                    r = luma + (r - luma) * saturation; g = luma + (g - luma) * saturation; b = luma + (b - luma) * saturation
                    r = floor + r * (1 - floor); g = floor + g * (1 - floor); b = floor + b * (1 - floor)
                    values[k] = Float(min(1, max(0, r))); values[k + 1] = Float(min(1, max(0, g)))
                    values[k + 2] = Float(min(1, max(0, b))); values[k + 3] = 1
                    k += 4
                }
            }
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func applied(to image: CIImage, size: CGSize, frame: Int, cube: Data) -> CIImage {
        var out = image
        if soften > 0.01 {
            out = out.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: soften * 0.9 * Double(min(size.width, size.height)) / 1080])   // ×0.9: Core Image's radius reads a touch wider than σ
                .cropped(to: CGRect(origin: .zero, size: size))
        }
        out = Self.aberrated(out, size: size, amount: chromatic)
        if !cubeIsNeutral {
            out = out.applyingFilter("CIColorCube", parameters: ["inputCubeDimension": Self.cubeSize, "inputCubeData": cube])
        }
        if vignette > 0.001 {
            out = out.applyingFilter("CIVignetteEffect", parameters: [
                kCIInputCenterKey: CIVector(x: size.width / 2, y: size.height / 2),
                kCIInputRadiusKey: hypot(size.width, size.height) * 0.42,
                kCIInputIntensityKey: vignette * 0.85,
                "inputFalloff": 0.65,
            ]).cropped(to: CGRect(origin: .zero, size: size))
        }
        if grain > 0.001, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            // a different stretch of the endless noise every frame, slightly enlarged so it clumps like film
            var seed = UInt64(truncatingIfNeeded: frame &* 2654435761) ^ 0x9E3779B97F4A7C15
            // offsets kept small: far out in its plane the generator's noise breaks into sparse white specks
            func next() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double((seed >> 33) % 2048) }
            let amp = grain * 0.9
            let canvas = CGRect(origin: .zero, size: size)
            // the generator's alpha is random too: made opaque first, or un-premultiplying blows a few pixels up to white
            let gray = noise.transformed(by: CGAffineTransform(translationX: -next(), y: -next()))
                .transformed(by: CGAffineTransform(scaleX: 1.6, y: 1.6))
                .cropped(to: canvas).settingAlphaOne(in: canvas)
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: amp, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: amp, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: amp, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBiasVector": CIVector(x: 0.5 - amp / 2, y: 0.5 - amp / 2, z: 0.5 - amp / 2, w: 1),
                ])
                .cropped(to: CGRect(origin: .zero, size: size))
            out = gray.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: out])
        }
        return out
    }
}

extension ColourLook {
    /// Lateral chromatic aberration: the lens focuses red a little larger and blue a little smaller than green, so
    /// each colour is the picture scaled about the frame's centre, faded in from a fifth of the way out — the middle
    /// clean, fringes growing faster than the distance toward the edges. At full strength the corners part by ~0.8 %
    /// of the half-diagonal (about 9 px at 1080×1920, a cheap zoom wide open). The parted channels are softened a touch, as the lens can't focus them either.
    static func aberrated(_ image: CIImage, size: CGSize, amount: Double) -> CIImage {
        guard amount > 0.001 else { return image }
        let canvas = CGRect(origin: .zero, size: size)
        let k = amount * 0.008
        let soft = amount * 0.7 * Double(min(size.width, size.height)) / 1080
        let source = image.clampedToExtent()
        func channel(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, scale: Double) -> CIImage {
            var c = source.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: r, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: b, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            if scale != 1 {
                c = c.transformed(by: CGAffineTransform(translationX: size.width / 2, y: size.height / 2)
                    .scaledBy(x: scale, y: scale).translatedBy(x: -size.width / 2, y: -size.height / 2))
                if soft > 0.05 { c = c.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: soft]) }
            }
            return c.cropped(to: canvas)
        }
        // each one opaque with only its own colour: the brightest of the three per component is that channel
        let red = channel(1, 0, 0, scale: 1 + k)
        let green = channel(0, 1, 0, scale: 1)
        let blue = channel(0, 0, 1, scale: 1 - k)
        let parted = green.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: red])
            .applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: blue])
            .cropped(to: canvas)
        // as in a lens, the middle stays clean and the fringes grow faster toward the edges than the scale alone gives
        let half = hypot(size.width, size.height) / 2
        let mask = CIFilter(name: "CIRadialGradient", parameters: [
            "inputCenter": CIVector(x: size.width / 2, y: size.height / 2),
            "inputRadius0": half * 0.2, "inputRadius1": half,
            "inputColor0": CIColor(red: 0, green: 0, blue: 0), "inputColor1": CIColor(red: 1, green: 1, blue: 1),
        ])?.outputImage?.cropped(to: canvas)
        guard let mask else { return parted }
        return parted.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask])
            .cropped(to: canvas)
    }
}

/// A filter over a stretch of the edit — an adjustment layer: its colour adjustments go over every shot
/// under it (after the shot's own colour, before the project look).
public struct FilterClip: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var start: Double
    public var duration: Double
    /// Shown on the filter track.
    public var label: String?
    /// on + exposure / contrast / saturation / warmth / tint (no match).
    public var grade = Grade()
    /// Everything else the overall filter has, over this stretch only: the curve (`contrast`), `split`, `fade`,
    /// `vignette`, `grain`, `chromatic`, `soften`, `motionBlur` and `cutBlur` (its `on` is not read: `grade.on`
    /// switches the whole filter). nil = none. Laid over the filter's own adjustments, under the overall filter.
    public var look: ColourLook?

    public var end: Double { start + duration }

    public init(id: String, start: Double, duration: Double, label: String? = nil) {
        self.id = id; self.start = start; self.duration = duration; self.label = label
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.value(.id, "")
        start = try c.value(.start, 0.0)
        duration = try c.value(.duration, 1.0)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        grade = try c.value(.grade, Grade())
        look = try c.decodeIfPresent(ColourLook.self, forKey: .look)
    }

    /// An overall filter's settings as this filter's: brightness, saturation, warmth and tint go to its own sliders
    /// (the same sliders the filter always had), the rest stays a look. Its lipstick stays.
    public mutating func take(_ preset: ColourLook) {
        grade.take(preset)
        look = grade.look; grade.look = nil
    }
}

/// What the compositor does with colour: the shot's grade, the filters over it, then the project's look.
enum Colour {
    static func apply(_ image: CIImage, grade: Grade?, filters: [FilterClip], look: ColourLook?, size: CGSize, frame: Int,
                      cube: (ColourLook) -> Data) -> CIImage {
        if let grade, !grade.on { return image }
        var out = image
        if let grade {
            out = grade.applied(to: out)
            if let own = grade.look { out = own.applied(to: out, size: size, frame: frame, cube: own.cubeIsNeutral ? Data() : cube(own)) }
        }
        for filter in filters where filter.grade.on {
            out = filter.grade.applied(to: out)
            if let own = filter.look { out = own.applied(to: out, size: size, frame: frame, cube: own.cubeIsNeutral ? Data() : cube(own)) }
        }
        if let look, look.on { out = look.applied(to: out, size: size, frame: frame, cube: cube(look)) }
        return out
    }

    /// The motion blur at this moment: the overall filter's, or — when it has none — the strongest of the shot's own and
    /// the filters' over the moment. nil = none.
    static func motion(grade: Grade?, filters: [FilterClip], look: ColourLook?) -> (shutter: Double, cuts: Bool)? {
        guard grade?.on ?? true else { return nil }
        if let look, look.on, look.motionBlur > 0.001 { return (look.motionBlur, look.cutBlur) }
        let own = ([grade?.look] + filters.filter { $0.grade.on }.map(\.look)).compactMap { $0 }.filter { $0.motionBlur > 0.001 }
        guard let shutter = own.map(\.motionBlur).max() else { return nil }
        return (shutter, own.contains { $0.cutBlur })
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
