// Offline check of the colour pass: renders looks × colour settings on an image into one PNG grid.
// swiftc -O Sources/{Engine,Looks,Color,Spaces}.swift tools/colortest/main.swift -o <out>; <out> <image> <out.png>
import AppKit
let args = CommandLine.arguments
try! GPU.shared.loadLibrary(at: URL(fileURLWithPath: "Resources/Shaders.metal"))
guard case .image(let img) = Media.load(URL(fileURLWithPath: args[1]), fill: CGSize(width: 1800, height: 1169)) else { fatalError("no image") }
func L(_ id: String) -> Look { allLooks.first { $0.id == id }! }
func cs(_ m: ColorSettings.Mode, _ ink: [UInt32], paper: UInt32 = 0x050607, spread: ColorSettings.Spread = .linear, angle: Double = 0, invert: Bool = false) -> ColorSettings {
    var c = ColorSettings(); c.mode = m; c.ink = ink.map { RGB(hex: $0) }; c.paper = RGB(hex: paper); c.spread = spread; c.angle = angle; c.invert = invert; return c
}
func at(_ c: ColorSettings, _ p: [Double]) -> ColorSettings { var c = c; c.pos = p; return c }
let cases: [(String, String, ColorSettings)] = [
    ("ascii", "vapor, even", cs(.recolor, [0xFF71CE, 0x01CDFE, 0x05FFA1])),
    ("ascii", "vapor, squeezed left (0, .15, .3)", at(cs(.recolor, [0xFF71CE, 0x01CDFE, 0x05FFA1]), [0, 0.15, 0.3])),
    ("ascii", "5 stops", cs(.recolor, [0xFF3B30, 0xFFB000, 0x33FF66, 0x2F7BFF, 0xA66CFF])),
    ("crt", "fire map, even", cs(.recolor, [0xD31027, 0xFF7A00, 0xFFE259], spread: .brightness)),
    ("crt", "fire map, late (.6, .8, 1)", at(cs(.recolor, [0xD31027, 0xFF7A00, 0xFFE259], spread: .brightness), [0.6, 0.8, 1])),
    ("halftone", "sunset radial (.4, .6)", at(cs(.recolor, [0xFFC371, 0xFF5F6D], spread: .radial), [0.4, 0.6])),
]
let W = 900, H = 584
var items: [Settings] = []
var out: [CGImage] = []
for (id, _, c) in cases {
    var s = Settings(look: L(id), intensity: 0.75, style: 0, fps: 30); s.color = c
    out.append(GPU.shared.thumbnails(of: img, [s], width: W, height: H, backing: 2)[id]!)
}
let cols = 3, rows = (cases.count + 2) / 3
let ctx = CGContext(data: nil, width: W * cols, height: (H + 40) * rows, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.setFillColor(NSColor.white.cgColor); ctx.fill(CGRect(x: 0, y: 0, width: W * cols, height: (H + 40) * rows))
NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
for (i, im) in out.enumerated() {
    let x = (i % cols) * W, y = (rows - 1 - i / cols) * (H + 40)
    ctx.draw(im, in: CGRect(x: x, y: y, width: W, height: H))
    ("\(cases[i].0) — \(cases[i].1)" as NSString).draw(at: NSPoint(x: x + 10, y: y + H + 10), withAttributes: [.font: NSFont.systemFont(ofSize: 22, weight: .medium)])
}
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: args[2]) as CFURL, "public.png" as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
print("ok")
