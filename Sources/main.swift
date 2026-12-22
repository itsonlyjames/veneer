import AppKit
import Carbon.HIToolbox
import IOKit.ps
import ServiceManagement
import UniformTypeIdentifiers
import SwiftUI
import AVFoundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let quickMenu = NSMenu()
    private var panelWindow: NSPanel?
    private var panel: PanelModel?
    private var panelMonitors: [Any] = []
    private var panelClosedAt: CFTimeInterval = 0
    private let thumbQueue = DispatchQueue(label: "veneer.thumbs", qos: .userInitiated)
    private var thumbWork: DispatchWorkItem?
    private var commitWork: DispatchWorkItem?
    private let d = UserDefaults.standard
    private var live: [String: LiveWallpaper] = [:]          // screen uuid -> live window (only when needed)
    private var liveKey: [String: String] = [:]               // what each live window was built for
    private var previews: [String: LiveWallpaper] = [:]       // temporary windows showing edits before they're baked
    private var previewPending = false                        // something changed on screen that isn't baked yet
    private var hotkeys: [EventHotKeyRef?] = []
    private var powerSource: CFRunLoopSource?
    private var applyWork: DispatchWorkItem?
    private let bakeQueue = DispatchQueue(label: "veneer.bake", qos: .userInitiated)
    private var bakeGeneration = 0 { didSet { latestBake.set(bakeGeneration) } }
    private let latestBake = Locked(0)                        // read from the bake queue to skip stale bakes

    // MARK: persisted settings
    private var enabled: Bool { get { d.bool(forKey: "enabled") } set { d.set(newValue, forKey: "enabled") } }
    private var fps: Int { get { d.integer(forKey: "fps") == 0 ? 30 : d.integer(forKey: "fps") } set { d.set(newValue, forKey: "fps") } }
    private var batterySaver: Bool { get { d.object(forKey: "batterySaver") == nil ? true : d.bool(forKey: "batterySaver") } set { d.set(newValue, forKey: "batterySaver") } }
    /// false: one wallpaper everywhere. true: every Space keeps its own source, look and intensity.
    private var perSpace: Bool { get { Spaces.available && d.bool(forKey: "perSpace") } set { d.set(newValue, forKey: "perSpace") } }
    /// Each screen's (and each Space's) wallpaper from before Veneer touched it, restored on Turn Off.
    private var originals: [String: String] { get { d.dictionary(forKey: "originals") as? [String: String] ?? [:] } set { d.set(newValue, forKey: "originals") } }
    /// Which bake each screen / Space currently shows (file names in the bake folder).
    private var stills: [String: String] { get { d.dictionary(forKey: "stills") as? [String: String] ?? [:] } set { d.set(newValue, forKey: "stills") } }
    private func style(for id: String) -> Int { d.integer(forKey: "style." + id) }

    // A profile is {look, intensity, source}. In per-Space mode a Space without its own profile uses the
    // global one until you change something there. source "" = that screen/Space's own original wallpaper.
    private var profiles: [String: [String: Any]] { get { d.dictionary(forKey: "profiles") as? [String: [String: Any]] ?? [:] } set { d.set(newValue, forKey: "profiles") } }

    /// The Space that menu edits apply to: the one on the screen with the menu bar.
    private var editingSpace: String? { perSpace ? NSScreen.screens.first.flatMap { Spaces.current(for: $0) } : nil }

    private func value(_ key: String, space: String?) -> Any? {
        if let space, let v = profiles[space]?[key] { return v }
        return d.object(forKey: key)
    }
    private func set(_ key: String, _ v: Any) {
        if let space = editingSpace {
            var all = profiles
            if all[space] == nil {   // first edit on this Space: start from what it was showing
                all[space] = ["look": lookID(nil), "intensity": intensity(nil), "source": sourcePath(nil) ?? ""]
            }
            all[space]![key] = v
            profiles = all
        } else {
            d.set(v, forKey: key)
        }
    }

    private func lookID(_ space: String?) -> String { value("look", space: space) as? String ?? allLooks[0].id }
    private func intensity(_ space: String?) -> Float { (value("intensity", space: space) as? NSNumber)?.floatValue ?? 0.75 }
    private func sourcePath(_ space: String?) -> String? {
        guard let p = value("source", space: space) as? String, !p.isEmpty else { return nil }
        return p
    }
    private func color(for lookID: String, space: String?) -> ColorSettings { ColorSettings.decode(value("color." + lookID, space: space)) }
    private func look(_ space: String?) -> Look { let id = lookID(space); return allLooks.first { $0.id == id } ?? allLooks[0] }

    // What the menu shows and edits
    private var lookID: String { lookID(editingSpace) }
    private var intensity: Float { intensity(editingSpace) }
    private var sourcePath: String? { sourcePath(editingSpace) }
    private var look: Look { look(editingSpace) }

    func applicationDidFinishLaunching(_ n: Notification) {
        quickMenu.delegate = self
        // Left click: the panel. Right click (or ⌃-click): the quick menu.
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateIcon()
        do { try GPU.shared.loadLibrary() } catch {
            alert("Shader compile failed", "\(error)"); NSApp.terminate(nil)
        }
        registerHotkeys()
        observeSystem()
        if enabled { apply(now: true) }
        if CommandLine.arguments.contains("--stress") { stress() }
        if CommandLine.arguments.contains("--panel") { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.openPanel() } }
    }

    /// Dev only: flips looks and colours quickly, like someone browsing the panel. Measure with `footprint`.
    private func stress() {
        enabled = true
        let ids = allLooks.map(\.id).filter { $0 != "none" }
        for i in 0..<16 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1 + Double(i) * 0.5) {
                self.setLook(ids[(i * 5) % ids.count])
                if i % 2 == 1 { var c = ColorSettings(); c.mode = .recolor; c.ink = Palette.all[i % Palette.all.count].ink
                    self.set("color." + self.lookID, c.encoded()); self.preview() }
            }
        }
    }

    func application(_ app: NSApplication, open urls: [URL]) {
        guard let u = urls.first else { return }
        setSource(u)
    }

    // MARK: power

    private var lowPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

    private var effectiveFPS: Int {
        guard batterySaver else { return fps }
        return onBattery() ? min(fps, 15) : fps
    }

    private func settings(_ space: String?) -> Settings {
        let l = look(space)
        var s = Settings(look: l, intensity: intensity(space), style: style(for: l.id), fps: effectiveFPS)
        s.color = color(for: l.id, space: space)
        return s
    }

    private func onBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPMBatteryPowerKey
    }

    // MARK: core: decide per screen (and Space) between "bake once" and "live window"

    private func spaceKey(_ screen: NSScreen, _ space: String?) -> String { space.map { screen.uuid + "|" + $0 } ?? screen.uuid }

    /// Records the wallpaper of every Space we see before overwriting it, so Turn Off can put each one back.
    private func captureOriginals() {
        var o = originals
        for s in NSScreen.screens {
            let sp = Spaces.current(for: s)
            let k = spaceKey(s, sp)
            guard let cur = NSWorkspace.shared.desktopImageURL(for: s) else { continue }
            if Baker.isBaked(cur) {
                // A display Veneer hasn't met yet (just plugged in, or the lid closed) inherits whatever was on
                // screen, which is often one of our bakes. Never treat a bake as an original: trace it back to
                // the wallpaper it was made from, or borrow another display's original.
                if o[s.uuid] == nil, let src = originalBehind(cur, in: o) ?? borrowedOriginal(o) {
                    o[s.uuid] = src
                    if o[k] == nil { o[k] = src }
                }
                continue
            }
            // The screen-wide original (used by "Same on All Spaces") changes only when it's new, or when you
            // picked a new wallpaper in System Settings on a Space Veneer already knew.
            if o[s.uuid] == nil || (o[k] != nil && o[k] != cur.path) { o[s.uuid] = cur.path; saveOptions(s, key: s.uuid) }
            o[k] = cur.path
            saveOptions(s, key: k)
        }
        originals = o
    }

    /// The original wallpaper a bake file was rendered from, via the screen / Space that shows it.
    private func originalBehind(_ bake: URL, in o: [String: String]) -> String? {
        let name = bake.lastPathComponent
        for (key, file) in stills where file == name {
            if let p = o[key] ?? o[String(key.prefix { $0 != "|" })] { return p }
        }
        return nil
    }

    /// Any known original, preferring the screen-wide ones (no Space suffix).
    private func borrowedOriginal(_ o: [String: String]) -> String? {
        o.filter { !$0.key.contains("|") }.sorted { $0.key < $1.key }.first?.value ?? o.values.sorted().first
    }

    private func saveOptions(_ s: NSScreen, key: String) {
        let opts = NSWorkspace.shared.desktopImageOptions(for: s) ?? [:]
        var keep: [String: Any] = [:]
        if let v = opts[.imageScaling] as? NSNumber { keep["scaling"] = v }
        if let v = opts[.allowClipping] as? NSNumber { keep["clipping"] = v }
        if let c = (opts[.fillColor] as? NSColor)?.usingColorSpace(.sRGB) {
            keep["fill"] = [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent]
        }
        d.set(keep, forKey: "originalOptions." + key)
    }

    private func sourceURL(for screen: NSScreen, space: String?) -> URL? {
        if let p = sourcePath(space) { return URL(fileURLWithPath: p) }
        let o = originals
        let p = perSpace ? (o[spaceKey(screen, space)] ?? o[screen.uuid]) : o[screen.uuid]
        return p.map { URL(fileURLWithPath: $0) }
    }

    private static func isVideo(_ url: URL?) -> Bool {
        guard let url, let t = UTType(filenameExtension: url.pathExtension) else { return false }
        return t.conforms(to: .movie) || t.conforms(to: .audiovisualContent)
    }

    /// Videos play from their URL. Stills are decoded once into a shared GPU texture (GPU.source), never here.
    private func media(for url: URL?) -> Media { url.map { Self.isVideo($0) ? .video($0) : .none } ?? .none }

    /// Drop the cached decoded wallpaper once nothing is being edited (live windows keep their own reference).
    private func purgeIfIdle() {
        guard panel == nil, previews.isEmpty, !previewPending else { return }
        GPU.shared.purgeSources()
        bakeQueue.async { malloc_zone_pressure_relief(nil, 0) }
    }

    /// Debounced so dragging the slider doesn't bake 60 PNGs.
    private func apply(now: Bool = false) {
        applyWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.applyNow() }
        applyWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (now ? 0 : 0.35), execute: w)
    }

    /// Idempotent and cheap when nothing changed: it runs on every Space switch.
    private func applyNow() {
        guard enabled else { return }
        captureOriginals()
        bakeGeneration += 1
        let gen = bakeGeneration
        let screenIDs = Set(NSScreen.screens.map(\.uuid))
        for screen in NSScreen.screens {
            let space = Spaces.current(for: screen)
            let pspace = perSpace ? space : nil       // which profile applies
            let s = settings(pspace)
            let url = s.look.isGenerative ? nil : sourceURL(for: screen, space: pspace)
            // No source for this display (shouldn't happen after captureOriginals): leave its wallpaper alone
            // rather than rendering a coat over nothing, which is a black screen.
            if url == nil && !s.look.isGenerative { continue }
            let video = Self.isVideo(url)
            let lkey = perSpace ? spaceKey(screen, space) : screen.uuid

            if video || s.look.animated {
                // Video with "none" uses AVPlayerLayer, anything else the shader path: rebuild if that changes.
                let key = "\(url?.path ?? "-")|\(video && s.look.id == "none")|\(screen.frame)"
                if let w = live[lkey], liveKey[lkey] == key {
                    w.update(s)
                } else if live[lkey] == nil, !video, let p = previews.removeValue(forKey: lkey) {
                    // The preview window is already drawing this look: keep it as the live window instead of
                    // opening a second full-screen window (and a second set of drawables) next to it.
                    live[lkey] = p; liveKey[lkey] = key
                    p.update(s)
                } else {
                    live[lkey]?.stop()
                    let w = LiveWallpaper(screen: screen, media: media(for: url), url: url, settings: s, allSpaces: !perSpace)
                    live[lkey] = w; liveKey[lkey] = key
                    w.start()
                }
                live[lkey]?.setPaused(batterySaver && lowPower)
            } else if let w = live.removeValue(forKey: lkey) {
                liveKey[lkey] = nil
                // Let the new system wallpaper land before removing the window, so there's no flash.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { w.stop() }
            }

            // The system wallpaper always gets a matching still: Mission Control, login and
            // "Veneer quit" all keep the look. For static looks this is the whole job.
            let skey = perSpace ? spaceKey(screen, space) : screen.uuid
            if s.look.id == "none", !video, let url {
                setWallpaper(url, on: screen)
                dropPreview(lkey)
                var st = stills; st[skey] = nil; stills = st
                continue
            }
            let mtime = url.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }?.timeIntervalSince1970 ?? 0
            let (pw, ph) = screen.pixelSize
            let out = Baker.url(screen: screen, key: "\(url?.path ?? "")|\(mtime)|\(s.look.id)|\(String(format: "%.3f", s.intensity))|\(s.style)|\(pw)x\(ph)|\(s.color.key)")
            let finish = { [weak self] in
                guard let self else { return }
                // setDesktopImageURL only changes the *active* Space, so never land a bake on a Space we left.
                if Spaces.current(for: screen) != space { return }
                self.setWallpaper(out, on: screen)
                var st = self.stills; st[skey] = out.lastPathComponent; self.stills = st
                self.pruneBakes()
                self.dropPreview(lkey)
            }
            if FileManager.default.fileExists(atPath: out.path) { finish(); continue }   // cached: no GPU work
            let latest = latestBake
            bakeQueue.async { [weak self] in
                guard latest.get() == gen else { return }      // superseded while queued: don't spend memory on it
                let ok = autoreleasepool { () -> URL? in
                    let src = s.look.isGenerative ? nil : url.flatMap { GPU.shared.source($0, width: pw, height: ph) }
                    return Baker.bake(src, s, screen: screen, to: out)
                } != nil
                DispatchQueue.main.async {
                    guard let self, ok, gen == self.bakeGeneration, self.enabled else { return }
                    finish()
                    self.purgeIfIdle()
                }
            }
        }
        for (k, w) in live where !screenIDs.contains(String(k.prefix { $0 != "|" })) { w.stop(); live[k] = nil; liveKey[k] = nil }
        updateIcon()
    }

    /// Keep the preview until macOS has swapped in the new still, then remove it: no flash.
    private func dropPreview(_ key: String) {
        guard !previewPending, let p = previews.removeValue(forKey: key) else { return }   // still dragging: keep it
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in p.stop(); self?.purgeIfIdle() }
    }

    private func pruneBakes() {
        Baker.prune(keeping: Set(stills.values))
    }

    private func setWallpaper(_ url: URL, on screen: NSScreen) {
        if NSWorkspace.shared.desktopImageURL(for: screen) == url { return }
        let opts: [NSWorkspace.DesktopImageOptionKey: Any] = [
            .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true,
        ]
        do { try NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: opts) }
        catch { NSLog("Veneer: setDesktopImageURL failed: \(error)") }
    }

    private func turnOn() { enabled = true; apply(now: true) }

    private func turnOff() {
        enabled = false
        bakeGeneration += 1
        live.values.forEach { $0.stop() }
        previews.values.forEach { $0.stop() }
        live = [:]; liveKey = [:]; previews = [:]
        GPU.shared.purgeSources()
        restoreVisibleSpaces()
        updateIcon()
    }

    /// Puts back the original wallpaper on the Spaces currently on screen. macOS only lets an app change the
    /// active Space, so the others are restored as you visit them (see activeSpaceDidChange).
    private func restoreVisibleSpaces() {
        let o = originals
        for s in NSScreen.screens {
            guard let cur = NSWorkspace.shared.desktopImageURL(for: s), Baker.isBaked(cur) else { continue }
            let k = spaceKey(s, Spaces.current(for: s))
            let key = o[k] != nil ? k : s.uuid
            guard let p = o[key] else { continue }
            let saved = d.dictionary(forKey: "originalOptions." + key) ?? [:]
            var opts: [NSWorkspace.DesktopImageOptionKey: Any] = [:]
            if let v = saved["scaling"] { opts[.imageScaling] = v }
            if let v = saved["clipping"] { opts[.allowClipping] = v }
            if let f = saved["fill"] as? [CGFloat], f.count == 4 {
                opts[.fillColor] = NSColor(srgbRed: f[0], green: f[1], blue: f[2], alpha: f[3])
            }
            try? NSWorkspace.shared.setDesktopImageURL(URL(fileURLWithPath: p), for: s, options: opts)
        }
    }

    private func setSpacesMode(_ per: Bool) {
        guard per != perSpace else { return }
        live.values.forEach { $0.stop() }
        live = [:]; liveKey = [:]
        perSpace = per
        if enabled { apply(now: true) }
    }

    private func resetThisSpace() {
        guard let sp = editingSpace else { return }
        var all = profiles; all[sp] = nil; profiles = all
        if enabled { apply(now: true) }
    }

    private func copyThisSpaceToAll() {
        guard let sp = editingSpace, let p = profiles[sp] else { return }
        for (k, v) in p { d.set(v, forKey: k) }   // becomes the default for Spaces without their own
        if enabled { apply(now: true) }
    }

    private func toggle() { enabled ? turnOff() : turnOn(); syncPanel() }

    private func setLook(_ id: String) {
        set("look", id)
        ColorPanel.shared.close()          // it was editing the previous coat's colours
        enabled ? preview() : turnOn()
        syncPanel()
    }

    private func step(_ delta: Int) {
        let i = allLooks.firstIndex { $0.id == lookID } ?? 0
        setLook(allLooks[(i + delta + allLooks.count) % allLooks.count].id)
    }

    private func setSource(_ url: URL?) {
        set("source", url?.path ?? "")
        GPU.shared.purgeSources()
        previews.values.forEach { $0.stop() }; previews = [:]
        enabled ? apply(now: true) : turnOn()
        syncPanel(); renderThumbnails(nil)
    }

    private func updateIcon() {
        item.button?.image = NSImage(systemSymbolName: enabled ? "photo.artframe.circle.fill" : "photo.artframe.circle",
                                     accessibilityDescription: "Veneer")
    }

    // MARK: system events

    private func observeSystem() {
        let nc = NotificationCenter.default, wc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.apply()
        }
        // Space switch: re-apply this Space's wallpaper (reuses bakes), or finish restoring it if Veneer is off.
        wc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.enabled ? self.applyNow() : self.restoreVisibleSpaces()
            if self.perSpace { self.syncPanel(); self.renderThumbnails(nil) }
        }
        // Displays asleep, screen locked or another user active: freeze everything.
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            wc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.live.values.forEach { $0.setPaused(true) } }
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            wc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                let p = self.batterySaver && self.lowPower
                self.live.values.forEach { $0.setPaused(p) }
            }
        }
        nc.addObserver(forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.powerChanged()
        }
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { me.powerChanged() }
        }, ctx)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            powerSource = src
        }
    }

    private func powerChanged() {
        let f = effectiveFPS, p = batterySaver && lowPower
        live.values.forEach { $0.setFPS(f); $0.setPaused(p) }
    }

    // MARK: hotkeys (Carbon: no Accessibility permission). ⌃⌥⌘O toggle · ⌃⌥⌘→ / ← next / previous look

    private func registerHotkeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, ev, ctx in
            var hk = EventHotKeyID()
            GetEventParameter(ev, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            DispatchQueue.main.async {
                switch hk.id { case 1: me.toggle(); case 2: me.step(1); case 3: me.step(-1); default: break }
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let mods = UInt32(cmdKey | optionKey | controlKey)
        for (id, key) in [(1, kVK_ANSI_O), (2, kVK_RightArrow), (3, kVK_LeftArrow)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), mods, EventHotKeyID(signature: OSType(0x564E5252), id: UInt32(id)),
                                GetApplicationEventTarget(), 0, &ref)
            hotkeys.append(ref)
        }
    }

    // MARK: menu (built only when opened)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let onItem = ClosureItem(enabled ? "Turn Off (restore wallpaper)" : "Turn On", "o") { [weak self] in self?.toggle() }
        onItem.keyEquivalentModifierMask = [.command, .option, .control]
        menu.addItem(onItem)
        menu.addItem(.separator())

        // Source
        let src = NSMenu()
        let cur = ClosureItem("Current Wallpaper") { [weak self] in self?.setSource(nil) }
        cur.state = sourcePath == nil ? .on : .off
        src.addItem(cur)
        if let p = sourcePath {
            let it = NSMenuItem(title: (p as NSString).lastPathComponent, action: nil, keyEquivalent: "")
            it.state = .on
            src.addItem(it)
        }
        src.addItem(.separator())
        src.addItem(ClosureItem("Choose Image or Video…") { [weak self] in self?.chooseSource() })
        let srcName = sourcePath.map { ($0 as NSString).lastPathComponent } ?? "Current Wallpaper"
        menu.addItem(submenu("Source: \(srcName)", src))

        // Look
        let isLive = look.animated || Self.isVideo(NSScreen.screens.first.flatMap { sourceURL(for: $0, space: editingSpace) })
        let state = isLive ? "live" : "baked, 0% CPU"
        let scope = perSpace ? "This Space: " : ""
        let header = NSMenuItem(title: "\(scope)\(look.name)  (\(state))", action: nil, keyEquivalent: ""); header.isEnabled = false
        menu.addItem(header)
        if look.id != "none" { menu.addItem(sliderItem()) }
        if !look.styles.isEmpty {
            let sub = NSMenu()
            for (i, s) in look.styles.enumerated() {
                let it = ClosureItem(s) { [weak self] in
                    guard let self else { return }
                    self.d.set(i, forKey: "style." + self.lookID); self.apply(now: true)   // styles are per look, shared
                }
                it.state = i == style(for: lookID) ? .on : .off
                sub.addItem(it)
            }
            menu.addItem(submenu("Style", sub))
        }
        menu.addItem(.separator())

        var cats: [String] = []
        for l in allLooks where !cats.contains(l.category) { cats.append(l.category) }
        for c in cats {
            let sub = NSMenu()
            for l in allLooks where l.category == c {
                let it = ClosureItem(l.name + (l.animated ? "  ◦" : "")) { [weak self] in self?.setLook(l.id) }
                it.state = (l.id == lookID) ? .on : .off
                sub.addItem(it)
            }
            let ci = submenu(c, sub)
            ci.state = look.category == c ? .mixed : .off
            menu.addItem(ci)
        }
        menu.addItem(.separator())

        let spaces = NSMenu()
        let all = ClosureItem("Same on All Spaces") { [weak self] in self?.setSpacesMode(false) }
        all.state = perSpace ? .off : .on
        spaces.addItem(all)
        let per = ClosureItem("Different per Space") { [weak self] in self?.setSpacesMode(true) }
        per.state = perSpace ? .on : .off
        per.isEnabled = Spaces.available
        spaces.addItem(per)
        if perSpace {
            spaces.addItem(.separator())
            let hasOwn = editingSpace.map { profiles[$0] != nil } ?? false
            let reset = ClosureItem("Use Default on This Space") { [weak self] in self?.resetThisSpace() }
            reset.isEnabled = hasOwn
            spaces.addItem(reset)
            let copy = ClosureItem("Make This Space the Default") { [weak self] in self?.copyThisSpaceToAll() }
            copy.isEnabled = hasOwn
            spaces.addItem(copy)
        }
        menu.addItem(submenu("Spaces: \(perSpace ? "Different per Space" : "Same on All")", spaces))
        menu.addItem(.separator())

        addPreferences(to: menu)
        menu.addItem(.separator())
        addReset(to: menu)
        addFooter(to: menu)
    }

    /// The panel's ⋯ menu: only what the panel itself doesn't show.
    private func moreMenu() -> NSMenu {
        let menu = NSMenu()
        if perSpace {
            let hasOwn = editingSpace.map { profiles[$0] != nil } ?? false
            let reset = ClosureItem("Use Default on This Space") { [weak self] in self?.resetThisSpace(); self?.syncPanel(); self?.renderThumbnails(nil) }
            reset.isEnabled = hasOwn
            menu.addItem(reset)
            let copy = ClosureItem("Make This Space the Default") { [weak self] in self?.copyThisSpaceToAll() }
            copy.isEnabled = hasOwn
            menu.addItem(copy)
            menu.addItem(.separator())
        }
        addPreferences(to: menu)
        menu.addItem(.separator())
        addReset(to: menu)
        addFooter(to: menu)
        return menu
    }

    private func addPreferences(to menu: NSMenu) {
        let fpsMenu = NSMenu()
        for f in [10, 15, 24, 30, 60] {
            let it = ClosureItem("\(f) fps") { [weak self] in self?.fps = f; self?.powerChanged() }
            it.state = f == fps ? .on : .off
            fpsMenu.addItem(it)
        }
        menu.addItem(submenu("Live Frame Rate (now \(effectiveFPS))", fpsMenu))
        let bs = ClosureItem("Battery Saver") { [weak self] in
            guard let self else { return }
            self.batterySaver.toggle(); self.powerChanged()
        }
        bs.state = batterySaver ? .on : .off
        bs.toolTip = "Live wallpapers: 15 fps on battery, frozen in Low Power Mode"
        menu.addItem(bs)
        let login = ClosureItem("Launch at Login") {
            let s = SMAppService.mainApp
            if s.status == .enabled { try? s.unregister() } else { try? s.register() }
        }
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
    }

    private func addReset(to menu: NSMenu) {
        let rc = ClosureItem("Reset \(look.name) Colour") { [weak self] in self?.resetColor() }
        rc.isEnabled = !color(for: lookID, space: editingSpace).isOriginal
        menu.addItem(rc)
        menu.addItem(ClosureItem("Clear Wallpaper Cache…") { [weak self] in self?.showWallpaperCache() })
        menu.addItem(ClosureItem("Reset Veneer…") { [weak self] in self?.resetVeneer() })
        menu.addItem(.separator())
    }

    private func addFooter(to menu: NSMenu) {
        let legend = NSMenuItem(title: "◦ live  ·  ⌃⌥⌘O toggle  ·  ⌃⌥⌘← → switch", action: nil, keyEquivalent: "")
        legend.isEnabled = false
        menu.addItem(legend)
        menu.addItem(ClosureItem("Quit Veneer (keeps current still)", "q") { NSApp.terminate(nil) })
    }

    // MARK: reset

    /// This look back to its own colours (on this Space, in per-Space mode).
    private func resetColor() {
        set("color." + lookID, ColorSettings().encoded())
        preview(); syncPanel(); renderThumbnails([lookID])
    }

    /// macOS keeps an uncompressed copy of every wallpaper it's given and is slow to clear them out. The folder is in
    /// another app's container, so Veneer can't read or empty it without Full Disk Access. Finder can.
    private func showWallpaperCache() {
        let a = NSAlert()
        a.messageText = "Clear the macOS wallpaper cache"
        a.informativeText = "macOS keeps a copy of every wallpaper you apply, including each coat you try. These can add up to several gigabytes.\n\nTo free the space, move the images in this folder to the Trash, then empty the Trash."
        a.addButton(withTitle: "Show in Finder")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        a.window.level = .popUpMenu      // above the panel
        guard a.runModal() == .alertFirstButtonReturn else { return }
        closePanel()
        let name = "com.apple.wallpaper.caches/extension-com.apple.wallpaper.extension.image"
        let container = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.apple.wallpaper.agent/Data/Library/Caches/" + name, isDirectory: true)
        // Older macOS versions keep it in the per-user cache folder in /var/folders instead.
        let older = FileManager.default.temporaryDirectory.deletingLastPathComponent()
            .appendingPathComponent("C/" + name, isDirectory: true)
        openFolder(container) { [weak self] ok in
            if ok { return }
            self?.openFolder(older) { ok in
                if ok { return }
                let e = NSAlert()
                e.messageText = "Couldn't open the wallpaper cache"
                e.informativeText = "In Finder, choose Go > Go to Folder and enter:\n\n\(container.path)"
                NSApp.activate(ignoringOtherApps: true)
                e.runModal()
            }
        }
    }

    private func openFolder(_ url: URL, done: @escaping (Bool) -> Void) {
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { NSLog("Veneer: couldn't open \(url.path): \(error)") }
            DispatchQueue.main.async { done(error == nil) }
        }
    }

    /// Every look's colour, intensity and style, on every Space, back to defaults, showing the original wallpaper.
    /// Keeps the source, frame rate, battery and login choices.
    private func resetVeneer() {
        let a = NSAlert()
        a.messageText = "Reset Veneer?"
        a.informativeText = "Clears the colour, intensity and style of every coat on every Space, and goes back to your original wallpaper."
        a.addButton(withTitle: "Reset")
        a.addButton(withTitle: "Cancel")
        a.buttons.first?.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        a.window.level = .popUpMenu      // above the panel
        guard a.runModal() == .alertFirstButtonReturn else { return }
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("color.") || k.hasPrefix("style.") { d.removeObject(forKey: k) }
        for k in ["look", "intensity", "profiles"] { d.removeObject(forKey: k) }
        commitWork?.cancel(); previewPending = false
        if enabled { apply(now: true) }
        syncPanel(); renderThumbnails(nil)
    }

    private func chooseSource() {
        NSApp.activate(ignoringOtherApps: true)
        let p = NSOpenPanel()
        p.allowedContentTypes = [.image, .movie]
        p.allowsMultipleSelection = false
        p.message = "Pick a photo or a video to use as your wallpaper"
        if p.runModal() == .OK, let u = p.url { setSource(u) }
    }

    private func submenu(_ title: String, _ sub: NSMenu) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: ""); it.submenu = sub; return it
    }

    private func sliderItem() -> NSMenuItem {
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        let s = NSSlider(value: Double(intensity), minValue: 0, maxValue: 1, target: self, action: #selector(slid(_:)))
        s.frame = NSRect(x: 18, y: 4, width: 184, height: 20)
        s.isContinuous = true
        v.addSubview(s)
        let it = NSMenuItem(); it.view = v
        return it
    }

    @objc private func slid(_ sl: NSSlider) {
        set("intensity", Float(sl.doubleValue))
        preview()
        if NSApp.currentEvent?.type == .leftMouseUp { commitPreview() }
    }

    // MARK: instant preview → bake

    /// Any edit shows on screen at once. Live looks update their own window; baked looks get a temporary
    /// preview window (one shader pass per change). The bake happens once you pause, or when the panel closes.
    private func preview() {
        guard enabled else { return }
        for screen in NSScreen.screens {
            let space = Spaces.current(for: screen)
            let st = settings(perSpace ? space : nil)
            let k = perSpace ? spaceKey(screen, space) : screen.uuid
            if let w = live[k] { w.update(st); continue }
            if let p = previews[k] { p.update(st); continue }
            let url = st.look.isGenerative ? nil : sourceURL(for: screen, space: perSpace ? space : nil)
            guard !Self.isVideo(url) else { apply(); continue }
            let p = LiveWallpaper(screen: screen, media: media(for: url), url: url, settings: st, allSpaces: !perSpace)
            previews[k] = p
            p.start()
        }
        previewPending = true
        commitWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.commitPreview() }
        commitWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: w)
    }

    private func commitPreview() {
        commitWork?.cancel()
        guard previewPending else { return }
        previewPending = false
        apply(now: true)
    }

    func menuDidClose(_ menu: NSMenu) { commitPreview() }

    // MARK: panel

    @objc private func statusClicked() {
        let e = NSApp.currentEvent
        if e?.type == .rightMouseUp || e?.modifierFlags.contains(.control) == true { showQuickMenu(from: nil); return }
        // Toggle, like the system's menu bar items. If the outside-click monitor already closed the panel on
        // this same click's mouse-down, don't reopen it on the mouse-up.
        if panelWindow != nil { closePanel() }
        else if CACurrentMediaTime() - panelClosedAt > 0.3 { openPanel() }
    }

    /// The status item's own frame: clicks there belong to statusClicked, not the outside-click monitor.
    private var statusItemFrame: NSRect { item.button?.window?.frame ?? .zero }

    private func showQuickMenu(from view: NSView?) {
        if let v = view {
            quickMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: v.bounds.height + 4), in: v)
        } else {
            item.menu = quickMenu
            item.button?.performClick(nil)
            item.menu = nil
        }
    }

    private func openPanel() {
        let m = PanelModel(actions: .init(
            setEnabled: { [weak self] on in on ? self?.turnOn() : self?.turnOff(); self?.syncPanel() },
            selectLook: { [weak self] id in self?.setLook(id) },
            setIntensity: { [weak self] v in self?.set("intensity", Float(v)); self?.preview(); self?.renderThumbnails(nil, delay: 0.25) },
            setStyle: { [weak self] i in
                guard let self else { return }
                self.d.set(i, forKey: "style." + self.lookID); self.preview(); self.renderThumbnails([self.lookID])
            },
            setColor: { [weak self] c in
                guard let self else { return }
                self.set("color." + self.lookID, c.encoded()); self.preview(); self.renderThumbnails([self.lookID])
            },
            chooseSource: { [weak self] in self?.chooseSource() },
            useCurrentWallpaper: { [weak self] in self?.setSource(nil) },
            setPerSpace: { [weak self] on in self?.setSpacesMode(on); self?.syncPanel(); self?.renderThumbnails(nil) },
            resetColor: { [weak self] in self?.resetColor() },
            showMenu: { [weak self] v in
                guard let self, let v else { return }
                self.moreMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: v.bounds.height + 4), in: v)
            }))
        panel = m
        syncPanel()
        let host = FirstMouseHostingView(rootView: PanelView(m: m))
        let size = NSSize(width: 404, height: 660)
        let w = FloatingPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        w.contentView = host
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        w.isReleasedWhenClosed = false
        position(w, size: size)
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
        panelWindow = w
        // Close on a click in any other app, or Esc. Clicks in our own colour picker keep it open.
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            guard let self, !self.statusItemFrame.contains(NSEvent.mouseLocation) else { return }
            self.closePanel() }) { panelMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] e in
            if e.keyCode == 53, NSColorPanel.shared.isKeyWindow == false { self?.closePanel(); return nil }
            return e }) { panelMonitors.append(l) }
        renderThumbnails(nil)
    }

    /// Under the menu-bar icon when it's actually visible; otherwise top-right of the screen (a full menu bar
    /// can hide status items behind the notch). Always clamped to the visible area.
    private func position(_ w: NSWindow, size: NSSize) {
        let bw = item.button?.window
        let anchorScreen = bw.flatMap { win in NSScreen.screens.first { $0.frame.contains(NSPoint(x: win.frame.midX, y: win.frame.midY)) } }
        let screen = anchorScreen ?? NSScreen.main ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        let h = min(size.height, vf.height - 12)
        var x = vf.maxX - size.width - 10
        if let bw, anchorScreen != nil, bw.occlusionState.contains(.visible) { x = bw.frame.midX - size.width / 2 }
        x = min(max(x, vf.minX + 8), vf.maxX - size.width - 8)
        w.setFrame(NSRect(x: x, y: vf.maxY - h - 6, width: size.width, height: h), display: true)
    }

    private func closePanel() {
        guard let w = panelWindow else { return }
        panelClosedAt = CACurrentMediaTime()
        commitPreview()
        panelMonitors.forEach { NSEvent.removeMonitor($0) }
        panelMonitors = []
        ColorPanel.shared.close()
        w.orderOut(nil)
        w.contentView = nil
        panelWindow = nil
        panel = nil
        thumbWork?.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.purgeIfIdle() }
    }

    private func syncPanel() {
        guard let m = panel else { return }
        m.enabled = enabled
        m.lookID = lookID
        m.intensity = Double(intensity)
        m.style = style(for: lookID)
        m.color = color(for: lookID, space: editingSpace)
        m.customSource = sourcePath != nil
        m.sourceName = sourcePath.map { ($0 as NSString).lastPathComponent } ?? "Current Wallpaper"
        m.perSpace = perSpace
        m.spacesAvailable = Spaces.available
    }

    /// Renders look previews on the actual wallpaper, each in its own saved colours. nil = every look.
    private func renderThumbnails(_ ids: [String]?, delay: Double = 0.06) {
        guard panel != nil, let screen = NSScreen.screens.first else { return }
        thumbWork?.cancel()
        let space = editingSpace
        let url = sourceURL(for: screen, space: space)
        let looks = ids.map { set in allLooks.filter { set.contains($0.id) } } ?? allLooks
        let items: [Settings] = looks.map { l in
            var s = Settings(look: l, intensity: intensity, style: style(for: l.id), fps: 30)
            s.color = color(for: l.id, space: space)
            return s
        }
        let tw = 360, th = Int(360 * screen.frame.height / screen.frame.width)
        panel?.aspect = screen.frame.width / screen.frame.height
        let w = DispatchWorkItem { [weak self] in
            guard let url else { return }
            var img: CGImage?
            if Self.isVideo(url) {
                let g = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                g.appliesPreferredTrackTransform = true
                g.maximumSize = CGSize(width: tw * 2, height: th * 2)
                img = try? g.copyCGImage(at: .zero, actualTime: nil)
            } else if case .image(let i) = Media.load(url, fill: CGSize(width: tw, height: th)) { img = i }
            guard let img else { return }
            let res = GPU.shared.thumbnails(of: img, items, width: tw, height: th, backing: 1)
            DispatchQueue.main.async {
                guard let m = self?.panel else { return }
                for (k, v) in res { m.thumbs[k] = NSImage(cgImage: v, size: NSSize(width: tw / 2, height: th / 2)) }
            }
        }
        thumbWork = w
        thumbQueue.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private func alert(_ title: String, _ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = text; a.runModal()
    }
}

/// Borderless panel that can still take keyboard focus (search field, arrow keys).
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class ClosureItem: NSMenuItem {
    private let fn: () -> Void
    init(_ title: String, _ key: String = "", _ fn: @escaping () -> Void) {
        self.fn = fn
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { fn() }
}

/// Early builds used the bundle id "local.veneer". Copy their settings over once, the first time this
/// id has none of its own. The old domain is left in place.
func migrateLegacyDefaults() {
    let d = UserDefaults.standard
    guard let id = Bundle.main.bundleIdentifier, id != "local.veneer",
          d.persistentDomain(forName: id)?.isEmpty ?? true,
          let old = d.persistentDomain(forName: "local.veneer"), !old.isEmpty else { return }
    d.setPersistentDomain(old, forName: id)
}

migrateLegacyDefaults()
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

/// A value shared between the main thread and a background queue.
final class Locked<T> {
    private var v: T
    private let l = NSLock()
    init(_ v: T) { self.v = v }
    func get() -> T { l.lock(); defer { l.unlock() }; return v }
    func set(_ n: T) { l.lock(); v = n; l.unlock() }
}
