// Draws Veneer's app icon and writes an .iconset. Usage: icon <out.iconset>
//
// The picture: a sunset "wallpaper" (sky, sun, hills) with a glass "coat" laid over the right half,
// which re-renders the same scene as a halftone. The split runs through the sun, so the before/after
// reads even at 16px. Shape follows the macOS grid: an 824/1024 continuous-corner body, centred,
// with a soft shadow inside the canvas.
import AppKit

let cs = CGColorSpace(name: CGColorSpace.displayP3)!
func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r, g, b, a])!
}
func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: cs, colors: stops.map { $0.1 } as CFArray, locations: stops.map { $0.0 })!
}
func context(_ px: Int) -> CGContext {
    CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4, space: cs,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

/// Continuous-curvature rounded rect: each corner is a quarter superellipse spanning 1.528·r along
/// the edges (the extent of Apple's smooth corner), so curvature eases in from the straight sides.
func squircle(_ rect: CGRect, radius r: CGFloat) -> CGPath {
    let e = min(1.528 * r, rect.width / 2), n: CGFloat = 3.3, steps = 48
    let p = CGMutablePath()
    // corner centres (inset by e) and the quadrant each corner faces
    let corners: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (rect.maxX - e, rect.maxY - e, 1, 1), (rect.minX + e, rect.maxY - e, -1, 1),
        (rect.minX + e, rect.minY + e, -1, -1), (rect.maxX - e, rect.minY + e, 1, -1),
    ]
    for (i, (cx, cy, sx, sy)) in corners.enumerated() {
        for k in 0...steps {
            // sweep each quadrant counter-clockwise
            var t = CGFloat(k) / CGFloat(steps) * .pi / 2
            if i % 2 == 1 { t = .pi / 2 - t }
            let c = cos(t), s = sin(t)
            let x = cx + sx * e * pow(c, 2 / n), y = cy + sy * e * pow(s, 2 / n)
            let pt = CGPoint(x: x, y: y)
            if i == 0 && k == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
    }
    p.closeSubpath()
    return p
}

struct Geometry {
    let s: CGFloat
    var body: CGRect { CGRect(x: s * 100 / 1024, y: s * 100 / 1024, width: s * 824 / 1024, height: s * 824 / 1024) }
    var radius: CGFloat { s * 185 / 1024 }
    var sun: CGPoint { CGPoint(x: s * 0.5, y: s * 0.53) }
    var sunR: CGFloat { s * 0.235 }
    var splitX: CGFloat { s * 0.5 }
}

/// The uncoated scene, full canvas (clipped later).
func drawScene(_ ctx: CGContext, _ g: Geometry, rims: Bool = true) {
    let s = g.s
    ctx.drawLinearGradient(gradient([
        (0.00, rgb(0.98, 0.52, 0.38)),
        (0.30, rgb(0.86, 0.28, 0.52)),
        (0.62, rgb(0.38, 0.16, 0.56)),
        (1.00, rgb(0.11, 0.09, 0.32)),
    ]), start: CGPoint(x: 0, y: s * 0.28), end: CGPoint(x: 0, y: s * 0.92), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // sun glow
    ctx.drawRadialGradient(gradient([(0, rgb(1.0, 0.62, 0.45, 0.22)), (1, rgb(1.0, 0.55, 0.45, 0))]),
                           startCenter: g.sun, startRadius: g.sunR * 0.9, endCenter: g.sun, endRadius: g.sunR * 1.9, options: [])
    // sun
    ctx.saveGState()
    ctx.addEllipse(in: CGRect(x: g.sun.x - g.sunR, y: g.sun.y - g.sunR, width: g.sunR * 2, height: g.sunR * 2)); ctx.clip()
    ctx.drawLinearGradient(gradient([(0, rgb(1.0, 0.42, 0.36)), (0.55, rgb(1.0, 0.72, 0.36)), (1, rgb(1.0, 0.93, 0.58))]),
                           start: CGPoint(x: 0, y: g.sun.y - g.sunR), end: CGPoint(x: 0, y: g.sun.y + g.sunR), options: [])
    ctx.restoreGState()
    // hills: back then front
    func hill(_ base: CGFloat, _ amp: CGFloat, _ phase: CGFloat, _ freq: CGFloat, _ top: CGColor, _ bottom: CGColor, rim: CGFloat) {
        let p = CGMutablePath(); p.move(to: CGPoint(x: 0, y: 0))
        for i in 0...128 {
            let x = s * CGFloat(i) / 128, u = x / s
            p.addLine(to: CGPoint(x: x, y: s * (base + amp * sin(u * freq * .pi + phase))))
        }
        p.addLine(to: CGPoint(x: s, y: 0)); p.closeSubpath()
        ctx.saveGState(); ctx.addPath(p); ctx.clip()
        ctx.drawLinearGradient(gradient([(0, bottom), (1, top)]), start: CGPoint(x: 0, y: s * 0.1), end: CGPoint(x: 0, y: s * (base + amp)), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        // sunlit rim along the ridge
        if rims { ctx.addPath(p); ctx.setLineWidth(s * 7 / 1024); ctx.setStrokeColor(rgb(1.0, 0.62, 0.55, rim)); ctx.strokePath() }
        ctx.restoreGState()
    }
    hill(0.40, 0.04, 0.6, 1.6, rgb(0.52, 0.16, 0.46), rgb(0.30, 0.09, 0.34), rim: 0.55)
    hill(0.30, 0.05, 3.4, 1.3, rgb(0.20, 0.08, 0.30), rgb(0.08, 0.05, 0.16), rim: 0.25)
}

func draw(_ px: Int) -> CGImage {
    let s = CGFloat(px), g = Geometry(s: s)
    let body = squircle(g.body, radius: g.radius)

    // 1. scene into its own bitmap so the coat can sample it
    let scene: CGImage = { let c = context(px); drawScene(c, g); return c.makeImage()! }()
    // the coat samples a rim-less copy so no dot lands on a thin highlight line
    let sampleCtx = context(px); drawScene(sampleCtx, g, rims: false)
    let data = sampleCtx.data!.assumingMemoryBound(to: UInt8.self)
    func sample(_ x: CGFloat, _ y: CGFloat) -> (CGFloat, CGFloat, CGFloat) {
        let ix = min(px - 1, max(0, Int(x))), iy = min(px - 1, max(0, px - 1 - Int(y)))
        let o = (iy * px + ix) * 4
        return (CGFloat(data[o]) / 255, CGFloat(data[o + 1]) / 255, CGFloat(data[o + 2]) / 255)
    }

    let ctx = context(px)
    // 2. shadow, kept inside the canvas
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 10 / 1024), blur: s * 22 / 1024, color: rgb(0, 0, 0, 0.30))
    ctx.addPath(body); ctx.setFillColor(rgb(0.1, 0.08, 0.2)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState(); ctx.addPath(body); ctx.clip()
    ctx.draw(scene, in: CGRect(x: 0, y: 0, width: s, height: s))

    // 3. the coat: right half re-rendered as a halftone (or chunky pixels when tiny) on dark ink
    let coat = CGRect(x: g.splitX, y: 0, width: s - g.splitX, height: s)
    let small = px <= 32
    ctx.saveGState(); ctx.clip(to: coat)
    ctx.setFillColor(rgb(0.09, 0.06, 0.16)); ctx.fill(coat)
    if small {
        // pixelate on the device grid so blocks stay crisp
        let cell = max(2, s / 8)
        var y: CGFloat = 0
        while y < s {
            var x = g.splitX
            while x < s {
                let (r, gg, b) = sample(x + cell / 2, y + cell / 2)
                ctx.setFillColor(rgb(r, gg, b)); ctx.fill(CGRect(x: x, y: y, width: cell, height: cell))
                x += cell
            }
            y += cell
        }
    } else {
        // triangular (offset-row) halftone lattice; one row passes through the sun's centre
        let cell = g.body.width / 14, rowH = cell * 0.866
        var row = Int((-g.sun.y / rowH).rounded(.down))
        while CGFloat(row) * rowH + g.sun.y < s + cell {
            let y = g.sun.y + CGFloat(row) * rowH
            var x = g.splitX + (row & 1 == 0 ? cell * 0.55 : cell * 1.05)
            while x < s + cell {
                // point-sample so dots keep pure colours (no muddy blends at the sun's rim)
                let (r, gg, b) = sample(x, y)
                let lum = 0.3 * r + 0.59 * gg + 0.11 * b
                let d = cell * min(0.96, 0.24 + 0.82 * pow(lum, 1.3))
                ctx.setFillColor(rgb(min(1, r * 1.1), min(1, gg * 1.1), min(1, b * 1.1)))
                ctx.fillEllipse(in: CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d))
                x += cell
            }
            row += 1
        }
    }
    // glass sheen so the coat reads as a layer
    ctx.drawLinearGradient(gradient([(0, rgb(1, 1, 1, 0.13)), (0.5, rgb(1, 1, 1, 0.0))]),
                           start: CGPoint(x: 0, y: g.body.maxY), end: CGPoint(x: 0, y: g.body.minY), options: [])
    ctx.restoreGState()

    // 4. the coat's edge: a tight shadow cast onto the scene, then a bright glass bevel
    let edge = max(1, (s * 5 / 1024).rounded())
    if !small {
        let w = s * 0.022
        ctx.drawLinearGradient(gradient([(0, rgb(0.04, 0.0, 0.10, 0)), (1, rgb(0.04, 0.0, 0.10, 0.30))]),
                               start: CGPoint(x: g.splitX - w, y: 0), end: CGPoint(x: g.splitX, y: 0), options: [])
    }
    ctx.saveGState(); ctx.clip(to: CGRect(x: g.splitX - edge / 2, y: 0, width: edge, height: s))
    ctx.drawLinearGradient(gradient([(0, rgb(1, 1, 1, small ? 0.45 : 0.55)), (0.6, rgb(1, 1, 1, small ? 0.75 : 1)), (1, rgb(1, 1, 1, small ? 0.6 : 0.8))]),
                           start: CGPoint(x: 0, y: g.body.minY), end: CGPoint(x: 0, y: g.body.maxY), options: [])
    ctx.restoreGState()

    // 5. inner rim light: brighter along the top, fading down
    ctx.saveGState()
    ctx.addPath(body); ctx.setLineWidth(max(1, s * 5 / 1024)); ctx.replacePathWithStrokedPath(); ctx.clip()
    ctx.drawLinearGradient(gradient([(0, rgb(1, 1, 1, 0.04)), (1, rgb(1, 1, 1, 0.32))]),
                           start: CGPoint(x: 0, y: g.body.minY), end: CGPoint(x: 0, y: g.body.maxY), options: [])
    ctx.restoreGState()
    ctx.restoreGState()
    return ctx.makeImage()!
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    let d = CGImageDestinationCreateWithURL(out.appendingPathComponent("icon_\(name).png") as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, draw(px), nil); CGImageDestinationFinalize(d)
}
print("ok")
