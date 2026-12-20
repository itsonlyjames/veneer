import AppKit
import AVFoundation
import Metal
import QuartzCore
import CoreVideo
import UniformTypeIdentifiers

/// Must match `struct Uniforms` in Shaders.metal (32 bytes).
struct Uniforms {
    var resolution: SIMD2<Float>
    var time: Float
    var intensity: Float
    var scale: Float
    var style: Float
    var mouse: SIMD2<Float>
}

/// Aspect-fill pass: draws any source (image or video frame) into the screen-shaped canvas.
private let fitShader = """
struct FitU { float2 offset; float2 scale; };
fragment half4 veneer_fit(VOut in [[stage_in]], texture2d<half> src [[texture(0)]], constant FitU& f [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return half4(src.sample(s, f.offset + in.uv * f.scale).rgb, 1.0h);
}
"""

extension Look {
    var isGenerative: Bool { id.hasPrefix("gen_") }
}

struct Settings {
    var look: Look
    var intensity: Float
    var style: Int
    var fps: Int
    var color = ColorSettings()
}

enum Media {
    case image(CGImage)
    case video(URL)
    case none

    var isVideo: Bool { if case .video = self { return true }; return false }

    /// `fill`: decode no larger than needed to aspect-fill this many pixels (ImageIO downsamples while decoding).
    static func load(_ url: URL, fill: CGSize? = nil) -> Media {
        if let t = UTType(filenameExtension: url.pathExtension), t.conforms(to: .movie) || t.conforms(to: .audiovisualContent) {
            return .video(url)
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return .none }
        let idx = CGImageSourceGetPrimaryImageIndex(src)
        if let fill, let p = CGImageSourceCopyPropertiesAtIndex(src, idx, nil) as? [CFString: Any],
           var iw = (p[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue, var ih = (p[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue {
            if let o = (p[kCGImagePropertyOrientation] as? NSNumber)?.intValue, o >= 5 { swap(&iw, &ih) }
            let k = max(fill.width / iw, fill.height / ih)
            if k < 1, let t = CGImageSourceCreateThumbnailAtIndex(src, idx, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(ceil(max(iw, ih) * k)), kCGImageSourceShouldCacheImmediately: true,
            ] as CFDictionary) { return .image(t) }
        }
        guard let img = CGImageSourceCreateImageAtIndex(src, idx, nil) else { return .none }
        return .image(img)
    }
}

struct SourceImage { let texture: MTLTexture; let space: CGColorSpace }

/// Shared GPU state: one device, one library, lazily built pipelines.
final class GPU {
    static let shared = GPU()
    let device: MTLDevice
    let queue: MTLCommandQueue
    private var library: MTLLibrary?
    private var pipelines: [String: MTLRenderPipelineState] = [:]
    private let lock = NSLock()
    private var sources: [String: SourceImage] = [:]
    private let sourceLock = NSLock()
    private(set) lazy var dummy: MTLTexture = {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        let t = device.makeTexture(descriptor: d)!
        var px: UInt32 = 0xFF000000
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        return t
    }()

    private init() {
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
    }

    func loadLibrary(at path: URL? = nil) throws {
        guard let url = path ?? Bundle.main.url(forResource: "Shaders", withExtension: "metal") else {
            throw NSError(domain: "Veneer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Shaders.metal missing from bundle"])
        }
        let src = try String(contentsOf: url, encoding: .utf8) + "\n" + fitShader + "\n" + colorShader
        let opts = MTLCompileOptions()
        if #available(macOS 15.0, *) { opts.mathMode = .fast } else { opts.fastMathEnabled = true }
        library = try device.makeLibrary(source: src, options: opts)
    }

    func pipeline(_ fn: String, format: MTLPixelFormat = .bgra8Unorm) -> MTLRenderPipelineState? {
        lock.lock(); defer { lock.unlock() }
        let key = "\(fn)#\(format.rawValue)"
        if let p = pipelines[key] { return p }
        guard let lib = library, let v = lib.makeFunction(name: "vtx"), let f = lib.makeFunction(name: fn) else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = v
        d.fragmentFunction = f
        d.colorAttachments[0].pixelFormat = format
        let p = try? device.makeRenderPipelineState(descriptor: d)
        pipelines[key] = p
        return p
    }

    /// Row stride a buffer-backed texture needs.
    func linearStride(_ w: Int) -> Int {
        let a = device.minimumLinearTextureAlignment(for: .bgra8Unorm)
        return (w * 4 + a - 1) / a * a
    }

    /// Uploads a still in a byte layout we control (BGRA8, premultiplied-first, little-endian), whatever ImageIO produced.
    /// The texture *is* the upload buffer (no second GPU copy); it lives only as long as the caller keeps it.
    func texture(from image: CGImage) -> MTLTexture? {
        let w = image.width, h = image.height, bpr = linearStride(w)
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let buf = device.makeBuffer(length: bpr * h, options: .storageModeShared),
              let ctx = CGContext(data: buf.contents(), width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        return buf.makeTexture(descriptor: d, offset: 0, bytesPerRow: bpr)
    }

    /// The wallpaper decoded once, aspect-filled to exactly w×h and kept on the GPU. Previews, live windows and
    /// bakes all sample this one texture, so changing look or colour never decodes the file again.
    /// The lock also serialises decodes: there is never more than one full-size decode in flight.
    func source(_ url: URL, width w: Int, height h: Int) -> SourceImage? {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(mtime)|\(w)x\(h)"
        sourceLock.lock(); defer { sourceLock.unlock() }
        if let s = sources[key] { return s }
        return autoreleasepool { () -> SourceImage? in
            var image: CGImage?
            switch Media.load(url, fill: CGSize(width: w, height: h)) {
            case .image(let i): image = i
            case .video(let v):
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: v))
                g.appliesPreferredTrackTransform = true
                g.maximumSize = CGSize(width: w, height: h)
                image = try? g.copyCGImage(at: .zero, actualTime: nil)
            case .none: break
            }
            guard let img = image else { return nil }
            let space = img.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
            guard let up = texture(from: img) else { return nil }
            image = nil
            guard let out = makeTarget(w, h), let cb = queue.makeCommandBuffer() else { return nil }
            encodeFit(cb, src: up, dst: out)
            cb.commit(); cb.waitUntilCompleted()
            let s = SourceImage(texture: out, space: space)
            sources[key] = s
            return s
        }
    }

    /// Forget cached sources. Windows still showing one keep their own reference; the rest is freed now.
    func purgeSources() { sourceLock.lock(); sources = [:]; sourceLock.unlock() }

    func makeTarget(_ w: Int, _ h: Int, shared: Bool = false) -> MTLTexture? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: max(1, w), height: max(1, h), mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = shared ? .shared : .private
        return device.makeTexture(descriptor: d)
    }

    private func pass(_ cb: MTLCommandBuffer, _ fn: String, src: MTLTexture, dst: MTLTexture, bytes: UnsafeRawPointer, length: Int) {
        guard let pso = pipeline(fn, format: dst.pixelFormat) else { NSLog("Veneer: missing shader \(fn)"); return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dst
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentBytes(bytes, length: length, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// Aspect-fill `src` into `dst` (crop, never stretch).
    func encodeFit(_ cb: MTLCommandBuffer, src: MTLTexture, dst: MTLTexture) {
        let sa = Float(src.width) / Float(src.height), da = Float(dst.width) / Float(dst.height)
        var f: [SIMD2<Float>]
        if sa > da { let s = da / sa; f = [SIMD2((1 - s) / 2, 0), SIMD2(s, 1)] }
        else { let s = sa / da; f = [SIMD2(0, (1 - s) / 2), SIMD2(1, s)] }
        f.withUnsafeBytes { pass(cb, "veneer_fit", src: src, dst: dst, bytes: $0.baseAddress!, length: $0.count) }
    }

    /// Look, then (if any) the colour pass. `scratch` is reused between frames to hold the uncoloured look.
    func encodeFinal(_ cb: MTLCommandBuffer, _ s: Settings, src: MTLTexture?, dst: MTLTexture, time: Float, backing: CGFloat,
                     scratch: inout MTLTexture?) {
        guard !s.color.isOriginal else { scratch = nil; encodeLook(cb, s, src: src, dst: dst, time: time, backing: backing); return }
        if scratch?.width != dst.width || scratch?.height != dst.height || scratch?.pixelFormat != dst.pixelFormat {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: dst.pixelFormat, width: dst.width, height: dst.height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            scratch = device.makeTexture(descriptor: d)
        }
        guard let mid = scratch else { return }
        encodeLook(cb, s, src: src, dst: mid, time: time, backing: backing)
        var g = ColorUniforms(s.color, aspect: Float(dst.width) / Float(dst.height))
        pass(cb, "veneer_color", src: mid, dst: dst, bytes: &g, length: MemoryLayout<ColorUniforms>.stride)
    }

    /// Small previews of many looks on one image, for the picker grid. One canvas, one pass (or two) per look.
    func thumbnails(of image: CGImage, _ items: [Settings], width: Int, height: Int, backing: CGFloat) -> [String: CGImage] {
        guard let tex = texture(from: image), let canvas = makeTarget(width, height),
              let cb = queue.makeCommandBuffer() else { return [:] }
        encodeFit(cb, src: tex, dst: canvas)
        let bpr = width * 4, size = bpr * height
        guard let buf = device.makeBuffer(length: size * items.count, options: .storageModeShared),
              let out = makeTarget(width, height) else { return [:] }
        var scratch: MTLTexture?
        for (i, s) in items.enumerated() {
            encodeFinal(cb, s, src: canvas, dst: out, time: 1.3, backing: backing, scratch: &scratch)
            if let blit = cb.makeBlitCommandEncoder() {
                blit.copy(from: out, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: width, height: height, depth: 1),
                          to: buf, destinationOffset: i * size, destinationBytesPerRow: bpr, destinationBytesPerImage: size)
                blit.endEncoding()
            }
        }
        cb.commit(); cb.waitUntilCompleted()
        var result: [String: CGImage] = [:]
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        for (i, s) in items.enumerated() {
            let data = Data(bytes: buf.contents() + i * size, count: size)
            if let p = CGDataProvider(data: data as CFData),
               let img = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr, space: space,
                                 bitmapInfo: info, provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
                result[s.look.id] = img
            }
        }
        return result
    }

    func encodeLook(_ cb: MTLCommandBuffer, _ s: Settings, src: MTLTexture?, dst: MTLTexture, time: Float, backing: CGFloat) {
        var u = Uniforms(resolution: SIMD2(Float(dst.width), Float(dst.height)), time: time, intensity: s.intensity,
                         scale: Float(backing), style: Float(s.style),
                         mouse: SIMD2(Float(dst.width) / 2, Float(dst.height) / 2))
        pass(cb, "fx_" + s.look.id, src: src ?? dummy, dst: dst, bytes: &u, length: MemoryLayout<Uniforms>.stride)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
    var pixelSize: (Int, Int) {
        (Int(frame.width * backingScaleFactor), Int(frame.height * backingScaleFactor))
    }
    /// Stable across reboots, unlike displayID.
    var uuid: String {
        guard let u = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return "\(displayID)" }
        return CFUUIDCreateString(nil, u) as String
    }
}

// MARK: - Baking: render once, hand the result to macOS as the real wallpaper, then use nothing.

enum Baker {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Veneer/Baked")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func isBaked(_ url: URL?) -> Bool { url?.standardizedFileURL.path.hasPrefix(dir.standardizedFileURL.path) ?? false }

    /// Renders `media` through the look at full screen resolution and writes a PNG. Video uses its first frame.
    /// Same inputs, same file: switching Spaces or toggling back to a look reuses the bake instead of re-rendering.
    static func url(screen: NSScreen, key: String) -> URL {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return dir.appendingPathComponent("\(screen.uuid)-\(String(h, radix: 36)).png")
    }

    static func bake(_ src: SourceImage?, _ s: Settings, screen: NSScreen, to url: URL, time: Float = 0) -> URL? {
        let gpu = GPU.shared
        let (w, h) = screen.pixelSize
        let space = src?.space ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bpr = gpu.linearStride(w)
        // Render straight into a shared Metal buffer (Apple GPUs can draw into buffer-backed textures): no separate
        // target, no blit, and its pages go straight back to the OS when released. Other GPUs draw then copy.
        guard let buf = gpu.device.makeBuffer(length: bpr * h, options: .storageModeShared),
              let cb = gpu.queue.makeCommandBuffer() else { return nil }
        let direct = gpu.device.supportsFamily(.apple1)
        let od = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        od.usage = .renderTarget
        od.storageMode = .shared
        guard let out = direct ? buf.makeTexture(descriptor: od, offset: 0, bytesPerRow: bpr) : gpu.makeTarget(w, h) else { return nil }
        var canvas = s.look.isGenerative ? nil : src?.texture
        let k = s.look.captureScale
        if let c = canvas, k < 1, let small = gpu.makeTarget(Int(Double(w) * k), Int(Double(h) * k)) {
            gpu.encodeFit(cb, src: c, dst: small); canvas = small
        }
        var scratch: MTLTexture?
        gpu.encodeFinal(cb, s, src: canvas, dst: out, time: time, backing: screen.backingScaleFactor, scratch: &scratch)
        if !direct, let blit = cb.makeBlitCommandEncoder() {
            blit.copy(from: out, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: w, height: h, depth: 1),
                      to: buf, destinationOffset: 0, destinationBytesPerRow: bpr, destinationBytesPerImage: bpr * h)
            blit.endEncoding()
        }
        cb.commit(); cb.waitUntilCompleted()
        scratch = nil; canvas = nil

        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let raw = Unmanaged.passRetained(buf).toOpaque()
        guard let provider = CGDataProvider(dataInfo: raw, data: buf.contents(), size: bpr * h, releaseData: { info, _, _ in
                  if let info { Unmanaged<MTLBuffer>.fromOpaque(info).release() } }),
              let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr, space: space,
                               bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return url
    }

    /// Deletes every bake that no Space or screen refers to any more.
    static func prune(keeping names: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for f in files where !names.contains(f.lastPathComponent) { try? FileManager.default.removeItem(at: f) }
    }
}

// MARK: - Live wallpaper: a window under the desktop icons, only for video / animated / generative looks.

final class LiveWallpaper: NSObject {
    let screen: NSScreen
    private let window: NSWindow
    private let layer = CAMetalLayer()
    private var settings: Settings
    private let isVideo: Bool
    private let url: URL?
    private var canvas: MTLTexture?
    private var scratch: MTLTexture?                  // uncoloured look, only while a colour mode is on
    private var timer: DispatchSourceTimer?
    private let q: DispatchQueue
    private let t0 = CACurrentMediaTime()
    private var visible = true
    private var paused = false

    // video
    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private var playerLayer: AVPlayerLayer?
    private var textureCache: CVMetalTextureCache?
    private var loopObserver: Any?

    /// `allSpaces: false` pins the window to the Space that is active when it's created; macOS hides it
    /// elsewhere, which also flips its occlusion state so it stops drawing on its own.
    init(screen: NSScreen, media: Media, url: URL?, settings: Settings, allSpaces: Bool = true) {
        self.screen = screen
        self.isVideo = media.isVideo
        self.url = url
        self.settings = settings
        q = DispatchQueue(label: "veneer.live.\(screen.displayID)", qos: .userInitiated)
        window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        // Just above the system wallpaper, below the desktop icons and every app window.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        window.collectionBehavior = allSpaces ? [.canJoinAllSpaces, .stationary, .ignoresCycle] : [.stationary, .ignoresCycle]
        window.ignoresMouseEvents = true
        window.isOpaque = true
        window.hasShadow = false
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        super.init()

        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        if case .video(let url) = media {
            let p = AVPlayer(url: url)
            p.isMuted = true
            p.preventsDisplaySleepDuringVideoPlayback = false
            p.actionAtItemEnd = .none
            player = p
            loopObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                                  object: p.currentItem, queue: .main) { _ in p.seek(to: .zero) }
            if settings.look.id == "none" {
                // Plain video: AVFoundation + the compositor do everything. Hardware decode, zero shader passes.
                let pl = AVPlayerLayer(player: p)
                pl.videoGravity = .resizeAspectFill
                view.layer = pl
                playerLayer = pl
            } else {
                let o = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                ])
                p.currentItem?.add(o)
                output = o
                CVMetalTextureCacheCreate(nil, nil, GPU.shared.device, nil, &textureCache)
            }
        }
        if playerLayer == nil {
            layer.device = GPU.shared.device
            // 10 bits per channel at the same 4 bytes/pixel as 8-bit: dark gradients and slow fades stop banding,
            // and it survives the compositor's upscale of reduced-resolution scenes (dither wouldn't).
            layer.pixelFormat = .bgr10a2Unorm
            layer.framebufferOnly = true
            layer.isOpaque = true
            layer.maximumDrawableCount = 2
            layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            view.layer = layer
        }
        window.contentView = view
        window.setFrame(screen.frame, display: false)
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: window)
        configureLayer()
    }

    /// Points the canvas at the shared, already-decoded source: switching looks costs no decode.
    private func configureLayer() {
        guard playerLayer == nil else { return }
        let (w, h) = screen.pixelSize
        // Generative looks render at reduced size; the compositor upscales for free.
        let k = settings.look.isGenerative ? settings.look.captureScale : 1
        layer.contentsScale = screen.backingScaleFactor
        layer.drawableSize = CGSize(width: Double(w) * k, height: Double(h) * k)
        guard !isVideo, !settings.look.isGenerative, let url, let src = GPU.shared.source(url, width: w, height: h) else {
            q.sync { canvas = nil }; return
        }
        layer.colorspace = src.space
        var c = src.texture
        let scale = settings.look.captureScale
        if scale < 1, let small = GPU.shared.makeTarget(Int(Double(w) * scale), Int(Double(h) * scale)),
           let cb = GPU.shared.queue.makeCommandBuffer() {
            GPU.shared.encodeFit(cb, src: src.texture, dst: small)
            cb.commit()
            c = small
        }
        q.sync { canvas = c }
    }

    func start() {
        window.orderFront(nil)
        player?.play()
        q.async { self.render(); self.updateTimer() }
    }

    func stop() {
        q.sync { timer?.cancel(); timer = nil }
        player?.pause()
        if let o = loopObserver { NotificationCenter.default.removeObserver(o) }
        NotificationCenter.default.removeObserver(self)
        window.orderOut(nil)
        window.contentView = nil
        player = nil; canvas = nil
    }

    /// Same media, different look settings. (Switching between player-layer and shader paths needs a new instance.)
    func update(_ s: Settings) {
        let relayout = s.look.id != settings.look.id
        q.sync { self.settings = s }
        if relayout { configureLayer() }
        q.async { self.updateTimer(); self.render() }
    }

    func setFPS(_ f: Int) { q.async { self.settings.fps = f; self.updateTimer() } }

    func setPaused(_ p: Bool) {
        q.async { self.paused = p; self.updateTimer() }
        p ? player?.pause() : player?.play()
    }

    /// Fully covered (full-screen app, windows over the whole desktop)? Stop drawing and decoding.
    @objc private func occlusionChanged() {
        let v = window.occlusionState.contains(.visible)
        q.async { self.visible = v; self.updateTimer() }
        if v && !paused { player?.play() } else { player?.pause() }
    }

    private var needsClock: Bool { playerLayer == nil && (settings.look.animated || output != nil) }

    private func updateTimer() {
        timer?.cancel(); timer = nil
        guard needsClock, visible, !paused else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        let ns = 1_000_000_000 / max(1, settings.fps)
        t.schedule(deadline: .now(), repeating: .nanoseconds(ns), leeway: .nanoseconds(ns / 4))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        if let o = output {
            let time = o.itemTime(forHostTime: CACurrentMediaTime())
            if o.hasNewPixelBuffer(forItemTime: time), let pb = o.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) {
                ingest(pb)
                render(); return
            }
            if !settings.look.animated { return }    // nothing new to show
        }
        render()
    }

    private func ingest(_ pb: CVPixelBuffer) {
        guard let cache = textureCache else { return }
        var cv: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm,
                                                  CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb), 0, &cv)
        guard let cv, let src = CVMetalTextureGetTexture(cv) else { return }
        let (w, h) = screen.pixelSize, k = settings.look.captureScale
        let cw = Int(Double(w) * k), ch = Int(Double(h) * k)
        if canvas?.width != cw || canvas?.height != ch { canvas = GPU.shared.makeTarget(cw, ch) }
        guard let canvas, let cb = GPU.shared.queue.makeCommandBuffer() else { return }
        GPU.shared.encodeFit(cb, src: src, dst: canvas)
        cb.addCompletedHandler { _ in withExtendedLifetime(cv) {} }
        cb.commit()
    }

    private func render() {
        if playerLayer != nil { return }
        if output != nil && canvas == nil && !settings.look.isGenerative { return }
        guard let drawable = layer.nextDrawable(), let cb = GPU.shared.queue.makeCommandBuffer() else { return }
        let backing = screen.backingScaleFactor * (settings.look.isGenerative ? settings.look.captureScale : 1)
        GPU.shared.encodeFinal(cb, settings, src: settings.look.isGenerative ? nil : canvas, dst: drawable.texture,
                               time: Float(CACurrentMediaTime() - t0), backing: backing, scratch: &scratch)
        cb.present(drawable)
        cb.commit()
    }
}
