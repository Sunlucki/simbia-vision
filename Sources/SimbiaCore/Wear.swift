import Foundation

extension BlockingScene {
    /// What a person wears, piece by piece, each one by its measures — so the figure can be dressed exactly as a brief
    /// says ("a cream V-neck blouse with three-quarter sleeves, a navy skirt below the knee, an open beige cardigan").
    /// Every measure is a share from 0 to 1; a piece left out is not worn. Colours are "#RRGGBB".
    ///
    ///     {"top":    {"color": "#E9E2D7", "sleeve": 0.75, "neck": 0.6, "vee": true, "length": 0.5},
    ///      "bottom": {"color": "#2F3B52", "skirt": true, "length": 0.45, "rise": 0.5, "flare": 0.3},
    ///      "layer":  {"color": "#C9A26B", "sleeve": 1, "length": 0.4, "open": 0.6},
    ///      "shoes":  {"color": "#1F1F24", "height": 0}}
    public struct Wear: Codable, Hashable, Sendable {
        /// A top on the body: a tee, a blouse, a sweater, a tank.
        public struct Top: Codable, Hashable, Sendable {
            public var color: String
            /// 0 none · 0.25 short · 0.5 to the elbow · 0.75 three-quarter · 1 to the wrist.
            public var sleeve: Double
            /// 0 up the neck (a turtleneck) · 0.25 round at the base of the neck · 1 deep.
            public var neck: Double
            /// A deep neck is a V (true) or a scoop.
            public var vee: Bool
            /// Where it ends: 0 under the bust · 0.4 at the waist · 1 over the hips.
            public var length: Double

            public init(color: String = "#E9E2D7", sleeve: Double = 0.25, neck: Double = 0.25, vee: Bool = false, length: Double = 0.5) {
                self.color = color; self.sleeve = sleeve; self.neck = neck; self.vee = vee; self.length = length
            }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#E9E2D7"
                sleeve = Wear.share(try c.decodeIfPresent(Double.self, forKey: .sleeve) ?? 0.25)
                neck = Wear.share(try c.decodeIfPresent(Double.self, forKey: .neck) ?? 0.25)
                vee = try c.decodeIfPresent(Bool.self, forKey: .vee) ?? false
                length = Wear.share(try c.decodeIfPresent(Double.self, forKey: .length) ?? 0.5)
            }
        }

        /// Trousers (shorts when short) or a skirt.
        public struct Bottom: Codable, Hashable, Sendable {
            public var color: String
            public var skirt: Bool
            /// Trousers: 0 briefs · 0.17 shorts · 0.45 to the knee · 0.75 capri · 1 to the ankle.
            /// A skirt: 0 mini · 0.32 to the knee · 0.6 midi · 1 to the floor.
            public var length: Double
            /// Where the waist sits: 0 low on the hips · 0.5 at the waist · 1 high.
            public var rise: Double
            /// A skirt's width at the hem: 0 straight down from the hips · 1 a wide bell.
            public var flare: Double

            public init(color: String = "#2F3B52", skirt: Bool = false, length: Double = 1, rise: Double = 0.5, flare: Double = 0.5) {
                self.color = color; self.skirt = skirt; self.length = length; self.rise = rise; self.flare = flare
            }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#2F3B52"
                skirt = try c.decodeIfPresent(Bool.self, forKey: .skirt) ?? false
                length = Wear.share(try c.decodeIfPresent(Double.self, forKey: .length) ?? (skirt ? 0.32 : 1))
                rise = Wear.share(try c.decodeIfPresent(Double.self, forKey: .rise) ?? 0.5)
                flare = Wear.share(try c.decodeIfPresent(Double.self, forKey: .flare) ?? 0.5)
            }
        }

        /// Something worn open over the top: a cardigan, a jacket, a robe.
        public struct Layer: Codable, Hashable, Sendable {
            public var color: String
            public var sleeve: Double
            /// Where it ends: 0 at the waist · 0.2 over the hips · 0.4 mid-thigh · 0.65 at the knee · 1 at the ankle.
            /// From mid-thigh down it hangs as a shape of its own (a robe, a long cardigan, a coat).
            public var length: Double
            /// How far it stands open in front: 0 closed · 1 wide open.
            public var open: Double

            public init(color: String = "#C9A26B", sleeve: Double = 1, length: Double = 0.2, open: Double = 0.6) {
                self.color = color; self.sleeve = sleeve; self.length = length; self.open = open
            }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#C9A26B"
                sleeve = Wear.share(try c.decodeIfPresent(Double.self, forKey: .sleeve) ?? 1)
                length = Wear.share(try c.decodeIfPresent(Double.self, forKey: .length) ?? 0.2)
                open = Wear.share(try c.decodeIfPresent(Double.self, forKey: .open) ?? 0.6)
            }
        }

        public struct Shoes: Codable, Hashable, Sendable {
            public var color: String
            /// 0 a low shoe · 0.4 an ankle boot · 1 a boot to the knee.
            public var height: Double

            public init(color: String = "#1F1F24", height: Double = 0) { self.color = color; self.height = height }

            public init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#1F1F24"
                height = Wear.share(try c.decodeIfPresent(Double.self, forKey: .height) ?? 0)
            }
        }

        public var top: Top?
        public var bottom: Bottom?
        public var layer: Layer?
        public var shoes: Shoes?

        public init(top: Top? = nil, bottom: Bottom? = nil, layer: Layer? = nil, shoes: Shoes? = nil) {
            self.top = top; self.bottom = bottom; self.layer = layer; self.shoes = shoes
        }

        public var isEmpty: Bool { top == nil && bottom == nil && layer == nil && shoes == nil }

        static func share(_ v: Double) -> Double { min(1, max(0, v)) }

        /// The four first outfits as measures.
        public static func preset(_ outfit: Outfit, top: String, bottom: String) -> Wear? {
            switch outfit {
            case .tee: return Wear(top: Top(color: top), bottom: Bottom(color: bottom), shoes: Shoes())
            case .shirt: return Wear(top: Top(color: top, sleeve: 1), bottom: Bottom(color: bottom), shoes: Shoes())
            case .dress: return Wear(top: Top(color: top), bottom: Bottom(color: top, skirt: true, length: 0.32, flare: 0.8), shoes: Shoes())
            case .shorts: return Wear(top: Top(color: top), bottom: Bottom(color: bottom, length: 0.17), shoes: Shoes(color: "#EDEDED"))
            case .none: return nil
            }
        }

        /// Ready outfits to start from, by a short name.
        public static let presets: [(id: String, wear: Wear)] = [
            ("tee", Wear(top: Top(color: "#3F5F7F"), bottom: Bottom(color: "#2B2D33"), shoes: Shoes())),
            ("shirt", Wear(top: Top(color: "#E9E2D7", sleeve: 1), bottom: Bottom(color: "#2F3B52"), shoes: Shoes())),
            ("tank", Wear(top: Top(color: "#FFFFFF", sleeve: 0, neck: 0.55), bottom: Bottom(color: "#2F3B52"), shoes: Shoes(color: "#EDEDED"))),
            ("sweater", Wear(top: Top(color: "#C9A26B", sleeve: 1, neck: 0, length: 0.7), bottom: Bottom(color: "#3F5F7F"), shoes: Shoes())),
            ("blouse", Wear(top: Top(color: "#E9E2D7", sleeve: 0.75, neck: 0.6, vee: true),
                            bottom: Bottom(color: "#2F3B52", skirt: true, length: 0.45, flare: 0.3), shoes: Shoes())),
            ("dress", Wear(top: Top(color: "#8C5A7A"), bottom: Bottom(color: "#8C5A7A", skirt: true, length: 0.32, flare: 0.8), shoes: Shoes())),
            ("cardigan", Wear(top: Top(color: "#FFFFFF", neck: 0.4), bottom: Bottom(color: "#2F3B52"),
                              layer: Layer(color: "#C9A26B", sleeve: 1, length: 0.2, open: 0.6), shoes: Shoes())),
            ("jacket", Wear(top: Top(color: "#FFFFFF", neck: 0.5, vee: true), bottom: Bottom(color: "#1F1F24"),
                            layer: Layer(color: "#1F1F24", sleeve: 1, length: 0.1, open: 0.8), shoes: Shoes())),
            ("robe", Wear(top: Top(color: "#FFFFFF", sleeve: 0, neck: 0.6), bottom: Bottom(color: "#FFFFFF", length: 0.17),
                          layer: Layer(color: "#E9E2D7", sleeve: 0.9, length: 0.62, open: 0.35), shoes: nil)),
            ("coat", Wear(top: Top(color: "#E9E2D7", sleeve: 1, neck: 0), bottom: Bottom(color: "#1F1F24"),
                          layer: Layer(color: "#6E6E73", sleeve: 1, length: 0.7, open: 0.25), shoes: Shoes(height: 0.4))),
            ("shorts", Wear(top: Top(color: "#3F5F7F"), bottom: Bottom(color: "#C9A26B", length: 0.17), shoes: Shoes(color: "#EDEDED"))),
        ]

        // MARK: Where the edges are

        /// Heights and reaches on the figure as shares of its height (the same for both models; arms straight out).
        public enum Body {
            public static let shoulder = 0.105, wrist = 0.362
            /// The crotch: a skirt hangs free below it.
            public static let fork = 0.47
            public static let hips = 0.53
            /// Where a long layer leaves the body and hangs.
            public static let belt = 0.60
        }

        /// How far along the arm a sleeve reaches (from the body's middle line), nil = no sleeve.
        public static func reach(sleeve: Double) -> Double? {
            sleeve < 0.04 ? nil : Body.shoulder + share(sleeve) * (Body.wrist - Body.shoulder)
        }

        /// The height of the top's lower edge.
        public var topEdge: Double { 0.70 - (top?.length ?? 0.5) * 0.24 }
        /// The height of the bottom's waist.
        public var waist: Double { 0.56 + (bottom?.rise ?? 0.5) * 0.08 }
        /// The height trousers' legs or a skirt's hem come down to.
        public var hem: Double {
            guard let bottom else { return Body.fork }
            return bottom.skirt ? 0.46 - bottom.length * 0.41 : Body.fork - bottom.length * (Body.fork - 0.048)
        }
        /// The height of the layer's lower edge.
        public var layerEdge: Double { Body.belt - (layer?.length ?? 0) * 0.50 }
        /// The layer is long enough to hang free of the legs — a shape of its own on someone upright.
        public var layerHangs: Bool { layer != nil && layerEdge < Body.fork + 0.02 }
        /// The height shoes come up to.
        public var shoeTop: Double { 0.052 + (shoes?.height ?? 0) * 0.22 }
    }
}

extension BlockingScene.Object {
    /// What the person wears: their own measures, or (files from before those) the outfit they were given.
    public var clothes: BlockingScene.Wear? {
        if let wear { return wear.isEmpty ? nil : wear }
        guard let outfit else { return nil }
        return BlockingScene.Wear.preset(outfit, top: top ?? "#E9E2D7", bottom: bottom ?? "#2F3B52")
    }
}
