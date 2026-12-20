import AppKit
import simd

/// How a look is coloured after it renders. Stored per look (and per Space in per-Space mode).
struct ColorSettings: Codable, Equatable, Hashable {
    enum Mode: Int, Codable, CaseIterable { case original, recolor, tint }
    /// Where the ink gradient runs: across the screen at `angle`, out from the centre, or by brightness (a gradient map).
    enum Spread: Int, Codable, CaseIterable { case linear, radial, brightness }

    var mode: Mode = .original
    var ink: [RGB] = [RGB(0.20, 1.00, 0.40)]          // 1–5 stops
    /// Where each ink sits along the gradient, 0…1, same order as `ink`. nil = evenly spaced.
    var pos: [Double]? = nil
    var paper: RGB = RGB(0.02, 0.025, 0.03)
    var spread: Spread = .linear
    var angle: Double = 90                             // degrees; 0 = left→right, 90 = top→bottom
    var strength: Double = 1                           // 0 = look's own colours, 1 = fully recoloured
    /// For looks drawn dark-on-light (pencil, halftone, print): ink goes on the dark marks, paper on the light.
    var invert = false

    static let maxStops = 5

    var isOriginal: Bool { mode == .original || strength <= 0.001 }

    /// Positions actually used. Even spacing by default: end to end across the screen, or, for a gradient map,
    /// leaving room for the paper at the dark end.
    var positions: [Double] {
        if let p = pos, p.count == ink.count { return p }
        let n = ink.count
        if spread == .brightness && mode == .recolor { return (0..<n).map { Double($0 + 1) / Double(n) } }
        return n == 1 ? [0.5] : (0..<n).map { Double($0) / Double(n - 1) }
    }

    /// Ink stops in gradient order.
    var sortedStops: [(RGB, Double)] { zip(ink, positions).sorted { $0.1 < $1.1 } }
    /// Short stable string for bake cache keys.
    var key: String {
        guard !isOriginal else { return "orig" }
        let i = sortedStops.map { "\($0.0.hex)@\(String(format: "%.3f", $0.1))" }.joined(separator: ",")
        return "\(mode.rawValue)|\(i)|\(paper.hex)|\(spread.rawValue)|\(Int(angle))|\(String(format: "%.2f", strength))|\(invert)"
    }

    func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    static func decode(_ any: Any?) -> ColorSettings {
        guard let d = any as? Data, let c = try? JSONDecoder().decode(ColorSettings.self, from: d) else { return ColorSettings() }
        return c
    }
}

struct RGB: Codable, Equatable, Hashable {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(hex: UInt32) { self.init(Double(hex >> 16 & 255) / 255, Double(hex >> 8 & 255) / 255, Double(hex & 255) / 255) }
    init(_ c: NSColor) {
        let s = c.usingColorSpace(.sRGB) ?? .black
        self.init(Double(s.redComponent), Double(s.greenComponent), Double(s.blueComponent))
    }
    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
    var hex: String { String(format: "%02X%02X%02X", Int(r * 255 + 0.5), Int(g * 255 + 0.5), Int(b * 255 + 0.5)) }

    /// sRGB → OKLab (Björn Ottosson). Gradients are mixed in OKLab so they stay vivid through the middle.
    var oklab: SIMD3<Float> {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let (R, G, B) = (lin(r), lin(g), lin(b))
        let l = cbrt(0.4122214708 * R + 0.5363325363 * G + 0.0514459929 * B)
        let m = cbrt(0.2119034982 * R + 0.6806995451 * G + 0.1073969566 * B)
        let s = cbrt(0.0883024619 * R + 0.2817188376 * G + 0.6299787005 * B)
        return SIMD3(Float(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s),
                     Float(1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s),
                     Float(0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s))
    }
}

/// Curated starting points; every one is editable afterwards.
struct Palette: Identifiable {
    let id: String
    let ink: [RGB]
    var paper: RGB = RGB(hex: 0x050607)

    static let all: [Palette] = [
        Palette(id: "Phosphor", ink: [RGB(hex: 0x33FF66)]),
        Palette(id: "Amber", ink: [RGB(hex: 0xFFB000)]),
        Palette(id: "Red", ink: [RGB(hex: 0xFF3B30)]),
        Palette(id: "Cyan", ink: [RGB(hex: 0x00E5FF)]),
        Palette(id: "Blue", ink: [RGB(hex: 0x2F7BFF)]),
        Palette(id: "Violet", ink: [RGB(hex: 0xA66CFF)]),
        Palette(id: "Pink", ink: [RGB(hex: 0xFF4FA3)]),
        Palette(id: "White", ink: [RGB(hex: 0xF4F1EA)]),
        Palette(id: "Sunset", ink: [RGB(hex: 0xFF5F6D), RGB(hex: 0xFFC371)]),
        Palette(id: "Ocean", ink: [RGB(hex: 0x00C6FF), RGB(hex: 0x0052D4)]),
        Palette(id: "Vapor", ink: [RGB(hex: 0xFF71CE), RGB(hex: 0x01CDFE), RGB(hex: 0x05FFA1)]),
        Palette(id: "Aurora", ink: [RGB(hex: 0x00F5A0), RGB(hex: 0x00D9F5), RGB(hex: 0x7B61FF)]),
        Palette(id: "Fire", ink: [RGB(hex: 0xD31027), RGB(hex: 0xFF7A00), RGB(hex: 0xFFE259)]),
        Palette(id: "Matrix", ink: [RGB(hex: 0x0B3D0B), RGB(hex: 0x39FF14)]),
        Palette(id: "Peach", ink: [RGB(hex: 0xFFB88C), RGB(hex: 0xDE6262)]),
        Palette(id: "Ink", ink: [RGB(hex: 0x1B1F3B)], paper: RGB(hex: 0xF3EBDD)),
        Palette(id: "Riso", ink: [RGB(hex: 0xFF48B0), RGB(hex: 0x0078BF)], paper: RGB(hex: 0xF5F0E6)),
        Palette(id: "Blueprint", ink: [RGB(hex: 0xEAF2FF)], paper: RGB(hex: 0x0E3A78)),
    ]

    /// Light paper means the look's dark marks should carry the ink.
    var lightPaper: Bool { paper.r * 0.2126 + paper.g * 0.7152 + paper.b * 0.0722 > 0.5 }

    static let papers: [RGB] = [RGB(hex: 0x050607), RGB(hex: 0x0B1020), RGB(hex: 0x1A1A1A), RGB(hex: 0xF3EBDD), RGB(hex: 0xFFFFFF)]
}

/// Must match `struct ColorU` in colorShader (160 bytes).
struct ColorUniforms {
    var ink0: SIMD4<Float>, ink1: SIMD4<Float>, ink2: SIMD4<Float>, ink3: SIMD4<Float>, ink4: SIMD4<Float>
    var paper: SIMD4<Float>
    var posA: SIMD4<Float>, posB: SIMD4<Float>
    var dir: SIMD2<Float>
    var stops: Float, mode: Float, spread: Float, aspect: Float, strength: Float, invert: Float

    init(_ c: ColorSettings, aspect a: Float) {
        var st = c.sortedStops
        if st.isEmpty { st = [(RGB(1, 1, 1), 0)] }
        st = Array(st.prefix(ColorSettings.maxStops))
        func v(_ i: Int) -> SIMD4<Float> { let o = st[min(i, st.count - 1)].0.oklab; return SIMD4(o.x, o.y, o.z, 0) }
        func p(_ i: Int) -> Float { Float(st[min(i, st.count - 1)].1) }
        ink0 = v(0); ink1 = v(1); ink2 = v(2); ink3 = v(3); ink4 = v(4)
        let po = c.paper.oklab
        paper = SIMD4(po.x, po.y, po.z, 0)
        posA = SIMD4(p(0), p(1), p(2), p(3)); posB = SIMD4(p(4), 0, 0, 0)
        let rad = c.angle * .pi / 180
        dir = SIMD2(Float(cos(rad)), Float(sin(rad)))
        stops = Float(st.count); mode = Float(c.mode.rawValue); spread = Float(c.spread.rawValue)
        aspect = a; strength = Float(c.strength); invert = c.invert ? 1 : 0
    }
}

let colorShader = """
struct ColorU { float4 ink[5]; float4 paper; float4 posA, posB; float2 dir; float stops, mode, spread, aspect, strength, invert; };

static inline float3 vn_lin(float3 c) { return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045); }
static inline float3 vn_srgb(float3 c) { c = max(c, 0.0); return select(1.055 * pow(c, 1.0 / 2.4) - 0.055, c * 12.92, c <= 0.0031308); }
static inline float3 vn_lab(float3 c) {
    c = vn_lin(c);
    float3 lms = float3(dot(c, float3(0.4122214708, 0.5363325363, 0.0514459929)),
                        dot(c, float3(0.2119034982, 0.6806995451, 0.1073969566)),
                        dot(c, float3(0.0883024619, 0.2817188376, 0.6299787005)));
    lms = sign(lms) * pow(abs(lms), 1.0 / 3.0);
    return float3(dot(lms, float3(0.2104542553, 0.7936177850, -0.0040720468)),
                  dot(lms, float3(1.9779984951, -2.4285922050, 0.4505937099)),
                  dot(lms, float3(0.0259040371, 0.7827717662, -0.8086757660)));
}
static inline float3 vn_rgb(float3 L) {
    float3 lms = float3(L.x + 0.3963377774 * L.y + 0.2158037573 * L.z,
                        L.x - 0.1055613458 * L.y - 0.0638541728 * L.z,
                        L.x - 0.0894841775 * L.y - 1.2914855480 * L.z);
    lms = lms * lms * lms;
    return vn_srgb(float3(dot(lms, float3( 4.0767416621, -3.3077115913,  0.2309699292)),
                          dot(lms, float3(-1.2684380046,  2.6097574011, -0.3413193965)),
                          dot(lms, float3(-0.0041960863, -0.7034186147,  1.7076522010))));
}
static inline float vn_pos(constant ColorU& g, int i) { return i < 4 ? g.posA[i] : g.posB.x; }
/// Ink gradient with stops at their own positions (sorted on the CPU). Flat before the first and after the last.
static inline float3 vn_grad(constant ColorU& g, float t) {
    int n = int(g.stops + 0.5);
    if (t <= vn_pos(g, 0)) return g.ink[0].xyz;
    for (int i = 1; i < n; i++) {
        float a = vn_pos(g, i - 1), b = vn_pos(g, i);
        if (t <= b) return mix(g.ink[i - 1].xyz, g.ink[i].xyz, saturate((t - a) / max(b - a, 1e-4)));
    }
    return g.ink[n - 1].xyz;
}
/// Gradient map: paper at brightness 0, rising into the first ink at its position, then the ink gradient.
static inline float3 vn_map(constant ColorU& g, float t) {
    t = saturate(t);
    float p0 = vn_pos(g, 0);
    if (t < p0) return mix(g.paper.xyz, g.ink[0].xyz, t / max(p0, 1e-4));
    return vn_grad(g, t);
}

fragment half4 veneer_color(VOut in [[stage_in]], texture2d<half> src [[texture(0)]], constant ColorU& g [[buffer(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    float3 c = float3(src.sample(s, in.uv).rgb);
    float3 lab = vn_lab(c);
    // How much "mark" a pixel is: plain display brightness with a small black point, so dark backgrounds stay paper.
    float y = dot(c, float3(0.2126, 0.7152, 0.0722));
    float l = saturate((y - 0.04) / 0.86);
    if (g.invert > 0.5) l = 1.0 - saturate((y - 0.08) / 0.84);
    float t;
    if (g.spread > 1.5) t = l;                                  // gradient map
    else if (g.spread > 0.5) {
        float2 p = (in.uv - 0.5) * float2(g.aspect, 1.0);
        t = length(p) / (0.5 * length(float2(g.aspect, 1.0)));
    } else {
        float2 p = (in.uv - 0.5) * float2(g.aspect, 1.0);
        float ext = 0.5 * (abs(g.dir.x) * g.aspect + abs(g.dir.y));
        t = dot(p, g.dir) / (2.0 * ext) + 0.5;
    }
    float3 ink = vn_grad(g, t);
    float3 outLab;
    if (g.mode < 1.5) {
        // Recolor: ink on paper. In gradient-map mode the paper is the darkest stop.
        outLab = g.spread > 1.5 ? vn_map(g, l) : mix(g.paper.xyz, ink, l);
    } else {
        // Tint: keep the look's lightness and detail, take hue and colourfulness from the ink.
        float chroma = length(ink.yz);
        float2 hue = chroma > 1e-4 ? ink.yz / chroma : float2(0.0);
        float keep = length(lab.yz);
        outLab = float3(lab.x, hue * max(chroma * smoothstep(0.0, 0.35, lab.x), keep * 0.25));
    }
    float3 rgb = mix(c, vn_rgb(outLab), g.strength);
    return half4(half3(saturate(rgb)), 1.0h);
}
"""
