// Offline render test for Veneer looks.
// Build: swiftc -O tools/render_test.swift Sources/Looks.swift -o /tmp/render_test   (from the repo root)
// Run:   <scratch>/render_test [projectRoot] [scratchDir]
//        <scratch>/render_test [projectRoot] [scratchDir] live [idFilter]
//          -> Live (gen_*) scenes only: full-display renders (3600x2338, upscaled from captureScale
//             like the compositor does), 100% crops, t=1.3/40/100000, frame-to-frame motion, 5K timing
//             on a bgr10a2 target, and a montage at docs/live.png.
//
// Compiles Resources/Shaders.metal at runtime, renders every look (and style) over a
// desktop picture, times GPU cost, flags blank frames, writes PNGs and a contact sheet.

import Foundation
import Metal
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

struct Uniforms {
    var resolution: SIMD2<Float>
    var time: Float
    var intensity: Float
    var scale: Float
    var style: Float
    var mouse: SIMD2<Float>
}

let W = 1440, H = 900
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
let bgraInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

func makeContext(_ w: Int, _ h: Int) -> CGContext {
    CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
              space: srgb, bitmapInfo: bgraInfo)!
}

func drawText(_ ctx: CGContext, _ s: String, x: CGFloat, y: CGFloat, size: CGFloat, color: CGColor) {
    let font = CTFontCreateUIFontForLanguage(.system, size, nil)!
    let attrs: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
    ctx.textPosition = CGPoint(x: x, y: y)
    CTLineDraw(line, ctx)
}

func loadWallpaper() -> CGImage {
    let ctx = makeContext(W, H)
    let candidates = ["/System/Library/Desktop Pictures/Sonoma.heic",
                      "/System/Library/Desktop Pictures/Ventura Graphic.heic"]
    var drawn = false
    let dir = "/System/Library/Desktop Pictures"
    let all = candidates + ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
        .filter { $0.hasSuffix(".heic") || $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }
        .map { dir + "/" + $0 }
    for path in all {
        guard let srcRef = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(srcRef, 0, nil) else { continue }
        // aspect fill
        let s = max(CGFloat(W) / CGFloat(img.width), CGFloat(H) / CGFloat(img.height))
        let dw = CGFloat(img.width) * s, dh = CGFloat(img.height) * s
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: (CGFloat(W) - dw) / 2, y: (CGFloat(H) - dh) / 2, width: dw, height: dh))
        print("input: \(path)")
        drawn = true
        break
    }
    if !drawn {
        print("input: generated gradient (no desktop picture decodable)")
        let g = CGGradient(colorsSpace: srgb, colors: [CGColor(red: 0.1, green: 0.2, blue: 0.5, alpha: 1),
                                                       CGColor(red: 1, green: 0.6, blue: 0.3, alpha: 1)] as CFArray,
                           locations: [0, 1])!
        ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: W, y: H), options: [])
    }
    return ctx.makeImage()!
}

func scaled(_ img: CGImage, _ w: Int, _ h: Int) -> CGContext {
    let ctx = makeContext(w, h)
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx
}

func texture(from ctx: CGContext, device: MTLDevice) -> MTLTexture {
    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: ctx.width, height: ctx.height, mipmapped: false)
    d.usage = .shaderRead
    let t = device.makeTexture(descriptor: d)!
    t.replace(region: MTLRegionMake2D(0, 0, ctx.width, ctx.height), mipmapLevel: 0,
              withBytes: ctx.data!, bytesPerRow: ctx.bytesPerRow)
    return t
}

func image(from tex: MTLTexture) -> (CGImage, mean: Double, std: Double) {
    let w = tex.width, h = tex.height, bpr = w * 4
    var bytes = [UInt8](repeating: 0, count: bpr * h)
    tex.getBytes(&bytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    var sum = 0.0, sum2 = 0.0, n = 0.0
    var i = 0
    while i < bytes.count {
        let l = (0.0722 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.2126 * Double(bytes[i + 2])) / 255
        sum += l; sum2 += l * l; n += 1
        bytes[i + 3] = 255
        i += 4 * 7 // subsample for stats; alpha forced below
    }
    for j in stride(from: 3, to: bytes.count, by: 4) { bytes[j] = 255 }
    let mean = sum / n
    let std = sqrt(max(0, sum2 / n - mean * mean))
    let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                        space: srgb, bitmapInfo: bgraInfo)!
    return (ctx.makeImage()!, mean, std)
}

func meanAbsDiff(_ a: CGImage, _ b: CGImage) -> Double {
    let w = 160, h = 100
    let ca = scaled(a, w, h), cb = scaled(b, w, h)
    let pa = ca.data!.assumingMemoryBound(to: UInt8.self), pb = cb.data!.assumingMemoryBound(to: UInt8.self)
    var s = 0.0
    for y in 0..<h { for x in 0..<w * 4 {
        s += abs(Double(pa[y * ca.bytesPerRow + x]) - Double(pb[y * cb.bytesPerRow + x]))
    } }
    return s / Double(w * h * 4) / 255
}

func writePNG(_ img: CGImage, _ path: String) {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dst = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dst, img, nil)
    CGImageDestinationFinalize(dst)
}

@main
struct RenderTest {
    static func main() {
        let args = CommandLine.arguments
        let root = args.count > 1 ? args[1] : FileManager.default.currentDirectoryPath
        let scratch = args.count > 2 ? args[2] : NSTemporaryDirectory() + "veneer-render-test"
        try? FileManager.default.createDirectory(atPath: scratch + "/out", withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: root + "/docs", withIntermediateDirectories: true)

        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            print("FATAL: no Metal device"); exit(1)
        }
        print("device: \(device.name)")
        if args.count > 5 && args[3] == "bench" {     // bench <function> <scale>: 5K GPU ms for any fragment fn
            let lib = compileLibrary(device, root)
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = lib.makeFunction(name: "vtx"); pd.fragmentFunction = lib.makeFunction(name: args[4])
            pd.colorAttachments[0].pixelFormat = .bgr10a2Unorm
            let ps = try! device.makeRenderPipelineState(descriptor: pd)
            let sc = Double(args[5])!
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: Int(5120 * sc), height: Int(2880 * sc), mipmapped: false)
            d.usage = [.renderTarget]; d.storageMode = .private
            let tgt = device.makeTexture(descriptor: d)!
            let dm = device.makeTexture(descriptor: MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false))!
            var best = Double.infinity
            for r in 0..<8 {
                var uni = Uniforms(resolution: SIMD2(Float(tgt.width), Float(tgt.height)), time: 40, intensity: 0.75, scale: 2, style: 0, mouse: .zero)
                let cb = queue.makeCommandBuffer()!
                for _ in 0..<20 {
                    let rp = MTLRenderPassDescriptor()
                    rp.colorAttachments[0].texture = tgt; rp.colorAttachments[0].loadAction = .dontCare
                    let enc = cb.makeRenderCommandEncoder(descriptor: rp)!
                    enc.setRenderPipelineState(ps); enc.setFragmentTexture(dm, index: 0)
                    enc.setFragmentBytes(&uni, length: MemoryLayout<Uniforms>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); enc.endEncoding()
                }
                cb.commit(); cb.waitUntilCompleted()
                if r > 1 { best = min(best, (cb.gpuEndTime - cb.gpuStartTime) * 1000 / 20) }
            }
            print(String(format: "%@ @%.2f: %.3f ms", args[4], sc, best))
            // also dump a 1800x1169 image of it (t = 40)
            let pd8 = MTLRenderPipelineDescriptor()
            pd8.vertexFunction = pd.vertexFunction; pd8.fragmentFunction = pd.fragmentFunction
            pd8.colorAttachments[0].pixelFormat = .bgra8Unorm
            let ps8 = try! device.makeRenderPipelineState(descriptor: pd8)
            let d8 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1800, height: 1169, mipmapped: false)
            d8.usage = [.renderTarget]; d8.storageMode = .shared
            let t8 = device.makeTexture(descriptor: d8)!
            var uni = Uniforms(resolution: SIMD2(1800, 1169), time: 40, intensity: 0.75, scale: 1, style: 0, mouse: .zero)
            let cb = queue.makeCommandBuffer()!
            let rp = MTLRenderPassDescriptor(); rp.colorAttachments[0].texture = t8
            let enc = cb.makeRenderCommandEncoder(descriptor: rp)!
            enc.setRenderPipelineState(ps8); enc.setFragmentTexture(dm, index: 0)
            enc.setFragmentBytes(&uni, length: MemoryLayout<Uniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3); enc.endEncoding()
            cb.commit(); cb.waitUntilCompleted()
            writePNG(image(from: t8).0, "\(scratch)/bench_\(args[4]).png")
            return
        }
        if args.count > 3 && args[3] == "live" {
            runLive(device: device, queue: queue, root: root, scratch: scratch, filter: args.count > 4 ? args[4] : nil)
            return
        }

        // 1. compile
        let srcPath = root + "/Resources/Shaders.metal"
        guard let source = try? String(contentsOfFile: srcPath, encoding: .utf8) else {
            print("FATAL: cannot read \(srcPath)"); exit(1)
        }
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var library: MTLLibrary?
        nonisolated(unsafe) var compileError: Error?
        let t0 = Date()
        device.makeLibrary(source: source, options: MTLCompileOptions()) { lib, err in
            library = lib; compileError = err; sem.signal()
        }
        sem.wait()
        print(String(format: "compile time: %.0f ms", Date().timeIntervalSince(t0) * 1000))
        if let e = compileError {
            print(library == nil ? "COMPILE ERRORS:" : "COMPILE WARNINGS:")
            print((e as NSError).localizedDescription)
        }
        guard let lib = library else { exit(1) }

        // check manifest vs library
        let fnNames = Set(lib.functionNames)
        var problems: [String] = []
        for l in allLooks where !fnNames.contains("fx_" + l.id) { problems.append("missing fx_\(l.id)") }
        let ids = Set(allLooks.map { "fx_" + $0.id })
        for f in fnNames where f.hasPrefix("fx_") && !ids.contains(f) { problems.append("unlisted shader \(f)") }

        // 2. input
        let input = loadWallpaper()
        writePNG(input, scratch + "/out/_input.png")
        let dummy: MTLTexture = {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
            let t = device.makeTexture(descriptor: d)!
            var px: [UInt8] = [0, 0, 0, 255]
            t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
            return t
        }()

        let vfn = lib.makeFunction(name: "vtx")!
        var tiles: [(CGImage, String)] = [(input, "input")]
        var rows: [String] = []

        for look in allLooks {
            guard let ffn = lib.makeFunction(name: "fx_" + look.id) else { continue }
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = vfn
            pd.fragmentFunction = ffn
            pd.colorAttachments[0].pixelFormat = .bgra8Unorm
            let ps: MTLRenderPipelineState
            do { ps = try device.makeRenderPipelineState(descriptor: pd) } catch {
                problems.append("\(look.id): pipeline error \(error)"); continue
            }
            let isGen = look.id.hasPrefix("gen_")
            // gen_* render at captureScale; photo looks sample a captureScale canvas and render full size
            let ow = isGen ? max(1, Int((Double(W) * look.captureScale).rounded())) : W
            let oh = isGen ? max(1, Int((Double(H) * look.captureScale).rounded())) : H
            let srcTex: MTLTexture
            if isGen { srcTex = dummy } else {
                let sw = max(1, Int((Double(W) * look.captureScale).rounded()))
                let sh = max(1, Int((Double(H) * look.captureScale).rounded()))
                srcTex = texture(from: scaled(input, sw, sh), device: device)
            }
            let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: ow, height: oh, mipmapped: false)
            od.usage = [.renderTarget, .shaderRead]
            od.storageMode = .shared
            let out = device.makeTexture(descriptor: od)!
            let backing: Float = isGen ? Float(2.0 * look.captureScale) : 2.0

            // separate 5K-sized targets for timing (no extrapolation of fixed per-pass overhead)
            let tw5 = isGen ? Int(5120 * look.captureScale) : 5120, th5 = isGen ? Int(2880 * look.captureScale) : 2880
            let od5 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: tw5, height: th5, mipmapped: false)
            od5.usage = [.renderTarget]
            od5.storageMode = .private
            let out5 = device.makeTexture(descriptor: od5)!
            let src5: MTLTexture = isGen ? dummy : texture(from: scaled(input, max(1, Int(5120 * look.captureScale)),
                                                                          max(1, Int(2880 * look.captureScale))), device: device)

            func render(style: Int, time: Float, passes: Int, big: Bool = false) -> Double {
                let (rw, rh) = big ? (tw5, th5) : (ow, oh)
                let target = big ? out5 : out
                let stex = big ? src5 : srcTex
                var uni = Uniforms(resolution: SIMD2(Float(rw), Float(rh)), time: time, intensity: 0.75,
                                   scale: backing, style: Float(style), mouse: SIMD2(Float(ow) / 2, Float(oh) / 2))
                let cb = queue.makeCommandBuffer()!
                for _ in 0..<passes {
                    let rp = MTLRenderPassDescriptor()
                    rp.colorAttachments[0].texture = target
                    rp.colorAttachments[0].loadAction = .dontCare
                    rp.colorAttachments[0].storeAction = .store
                    let enc = cb.makeRenderCommandEncoder(descriptor: rp)!
                    enc.setRenderPipelineState(ps)
                    enc.setFragmentTexture(stex, index: 0)
                    enc.setFragmentBytes(&uni, length: MemoryLayout<Uniforms>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                }
                cb.commit()
                cb.waitUntilCompleted()
                if let e = cb.error { problems.append("\(look.id): GPU error \(e)") }
                return (cb.gpuEndTime - cb.gpuStartTime) * 1000 / Double(passes)
            }

            // timing (style 0): warm up, then best of 3 batches of 20
            _ = render(style: 0, time: 1.3, passes: 120, big: true)
            var best = Double.infinity
            for _ in 0..<5 { best = min(best, render(style: 0, time: 1.3, passes: 20, big: true)) }

            let styleCount = max(1, look.styles.count)
            var flags: [String] = []
            for s in 0..<styleCount {
                _ = render(style: s, time: 1.3, passes: 1)
                let (img, mean, std) = image(from: out)
                let label = look.styles.isEmpty ? look.name : "\(look.name) / \(look.styles[s])"
                let file = look.styles.isEmpty ? look.id : "\(look.id)_\(s)"
                writePNG(img, "\(scratch)/out/\(file).png")
                tiles.append((img, label))
                if std < 0.02 { flags.append("LOW-VARIANCE(\(file) std=\(String(format: "%.3f", std)))") }
                if mean < 0.02 || mean > 0.98 { flags.append("BLANK?(\(file) mean=\(String(format: "%.3f", mean)))") }
                if s == 0 && (isGen || look.animated) {
                    _ = render(style: 0, time: isGen ? 31.3 : 4.3, passes: 1)
                    let (img2, _, _) = image(from: out)
                    let d = meanAbsDiff(img, img2)
                    if isGen {
                        writePNG(img2, "\(scratch)/out/\(file)_t31.png")
                        tiles.append((img2, "\(label) t=31s"))
                    }
                    if d < 0.0005 { flags.append("NOT-ANIMATING(diff=\(String(format: "%.4f", d)))") }
                    else { flags.append(String(format: "anim diff %.3f", d)) }
                }
            }
            let px = "\(tw5)x\(th5)"
            func pad(_ s: String, _ n: Int) -> String { s.padding(toLength: max(n, s.count), withPad: " ", startingAt: 0) }
            rows.append(pad(look.id, 19) + pad(look.category, 14) + pad(String(format: "%.3g", look.captureScale), 7)
                        + pad(px, 11) + String(format: "%8.3f   ", best)
                        + flags.joined(separator: " "))
        }

        print("\nid                 category      scale  5K target  ms/frame  notes")
        print("(GPU time per frame on a 5120x2880 screen; gen_* rendered at captureScale, photo looks at full res)")
        print(String(repeating: "-", count: 100))
        rows.forEach { print($0) }
        if problems.isEmpty { print("\nmanifest/pipeline: OK (\(allLooks.count) looks)") }
        else { print("\nPROBLEMS:"); problems.forEach { print("  " + $0) } }

        // 5. contact sheet
        let tw = 360, th = 225, lh = 24, cols = 6
        let rowsN = (tiles.count + cols - 1) / cols
        let sw = tw * cols, sh = (th + lh) * rowsN
        let sheet = makeContext(sw, sh)
        sheet.setFillColor(CGColor(gray: 0.1, alpha: 1))
        sheet.fill(CGRect(x: 0, y: 0, width: sw, height: sh))
        sheet.interpolationQuality = .high
        for (i, (img, label)) in tiles.enumerated() {
            let cx = (i % cols) * tw
            let top = (i / cols) * (th + lh)
            let y = sh - top - th - lh
            sheet.draw(img, in: CGRect(x: cx, y: y + lh, width: tw, height: th))
            drawText(sheet, label, x: CGFloat(cx + 6), y: CGFloat(y + 7), size: 13, color: CGColor(gray: 0.92, alpha: 1))
        }
        let sheetPath = root + "/docs/looks.png"
        writePNG(sheet.makeImage()!, sheetPath)
        print("contact sheet: \(sheetPath)")
        print("full-size renders: \(scratch)/out/")
    }
}

// MARK: - Live scene verification

func compileLibrary(_ device: MTLDevice, _ root: String) -> MTLLibrary {
    let srcPath = ProcessInfo.processInfo.environment["VENEER_SHADERS"] ?? root + "/Resources/Shaders.metal"
    guard let source = try? String(contentsOfFile: srcPath, encoding: .utf8) else {
        print("FATAL: cannot read \(srcPath)"); exit(1)
    }
    do { return try device.makeLibrary(source: source, options: MTLCompileOptions()) } catch {
        print("COMPILE ERRORS:\n\((error as NSError).localizedDescription)"); exit(1)
    }
}

func cropImage(_ img: CGImage, x: Int, y: Int, w: Int, h: Int) -> CGImage { img.cropping(to: CGRect(x: x, y: y, width: w, height: h))! }

func resample(_ img: CGImage, _ w: Int, _ h: Int, _ q: CGInterpolationQuality) -> CGImage {
    let ctx = makeContext(w, h)
    ctx.interpolationQuality = q
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return ctx.makeImage()!
}

func pixelDiff(_ a: MTLTexture, _ b: [UInt8]) -> (mean: Double, max: Double, bytes: [UInt8]) {
    let w = a.width, h = a.height, bpr = w * 4
    var bytes = [UInt8](repeating: 0, count: bpr * h)
    a.getBytes(&bytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
    if b.isEmpty { return (0, 0, bytes) }
    var s = 0.0, m = 0.0
    var i = 0
    while i < bytes.count { let d = abs(Double(bytes[i]) - Double(b[i])); s += d; m = max(m, d); i += 1; if i % 4 == 3 { i += 1 } }
    return (s / Double(w * h * 3) / 255, m / 255, bytes)
}

func runLive(device: MTLDevice, queue: MTLCommandQueue, root: String, scratch: String, filter: String?) {
    let lib = compileLibrary(device, root)
    let out = scratch + "/live"
    try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
    let dummy: MTLTexture = {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        return device.makeTexture(descriptor: d)!
    }()
    let vfn = lib.makeFunction(name: "vtx")!
    let DW = 3600, DH = 2338
    var tiles: [(CGImage, String)] = []
    var rows: [String] = []
    for look in allLooks where look.id.hasPrefix("gen_") {
        if let f = filter, !look.id.contains(f) { continue }
        guard let ffn = lib.makeFunction(name: "fx_" + look.id) else { print("missing fx_\(look.id)"); continue }
        func pipe(_ pf: MTLPixelFormat) -> MTLRenderPipelineState {
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction = vfn; pd.fragmentFunction = ffn
            pd.colorAttachments[0].pixelFormat = pf
            return try! device.makeRenderPipelineState(descriptor: pd)
        }
        let ps8 = pipe(.bgra8Unorm), ps10 = pipe(.bgr10a2Unorm)
        let cs = look.captureScale
        let rw = Int((Double(DW) * cs).rounded()), rh = Int((Double(DH) * cs).rounded())
        let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: rw, height: rh, mipmapped: false)
        od.usage = [.renderTarget, .shaderRead]; od.storageMode = .shared
        let tex = device.makeTexture(descriptor: od)!
        let tw5 = Int(5120 * cs), th5 = Int(2880 * cs)
        let od5 = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgr10a2Unorm, width: tw5, height: th5, mipmapped: false)
        od5.usage = [.renderTarget]; od5.storageMode = .private
        let tex5 = device.makeTexture(descriptor: od5)!

        func render(_ ps: MTLRenderPipelineState, _ target: MTLTexture, style: Int, time: Float, passes: Int) -> Double {
            var uni = Uniforms(resolution: SIMD2(Float(target.width), Float(target.height)), time: time, intensity: 0.75,
                               scale: Float(2.0 * cs), style: Float(style), mouse: .zero)
            let cb = queue.makeCommandBuffer()!
            for _ in 0..<passes {
                let rp = MTLRenderPassDescriptor()
                rp.colorAttachments[0].texture = target
                rp.colorAttachments[0].loadAction = .dontCare
                rp.colorAttachments[0].storeAction = .store
                let enc = cb.makeRenderCommandEncoder(descriptor: rp)!
                enc.setRenderPipelineState(ps)
                enc.setFragmentTexture(dummy, index: 0)
                enc.setFragmentBytes(&uni, length: MemoryLayout<Uniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
            }
            cb.commit(); cb.waitUntilCompleted()
            if let e = cb.error { print("\(look.id): GPU error \(e)") }
            return (cb.gpuEndTime - cb.gpuStartTime) * 1000 / Double(passes)
        }
        let nStyles = max(1, look.styles.count)
        var worst = 0.0
        for s in 0..<nStyles {
            _ = render(ps10, tex5, style: s, time: 40, passes: 30)
            var best = Double.infinity
            for _ in 0..<5 { best = min(best, render(ps10, tex5, style: s, time: 40 + Float(s), passes: 15)) }
            worst = max(worst, best)
        }
        var notes: [String] = []
        for s in 0..<nStyles {
            let name = look.styles.isEmpty ? look.id : "\(look.id)_\(s)"
            let label = look.styles.isEmpty ? look.name : "\(look.name) / \(look.styles[s])"
            for time: Float in [1.3, 40, 100000] {
                _ = render(ps8, tex, style: s, time: time, passes: 1)
                let (img, _, _) = image(from: tex)
                let full = resample(img, DW, DH, .low)              // compositor-style bilinear upscale
                let tag = time == 1.3 ? "t1" : (time == 40 ? "t40" : "t100k")
                writePNG(resample(full, 1800, 1169, .high), "\(out)/\(name)_\(tag).png")
                if time == 40 {
                    writePNG(cropImage(full, x: DW / 2 - 400, y: DH / 2 - 250, w: 800, h: 500), "\(out)/\(name)_crop_c.png")
                    writePNG(cropImage(full, x: 0, y: DH - 500, w: 800, h: 500), "\(out)/\(name)_crop_bl.png")
                    writePNG(cropImage(full, x: DW - 800, y: 0, w: 800, h: 500), "\(out)/\(name)_crop_tr.png")
                    tiles.append((resample(full, 600, 390, .high), label))
                }
            }
            // frame-to-frame motion at 30 fps, early and late
            for t0: Float in [40, 100000] {
                _ = render(ps8, tex, style: s, time: t0, passes: 1)
                let a = pixelDiff(tex, [])
                _ = render(ps8, tex, style: s, time: t0 + 1.0 / 30.0, passes: 1)
                let d = pixelDiff(tex, a.bytes)
                notes.append(String(format: "s%d@%@ d=%.5f max=%.3f", s, t0 == 40 ? "40" : "1e5", d.mean, d.max))
            }
        }
        rows.append(look.id.padding(toLength: 19, withPad: " ", startingAt: 0) + String(format: "%5.2f  %5dx%-5d %7.3f ms   ", cs, tw5, th5, worst) + notes.joined(separator: "  "))
    }
    print("\nid                 scale  5K target    ms/frame (worst style, bgr10a2)   motion per 1/30 s (mean, max abs diff)")
    rows.forEach { print($0) }
    if filter == nil && !tiles.isEmpty {
        let tw = 600, th = 390, lh = 26, cols = 3
        let rowsN = (tiles.count + cols - 1) / cols
        let sw = tw * cols, sh = (th + lh) * rowsN
        let sheet = makeContext(sw, sh)
        sheet.setFillColor(CGColor(gray: 0.08, alpha: 1)); sheet.fill(CGRect(x: 0, y: 0, width: sw, height: sh))
        for (i, (img, label)) in tiles.enumerated() {
            let cx = (i % cols) * tw, top = (i / cols) * (th + lh), y = sh - top - th - lh
            sheet.draw(img, in: CGRect(x: cx, y: y + lh, width: tw, height: th))
            drawText(sheet, label, x: CGFloat(cx + 8), y: CGFloat(y + 8), size: 14, color: CGColor(gray: 0.92, alpha: 1))
        }
        writePNG(sheet.makeImage()!, root + "/docs/live.png")
        print("montage: \(root)/docs/live.png")
    }
    print("renders: \(out)/")
}
