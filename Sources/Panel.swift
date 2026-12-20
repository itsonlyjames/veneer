import AppKit
import SwiftUI

/// Everything the panel shows. The app pushes state in with `sync`; user edits call back into the app.
/// Lives only while the panel is open.
final class PanelModel: ObservableObject {
    struct Actions {
        var setEnabled: (Bool) -> Void
        var selectLook: (String) -> Void
        var setIntensity: (Double) -> Void
        var setStyle: (Int) -> Void
        var setColor: (ColorSettings) -> Void
        var chooseSource: () -> Void
        var useCurrentWallpaper: () -> Void
        var setPerSpace: (Bool) -> Void
        var resetColor: () -> Void
        var showMenu: (NSView?) -> Void
    }

    let actions: Actions
    @Published var enabled = false
    @Published var lookID = "none"
    @Published var intensity = 0.75
    @Published var style = 0
    @Published var color = ColorSettings()
    @Published var sourceName = "Current Wallpaper"
    @Published var customSource = false
    @Published var perSpace = false
    @Published var spacesAvailable = true
    @Published var thumbs: [String: NSImage] = [:]
    @Published var category = "All"
    @Published var query = ""
    @Published var stop = 0                 // selected gradient stop
    @Published var aspect: CGFloat = 16 / 10  // the display's shape, for tile previews

    init(actions: Actions) { self.actions = actions }

    var look: Look { allLooks.first { $0.id == lookID } ?? allLooks[0] }
    var categories: [String] {
        var c = ["All"]
        for l in allLooks where !c.contains(l.category) && l.category != "Original" { c.append(l.category) }
        return c
    }
    var visibleLooks: [Look] {
        allLooks.filter { l in
            (category == "All" || l.category == category || l.id == "none")
                && (query.isEmpty || l.name.localizedCaseInsensitiveContains(query) || l.category.localizedCaseInsensitiveContains(query))
        }
    }

    func editColor(_ f: (inout ColorSettings) -> Void) {
        var c = color; f(&c)
        if c.mode == .original && color.mode == .original && c != color { c.mode = .recolor }   // touching a colour turns colour on
        color = c
        actions.setColor(c)
    }

    func apply(_ p: Palette) {
        editColor { c in
            if c.mode == .original { c.mode = .recolor }
            c.ink = p.ink; c.pos = nil; c.paper = p.paper; c.invert = p.lightPaper
            if p.ink.count == 1 && c.spread == .brightness { c.spread = .linear }
        }
        stop = 0
        ColorPanel.shared.close()
    }

    // MARK: gradient stops

    var selectedStop: Int { min(stop, color.ink.count - 1) }

    /// New stop in the middle of the widest gap, coloured as the gradient already is there.
    func addStop() {
        guard color.ink.count < ColorSettings.maxStops else { return }
        let st = color.sortedStops
        var at = 0.5, mixed = st.first?.0 ?? RGB(1, 1, 1)
        if st.count == 1 { at = st[0].1 < 0.5 ? 1 : 0 }
        else {
            var best = -1.0
            for i in 1..<st.count where st[i].1 - st[i - 1].1 > best {
                best = st[i].1 - st[i - 1].1; at = (st[i].1 + st[i - 1].1) / 2
                let a = st[i - 1].0, b = st[i].0
                mixed = RGB((a.r + b.r) / 2, (a.g + b.g) / 2, (a.b + b.b) / 2)
            }
        }
        editColor { c in
            let p = c.positions
            c.ink.append(mixed); c.pos = p + [at]
        }
        stop = color.ink.count - 1
        editStopColor()
    }

    func removeStop() {
        guard color.ink.count > 1 else { return }
        let i = selectedStop
        editColor { c in
            var p = c.positions
            c.ink.remove(at: i); p.remove(at: i); c.pos = p
        }
        stop = max(0, i - 1)
        if ColorPanel.shared.isOpen { editStopColor() }
    }

    func reverseStops() {
        editColor { c in c.pos = c.positions.map { 1 - $0 } }
    }

    func moveStop(_ i: Int, to x: Double) {
        guard i < color.ink.count else { return }
        editColor { c in
            var p = c.positions
            p[i] = min(1, max(0, (x * 100).rounded() / 100))
            c.pos = p
        }
    }

    /// The system colour panel, pointed at the selected stop. Follows the selection, survives stops being removed.
    func editStopColor() {
        let i = selectedStop
        ColorPanel.shared.open(color.ink[i]) { [weak self] rgb in
            guard let self else { return }
            let j = self.selectedStop
            self.editColor { c in if j < c.ink.count { c.ink[j] = rgb } }
        }
    }

    func editPaperColor() {
        ColorPanel.shared.open(color.paper) { [weak self] rgb in self?.editColor { $0.paper = rgb } }
    }
}

// MARK: - Views

struct PanelView: View {
    @ObservedObject var m: PanelModel
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    lookPicker
                    if m.look.id != "none" { adjust }
                    colorSection
                }
                .padding(14)
            }
            Divider().opacity(0.5)
            footer
        }
        .frame(width: 404)
        .frame(minHeight: 420, idealHeight: 660, maxHeight: 660)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.1)))
        .onKeyPress(.leftArrow) { step(-1); return .handled }
        .onKeyPress(.rightArrow) { step(1); return .handled }
    }

    private func step(_ d: Int) {
        guard !searchFocused else { return }
        let list = m.visibleLooks
        guard let i = list.firstIndex(where: { $0.id == m.lookID }) else { return }
        let j = (i + d + list.count) % list.count
        m.lookID = list[j].id; m.actions.selectLook(list[j].id)
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo.artframe").font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
            Text("Veneer").font(.system(size: 14, weight: .semibold))
            Spacer()
            Menu {
                Button("Current Wallpaper") { m.actions.useCurrentWallpaper() }
                Button("Choose Image or Video…") { m.actions.chooseSource() }
            } label: {
                Label(m.sourceName, systemImage: m.customSource ? "photo" : "desktopcomputer")
                    .lineLimit(1).truncationMode(.middle).frame(maxWidth: 150)
            }
            .menuStyle(.borderlessButton).fixedSize().help("Wallpaper source")
            Toggle("", isOn: Binding(get: { m.enabled }, set: { m.enabled = $0; m.actions.setEnabled($0) }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small).help("Turn Veneer on or off (⌃⌥⌘O)")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    // MARK: looks

    private var lookPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(m.categories, id: \.self) { c in
                            Chip(title: c, on: m.category == c) { m.category = c }
                        }
                    }
                }
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.system(size: 11))
                    TextField("Search", text: $m.query).textFieldStyle(.plain).font(.system(size: 12))
                        .focused($searchFocused).frame(width: 70)
                }
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.6)))
            }
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 10) {
                        ForEach(m.visibleLooks, id: \.id) { l in
                            LookTile(look: l, image: m.thumbs[l.id], selected: l.id == m.lookID, aspect: m.aspect)
                                .id(l.id)
                                .onTapGesture { m.lookID = l.id; m.actions.selectLook(l.id) }
                        }
                    }
                    .padding(2)
                }
                .frame(height: 246)
                .onAppear { proxy.scrollTo(m.lookID, anchor: .center) }
            }
        }
    }

    // MARK: intensity + style

    private var adjust: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(m.look.name).font(.system(size: 13, weight: .semibold))
                if m.look.animated { Text("LIVE").font(.system(size: 9, weight: .bold)).padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.2))).foregroundStyle(Color.accentColor) }
                Spacer()
                Text("\(Int(m.intensity * 100))%").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { m.intensity }, set: { m.intensity = $0; m.actions.setIntensity($0) }), in: 0...1)
                .controlSize(.small)
            if !m.look.styles.isEmpty {
                Picker("", selection: Binding(get: { m.style }, set: { m.style = $0; m.actions.setStyle($0) })) {
                    ForEach(Array(m.look.styles.enumerated()), id: \.offset) { i, s in Text(s).tag(i) }
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small)
            }
        }
    }

    // MARK: colour

    private var colorSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Colour").font(.system(size: 13, weight: .semibold))
                if m.color.mode != .original {
                    Button { m.actions.resetColor() } label: { Image(systemName: "arrow.counterclockwise").font(.system(size: 11, weight: .semibold)) }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).help("Reset this coat's colour")
                        .transition(.opacity)
                }
                Spacer()
                Picker("", selection: Binding(get: { m.color.mode }, set: { v in m.editColor { $0.mode = v } })) {
                    Text("Original").tag(ColorSettings.Mode.original)
                    Text("Recolor").tag(ColorSettings.Mode.recolor)
                    Text("Tint").tag(ColorSettings.Mode.tint)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 220).controlSize(.small)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.fixed(30), spacing: 9), count: 9), alignment: .leading, spacing: 9) {
                ForEach(Palette.all) { p in
                    Swatch(palette: p, selected: m.color.mode != .original && m.color.ink == p.ink && m.color.paper == p.paper)
                        .onTapGesture { m.apply(p) }
                        .help(p.id)
                }
            }

            if m.color.mode != .original {
                VStack(alignment: .leading, spacing: 10) {
                    row("Ink") {
                        HStack(spacing: 8) {
                            GradientEditor(m: m).frame(height: 30)
                            Button { m.addStop() } label: { Image(systemName: "plus") }
                                .buttonStyle(.borderless).disabled(m.color.ink.count >= ColorSettings.maxStops).help("Add a colour stop")
                            Button { m.removeStop() } label: { Image(systemName: "minus") }
                                .buttonStyle(.borderless).disabled(m.color.ink.count <= 1).help("Remove the selected stop")
                            Button { m.reverseStops() } label: { Image(systemName: "arrow.left.arrow.right") }
                                .buttonStyle(.borderless).disabled(m.color.ink.count <= 1).help("Reverse the gradient")
                        }
                    }
                    if m.color.ink.count > 1 {
                        row("Gradient") {
                            Picker("", selection: Binding(get: { m.color.spread }, set: { v in m.editColor { $0.spread = v } })) {
                                Text("Across").tag(ColorSettings.Spread.linear)
                                Text("Radial").tag(ColorSettings.Spread.radial)
                                Text("By Brightness").tag(ColorSettings.Spread.brightness)
                            }
                            .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                        }
                        if m.color.spread == .linear {
                            row("Angle") {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.right").rotationEffect(.degrees(m.color.angle)).frame(width: 16)
                                        .foregroundStyle(.secondary)
                                    Slider(value: Binding(get: { m.color.angle }, set: { v in m.editColor { $0.angle = (v / 15).rounded() * 15 } }),
                                           in: 0...345).controlSize(.small)
                                    Text("\(Int(m.color.angle))°").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).frame(width: 34, alignment: .trailing)
                                }
                            }
                        }
                    }
                    if m.color.mode == .recolor {
                        row("Paper") {
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: m.color.paper.nsColor))
                                    .frame(width: 34, height: 20)
                                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.3)))
                                    .contentShape(Rectangle()).onTapGesture { m.editPaperColor() }
                                    .help("Pick a paper colour")
                                ForEach(Palette.papers, id: \.hex) { p in
                                    Circle().fill(Color(nsColor: p.nsColor)).frame(width: 16, height: 16)
                                        .overlay(Circle().strokeBorder(.primary.opacity(m.color.paper == p ? 0.9 : 0.2), lineWidth: m.color.paper == p ? 2 : 1))
                                        .onTapGesture { m.editColor { c in c.paper = p; c.invert = Palette(id: "", ink: [], paper: p).lightPaper } }
                                }
                                Spacer()
                                Toggle("Ink on light paper", isOn: Binding(get: { m.color.invert }, set: { v in m.editColor { $0.invert = v } }))
                                    .toggleStyle(.checkbox).controlSize(.small).font(.system(size: 11))
                                    .help("For coats drawn dark-on-light, like Pencil or Halftone")
                            }
                        }
                    }
                    row("Strength") {
                        Slider(value: Binding(get: { m.color.strength }, set: { v in m.editColor { $0.strength = v } }), in: 0...1)
                            .controlSize(.small)
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: m.color.mode)
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
            content()
        }
    }

    // MARK: footer

    private var footer: some View {
        HStack(spacing: 10) {
            Picker("", selection: Binding(get: { m.perSpace }, set: { m.perSpace = $0; m.actions.setPerSpace($0) })) {
                Text("All Spaces").tag(false)
                Text("This Space only").tag(true)
            }
            .pickerStyle(.menu).labelsHidden().fixedSize().controlSize(.small).disabled(!m.spacesAvailable)
            .help("Same wallpaper on every Space, or a separate one per Space")
            Spacer()
            Text("← → to browse").font(.system(size: 10)).foregroundStyle(.tertiary)
            MenuButton { m.actions.showMenu($0) }.frame(width: 22, height: 22)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

// MARK: - Pieces

private struct Chip: View {
    let title: String, on: Bool, action: () -> Void
    var body: some View {
        Text(title).font(.system(size: 11, weight: on ? .semibold : .regular))
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(Capsule().fill(on ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.06)))
            .foregroundStyle(on ? Color.accentColor : .primary)
            .contentShape(Capsule()).onTapGesture(perform: action)
    }
}

private struct LookTile: View {
    let look: Look, image: NSImage?, selected: Bool, aspect: CGFloat
    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                // The column decides the width; the display's shape (clamped so ultrawide and portrait tiles stay
                // readable) decides the height. The image fills that box and never pushes it wider.
                Rectangle().fill(.quaternary)
                    .aspectRatio(min(max(aspect, 1.3), 2.4), contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .overlay {
                        if let image { Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill) }
                    }
                    .clipped()
                if look.animated {
                    Image(systemName: "play.fill").font(.system(size: 7)).padding(4)
                        .background(Circle().fill(.black.opacity(0.45))).foregroundStyle(.white).padding(4)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Color.accentColor : .primary.opacity(0.08), lineWidth: selected ? 2.5 : 1))
            Text(look.name).font(.system(size: 10.5, weight: selected ? .semibold : .regular)).lineLimit(1)
                .foregroundStyle(selected ? .primary : .secondary)
        }
        .contentShape(Rectangle())
    }
}

private struct Swatch: View {
    let palette: Palette, selected: Bool
    var body: some View {
        ZStack {
            Circle().fill(Color(nsColor: palette.paper.nsColor))
            Circle().inset(by: 4).fill(LinearGradient(colors: palette.ink.map { Color(nsColor: $0.nsColor) },
                                                      startPoint: .topLeading, endPoint: .bottomTrailing))
        }
        .frame(width: 28, height: 28)
        .overlay(Circle().strokeBorder(selected ? Color.accentColor : .primary.opacity(0.15), lineWidth: selected ? 2.5 : 1))
        .scaleEffect(selected ? 1.06 : 1)
        .contentShape(Circle())
    }
}

/// The ink gradient as a bar with a handle per stop. Drag a handle to move where that colour sits,
/// click it to select and recolour it. In a gradient map the paper is drawn at the dark end.
private struct GradientEditor: View {
    @ObservedObject var m: PanelModel
    @State private var dragging: Int?

    private var paperLead: Bool { m.color.mode == .recolor && m.color.spread == .brightness }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width - 14, pos = m.color.positions
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 5).fill(gradient)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.primary.opacity(0.15)))
                    .frame(height: 14).padding(.horizontal, 7)
                ForEach(m.color.ink.indices, id: \.self) { i in
                    let sel = i == m.selectedStop
                    Circle().fill(Color(nsColor: m.color.ink[i].nsColor))
                        .frame(width: sel ? 16 : 13, height: sel ? 16 : 13)
                        .overlay(Circle().strokeBorder(.white, lineWidth: 2))
                        .overlay(Circle().strokeBorder(sel ? Color.accentColor : .black.opacity(0.35), lineWidth: sel ? 1.5 : 0.5).padding(-1.5))
                        .shadow(color: .black.opacity(0.4), radius: 1.5, y: 1)
                        .frame(width: 22, height: 30)
                        .contentShape(Rectangle())
                        .position(x: 7 + w * pos[min(i, pos.count - 1)], y: 15)
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("grad"))
                            .onChanged { v in
                                if dragging == nil { dragging = i; m.stop = i }
                                m.moveStop(i, to: Double((v.location.x - 7) / w))
                            }
                            .onEnded { _ in dragging = nil })
                        .simultaneousGesture(TapGesture().onEnded { m.stop = i; m.editStopColor() })
                        .help("Drag to move · click to change colour")
                }
            }
            .coordinateSpace(name: "grad")
        }
    }

    private var gradient: LinearGradient {
        var stops = m.color.sortedStops.map { Gradient.Stop(color: Color(nsColor: $0.0.nsColor), location: $0.1) }
        if paperLead { stops.insert(.init(color: Color(nsColor: m.color.paper.nsColor), location: 0), at: 0) }
        if stops.count == 1 { stops.append(.init(color: stops[0].color, location: 1)) }
        return LinearGradient(stops: stops, startPoint: .leading, endPoint: .trailing)
    }
}

/// One owner for the shared NSColorPanel: always edits whatever the panel last pointed it at, so removing a
/// stop never leaves a colour well bound to a stop that no longer exists.
final class ColorPanel: NSObject {
    static let shared = ColorPanel()
    private var apply: ((RGB) -> Void)?
    var isOpen: Bool { NSColorPanel.sharedColorPanelExists && NSColorPanel.shared.isVisible }

    func open(_ c: RGB, _ apply: @escaping (RGB) -> Void) {
        let p = NSColorPanel.shared
        self.apply = nil
        p.setTarget(nil); p.setAction(nil)
        p.showsAlpha = false
        p.isContinuous = true
        p.color = c.nsColor
        self.apply = apply
        p.setTarget(self); p.setAction(#selector(changed(_:)))
        p.level = .popUpMenu           // above the Veneer panel
        p.orderFront(nil)
    }

    func close() {
        apply = nil
        guard NSColorPanel.sharedColorPanelExists else { return }
        NSColorPanel.shared.setTarget(nil); NSColorPanel.shared.setAction(nil)
        NSColorPanel.shared.orderOut(nil)
    }

    @objc private func changed(_ p: NSColorPanel) { apply?(RGB(p.color)) }
}

/// Hosting view that takes the first click: buttons work even while the colour panel has focus.
final class FirstMouseHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Opens the app's full menu (frame rate, battery, login, quit) from the panel.
private struct MenuButton: NSViewRepresentable {
    let action: (NSView?) -> Void
    func makeNSView(context: Context) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "More")!,
                         target: context.coordinator, action: #selector(Coordinator.click(_:)))
        b.isBordered = false
        return b
    }
    func updateNSView(_ v: NSButton, context: Context) { context.coordinator.action = action }
    func makeCoordinator() -> Coordinator { Coordinator(action: action) }
    final class Coordinator: NSObject {
        var action: (NSView?) -> Void
        init(action: @escaping (NSView?) -> Void) { self.action = action }
        @objc func click(_ s: NSButton) { action(s) }
    }
}
