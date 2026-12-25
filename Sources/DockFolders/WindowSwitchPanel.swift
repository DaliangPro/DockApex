import AppKit

/// ⌥Tab 的面板：屏幕正中一块和应用栏同款的玻璃，每行五个窗口，选中的铺强调色。不接键盘，不激活本应用。
@MainActor
final class WindowSwitchPanel {
    var onPoint: ((Int) -> Void)?
    var onPick: ((Int) -> Void)?
    private(set) var isPresented = false
    private let window: SwitchWindow
    private let surface: PopupSurfaceView
    let content = WindowSwitchGridView()
    /// 弹出时会冲过头一点，四周留出余地。
    private static let margin: CGFloat = 24
    private var generation = 0
    /// 盖过应用栏和它的菜单。检查时放到壁纸后面。
    static var level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 6)

    init() {
        window = SwitchWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "DockApex · 切换窗口"; window.setAccessibilityTitle(window.title)
        window.isReleasedWhenClosed = false; window.isOpaque = false; window.backgroundColor = .clear
        window.hasShadow = false; window.hidesOnDeactivate = false; window.animationBehavior = .none
        window.acceptsMouseMovedEvents = true
        window.level = Self.level
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        surface = PopupSurfaceView(content: content, radius: WindowSwitchGridView.radius, dockGlass: true, frosted: true)
        window.contentView = surface
        content.onPoint = { [weak self] in self?.onPoint?($0) }
        content.onPick = { [weak self] in self?.onPick?($0) }
    }

    /// 检查程序拍图用。
    var windowNumber: Int { window.windowNumber }
    var frame: CGRect { window.frame.insetBy(dx: Self.margin, dy: Self.margin) }

    func present(_ windows: [SwitchableWindow], icons: [Int32: NSImage], thumbnails: [UInt32: CGImage], grid: WindowSwitchGrid, selected: Int, on screen: NSScreen) {
        generation += 1
        isPresented = true
        content.configure(windows, icons: icons, thumbnails: thumbnails, grid: grid, selected: selected)
        let size = grid.size, area = screen.visibleFrame
        let origin = CGPoint(x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded())
        window.setFrame(CGRect(origin: origin, size: size).insetBy(dx: -Self.margin, dy: -Self.margin), display: false)
        surface.configureContent(frame: CGRect(origin: CGPoint(x: Self.margin, y: Self.margin), size: size), expandedCanvas: true)
        surface.layoutSubtreeIfNeeded()
        window.alphaValue = 1
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let small = CGAffineTransform(scaleX: 0.94, y: 0.94)
        surface.setPresentation(transform: .identity, opacity: 1, duration: 0.26, fromTransform: reduced ? .identity : small, fromOpacity: 0)
        window.orderFrontRegardless()
    }

    /// 马上让出画面：整扇窗口很快淡掉，不挡着切过去的窗口。
    func dismiss() {
        guard isPresented else { return }
        isPresented = false
        generation += 1
        let token = generation
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == token else { return }
                self.window.orderOut(nil)
                // 画面只留在切换器那一份里，面板不另外攒着。
                self.content.clear()
            }
        }
    }

    func select(_ index: Int) { content.select(index) }
    func setThumbnail(_ image: CGImage, for number: UInt32) { content.setThumbnail(image, for: number) }
}

@MainActor
private final class SwitchWindow: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class WindowSwitchGridView: NSView {
    /// 面板 24，减内边距 8 是格子的 16，再减 7 是画面的 9，三层同心。
    static let radius: CGFloat = 24
    var onPoint: ((Int) -> Void)?
    var onPick: ((Int) -> Void)?
    private var tiles: [WindowSwitchTile] = []

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // 只认指针真的移动：面板弹在指针下面时不抢键盘选的那个。
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel("切换窗口")
    }

    required init?(coder: NSCoder) { nil }

    func configure(_ windows: [SwitchableWindow], icons: [Int32: NSImage], thumbnails: [UInt32: CGImage], grid: WindowSwitchGrid, selected: Int) {
        clear()
        let scale = window?.backingScaleFactor ?? 2
        tiles = windows.enumerated().map { index, info in
            let tile = WindowSwitchTile(info, icon: icons[info.pid] ?? NSImage(), picture: grid.pictureSize, scale: scale)
            tile.frame = grid.frame(index)
            tile.isSelected = index == selected
            tile.setImage(thumbnails[info.number])
            addSubview(tile)
            return tile
        }
    }

    func clear() {
        for tile in tiles { tile.removeFromSuperview() }
        tiles = []
    }

    var tileCount: Int { tiles.count }
    var pictureCount: Int { tiles.filter(\.hasPicture).count }
    var selectedIndexes: [Int] { tiles.indices.filter { tiles[$0].isSelected } }

    func select(_ index: Int) { for (offset, tile) in tiles.enumerated() { tile.isSelected = offset == index } }
    func setThumbnail(_ image: CGImage, for number: UInt32) { tiles.first { $0.info.number == number }?.setImage(image) }

    private func index(_ event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        return tiles.firstIndex { $0.frame.contains(point) }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseMoved(with event: NSEvent) { if let index = index(event) { onPoint?(index) } }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if let index = index(event) { onPick?(index) } }
}

/// 一个窗口：画面，底下一行图标、标题和在哪儿。
@MainActor
private final class WindowSwitchTile: NSView {
    let info: SwitchableWindow
    private(set) var hasPicture = false
    private let icon: NSImage
    private let box: CGRect
    private let imageLayer = CALayer()
    private let badge = NSImageView()
    private let title: GlassLabel
    private let note: GlassLabel?
    var isSelected = false {
        didSet {
            guard isSelected != oldValue else { return }
            needsDisplay = true
            title.isOnAccent = isSelected; note?.isOnAccent = isSelected
        }
    }

    override var isFlipped: Bool { true }

    init(_ info: SwitchableWindow, icon: NSImage, picture: CGSize, scale: CGFloat) {
        self.info = info; self.icon = icon
        let edge = WindowSwitchGrid.tilePadding
        box = CGRect(x: edge, y: edge, width: picture.width, height: picture.height)
        title = GlassLabel.make(info.title, font: .systemFont(ofSize: 12))
        note = info.note.map { GlassLabel.make($0, font: .systemFont(ofSize: 11), color: GlassInk.secondary) }
        super.init(frame: CGRect(x: 0, y: 0, width: picture.width + edge * 2, height: picture.height + WindowSwitchGrid.captionHeight))
        wantsLayer = true
        layer?.contentsScale = scale
        imageLayer.contentsScale = scale
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.cornerCurve = .continuous
        imageLayer.masksToBounds = true
        imageLayer.minificationFilter = .trilinear
        layer?.addSublayer(imageLayer)
        badge.image = icon; badge.imageScaling = .scaleProportionallyUpOrDown
        let line = CGRect(x: box.minX + 1, y: box.maxY + 6, width: box.width - 3, height: WindowSwitchGrid.captionLine)
        badge.frame = CGRect(x: line.minX, y: line.midY - 8.5, width: 17, height: 17)
        addSubview(badge)
        var right = line.maxX
        if let note {
            let size = note.fittingSize
            note.frame = CGRect(x: right - size.width, y: line.midY - size.height / 2, width: size.width, height: size.height)
            right = note.frame.minX - 6
            addSubview(note)
        }
        title.lineBreakMode = .byTruncatingTail
        let height = title.fittingSize.height
        title.frame = CGRect(x: badge.frame.maxX + 5, y: line.midY - height / 2, width: max(0, right - badge.frame.maxX - 5), height: height)
        addSubview(title)
        setAccessibilityElement(true); setAccessibilityRole(.button)
        setAccessibilityLabel(info.title + (info.note.map { "，" + $0 } ?? ""))
    }

    required init?(coder: NSCoder) { nil }

    /// 画面等比放进框里；还没截到时框中间放 App 图标。
    func setImage(_ image: CGImage?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        hasPicture = image != nil; needsDisplay = true
        if let image {
            let ratio = min(box.width / CGFloat(image.width), box.height / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * ratio, height: CGFloat(image.height) * ratio)
            imageLayer.contents = image
            imageLayer.frame = CGRect(x: box.midX - size.width / 2, y: box.midY - size.height / 2, width: size.width, height: size.height)
            imageLayer.cornerRadius = 9
        } else {
            let side = min(60, box.height * 0.6)
            var area = CGRect(x: 0, y: 0, width: side * 2, height: side * 2)
            imageLayer.contents = icon.cgImage(forProposedRect: &area, context: nil, hints: nil)
            imageLayer.frame = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
            imageLayer.cornerRadius = 0
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isSelected {
            NSColor.controlAccentColor.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).fill()
        } else if !hasPicture {
            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: box, xRadius: 9, yRadius: 9).fill()
        }
    }
}
