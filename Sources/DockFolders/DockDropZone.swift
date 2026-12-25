import AppKit

/// 指针附近那条应用栏此刻的样子，都是屏幕坐标。
@MainActor
struct DockDropZoneSpot {
    let bar: CGRect
    /// 收纳栏图标。
    let icon: CGRect
    let site: DockGrowthSite
    /// 正展开着菜单或别的面板。
    let isBusy: Bool
    /// 指针正对着的图标。
    let hitID: String?
}

enum DockDropAction: Int, CaseIterable, Sendable {
    case shelf, airDrop
    var name: String { self == .shelf ? "放进收纳栏" : "隔空投送" }
}

/// 拖着文件在应用栏附近停一会儿，从收纳栏上方的玻璃里长出两格：放进收纳栏、隔空投送。
@MainActor
final class DockDropZoneController {
    struct Host {
        /// 栏上的收纳栏；没有时不弹。
        var shelfID: () -> String?
        var spot: (_ id: String, _ point: CGPoint) -> DockDropZoneSpot?
        var claim: (_ id: String, _ point: CGPoint) -> Void
        var visibility: (Bool) -> Void
        var drop: (DockDropAction, [URL]) -> Void
    }

    /// 正拖着的文件。图标在后台先取好：主线程上取图标要等系统的图标服务。
    struct Payload: @unchecked Sendable {
        let urls: [URL]
        let icons: [URL: NSImage]
    }
    /// 读拖动剪贴板的办法；检查程序换成假的。
    var readPayload: @Sendable () -> Payload? = { DockDropZoneController.read() }
    private enum Reading { case none, waiting(Int), ready(Int, Payload?) }

    private let host: Host
    private var monitor: Any?
    /// 按下鼠标时拖动剪贴板的计数；之后变了，才是真的在拖东西，而不是挪窗口、选文字。
    private var baseline: Int?
    private var reading = Reading.none
    private var dwell = DockDropZoneDwell()
    private var timer: Timer?
    private var window: NSPanel?
    private var presentation: PopupPresentation?
    private let view = DockDropZoneView(frame: CGRect(origin: .zero, size: DockDropZoneLayout.size))
    private(set) var isVisible = false
    private var shownAt = CGPoint.zero
    private var releasedAt: TimeInterval?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(host: Host) {
        self.host = host
        view.onDrop = { [weak self] action, urls in self?.dropped(action, urls) }
        view.shelfFrame = { [weak self] in
            guard let self, let id = self.host.shelfID() else { return nil }
            return self.host.spot(id, self.shownAt)?.icon
        }
    }

    /// 只听别的 App 里的拖动；从自己的面板里拖出来的收不到，不会把刚拖出来的又往回收。
    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged]) { [weak self] event in
            let began = event.type == .leftMouseDown
            MainActor.assumeIsolated { began ? self?.pressed() : self?.dragged() }
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        end(animated: false)
    }

    private func pressed() {
        baseline = NSPasteboard(name: .drag).changeCount
        reading = .none
        end()
    }

    private func dragged() {
        guard timer == nil, let baseline, NSPasteboard(name: .drag).changeCount != baseline else { return }
        let point = NSEvent.mouseLocation
        guard let id = host.shelfID(), let spot = host.spot(id, point), DockDropZoneDwell.isNear(point, bar: spot.bar) else { return }
        dwell.reset(); releasedAt = nil
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        tick()
    }

    private func tick() { update(at: NSEvent.mouseLocation, pressed: NSEvent.pressedMouseButtons & 1 != 0) }

    func update(at point: CGPoint, pressed: Bool) {
        guard pressed else {
            // 松在格子里时系统随后才把文件交过来，等它；松在别处马上收。
            let released = releasedAt ?? now
            releasedAt = released
            if !view.isTargeted || now - released > 1 { end() }
            return
        }
        guard let id = host.shelfID(), let spot = host.spot(id, point) else { end(); return }
        if isVisible {
            let size = DockDropZoneLayout.size
            let zone = CGRect(x: spot.icon.midX - size.width / 2, y: spot.bar.maxY, width: size.width, height: size.height).union(window?.frame ?? .null)
            if !DockDropZoneDwell.keeps(point, bar: spot.bar, zone: zone) { end() }
            return
        }
        guard DockDropZoneDwell.isNear(point, bar: spot.bar) else { end(); return }
        // 正对着别的图标时，用户多半是要放进它；收纳栏自己和空隙可以弹。
        let eligible = spot.hitID == nil || spot.hitID == id
        prepare()
        guard dwell.update(at: point, time: now, eligible: eligible), !spot.isBusy, let payload = readyPayload else { return }
        show(id: id, spot: spot, payload: payload, at: point)
    }

    /// 趁停留的这一会儿在后台认出拖的是什么。
    private func prepare() {
        let count = NSPasteboard(name: .drag).changeCount
        switch reading {
        case .waiting(count), .ready(count, _): return
        default: break
        }
        reading = .waiting(count)
        let read = readPayload
        Task.detached(priority: .userInitiated) {
            let payload = read()
            await MainActor.run { [weak self] in
                guard let self, case .waiting(count) = self.reading else { return }
                self.reading = .ready(count, payload)
            }
        }
    }

    private var readyPayload: Payload? { if case .ready(_, let payload) = reading { payload } else { nil } }

    /// 只认文件：App 照旧拖到栏上固定；废纸篓里的不收，清空后就没了。
    nonisolated private static func read() -> Payload? {
        let pasteboard = NSPasteboard(name: .drag)
        guard pasteboard.types?.contains(.fileURL) == true,
              let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] else { return nil }
        guard accepts(urls) else { return nil }
        let icons = urls.prefix(6).map { ($0, NSWorkspace.shared.icon(forFile: $0.path)) }
        return Payload(urls: urls, icons: Dictionary(icons, uniquingKeysWith: { first, _ in first }))
    }

    nonisolated static func accepts(_ urls: [URL]) -> Bool {
        !urls.isEmpty && !urls.contains { $0.pathExtension.lowercased() == "app" || TrashContents.contains($0) }
    }

    func show(id: String, spot: DockDropZoneSpot, payload: Payload, at point: CGPoint) {
        if window == nil { makeWindow() }
        guard let presentation else { return }
        host.claim(id, point)
        shownAt = point
        view.reset(icons: payload.icons)
        isVisible = true
        host.visibility(true)
        presentation.site = spot.site
        presentation.showsArrow = false
        let visible = NSScreen.screens.first { $0.frame.contains(point) }?.visibleFrame ?? spot.bar
        // 比应用栏还宽、或系统要求减少透明时长不出来，单独弹在收纳栏上方。
        let layout = DockWidgetPanelGeometry.layout(anchor: spot.icon, contentHeight: DockDropZoneLayout.size.height, position: .bottom,
                                                    visible: visible, minimumWidth: DockDropZoneLayout.size.width)
        presentation.setLayout(frame: layout.frame, anchor: spot.icon, position: .bottom)
        presentation.present()
    }

    private func end(animated: Bool = true) {
        timer?.invalidate(); timer = nil
        dwell.reset(); releasedAt = nil
        guard isVisible else { return }
        isVisible = false
        view.endTargeting()
        presentation?.dismiss(animated: animated) {}
        host.visibility(false)
    }

    func hide(animated: Bool = true) { end(animated: animated) }

    private func dropped(_ action: DockDropAction, _ urls: [URL]) {
        // 文件先飞到位，玻璃再收，看得出放到了哪里。
        timer?.invalidate(); timer = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + DockDropZoneView.flight) { [weak self] in
            guard let self else { return }
            self.end()
            if DockDropZoneController.accepts(urls) { self.host.drop(action, urls) }
        }
    }

    private func makeWindow() {
        let window = NSPanel(contentRect: CGRect(origin: .zero, size: DockDropZoneLayout.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "DockApex · 投放区"
        window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = false; window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 3)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        let surface = PopupSurfaceView(content: view, radius: DockGlassGrownShape.topRadius, dockGlass: true)
        window.contentView = surface
        let presentation = PopupPresentation(panel: window, surface: surface)
        presentation.takesKey = false
        // 不是悬停带出来的：指针在格子上时应用栏不放大，栏上让出空位时跟着收纳栏挪。
        presentation.followsHover = false
        presentation.onEvicted = { [weak self] in self?.end(animated: false) }
        self.window = window; self.presentation = presentation
    }
}

/// 投放区的两格。接收文件，指针在哪一格就亮哪一格。
@MainActor
final class DockDropZoneView: NSView {
    static let flight: TimeInterval = 0.26
    /// 拖着的文件在格子上时缩到这么大、画在指针上方，格子里的字才看得见。
    static let iconSize: CGFloat = 36

    var onDrop: ((DockDropAction, [URL]) -> Void)?
    var shelfFrame: (() -> CGRect?)?
    private let cells = DockDropAction.allCases.map { DockDropCell(action: $0) }
    private var icons: [URL: NSImage] = [:]
    private(set) var target: DockDropAction?
    /// 已经松手接收，文件正飞过去：这一格一直亮到收起。
    private var isReceiving = false
    /// 指针正拖着文件停在某一格上。
    var isTargeted: Bool { target != nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (index, cell) in cells.enumerated() { cell.frame = DockDropZoneLayout.cellFrame(index); addSubview(cell) }
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(true); setAccessibilityRole(.group); setAccessibilityLabel("拖放文件：放进收纳栏，或隔空投送")
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    func reset(icons: [URL: NSImage]) { self.icons = icons; isReceiving = false; setTarget(nil, animated: false) }
    func endTargeting() { isReceiving = false; setTarget(nil) }

    func setTarget(_ action: DockDropAction?, animated: Bool = true) {
        target = action
        for cell in cells { cell.setLit(cell.action == action, animated: animated) }
    }

    private func action(_ sender: NSDraggingInfo) -> DockDropAction? {
        // 玻璃还没长好、格子没显出来时不接，免得碰巧松手放错地方。
        guard alphaValue > 0.5 else { return nil }
        return DockDropZoneLayout.index(at: convert(sender.draggingLocation, from: nil)).flatMap(DockDropAction.init)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let action = action(sender)
        if action != target { setTarget(action) }
        return action == nil ? [] : DockMotionSurface.referenceOperation(sender.draggingSourceOperationMask)
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { if !isReceiving { setTarget(nil) } }
    override func draggingEnded(_ sender: NSDraggingInfo) { if !isReceiving { setTarget(nil) } }

    /// 系统在适合换图的时候调用：文件缩成小图标，画在指针上方；离开后系统自己换回原样。
    override func updateDraggingItemsForDrag(_ sender: NSDraggingInfo?) {
        guard let sender else { return }
        let point = convert(sender.draggingLocation, from: nil), size = Self.iconSize
        place(sender) { index in
            let shift = CGFloat(min(index, 3)) * 3
            return CGRect(x: point.x - size / 2 + shift, y: point.y + 2 - shift, width: size, height: size)
        }
    }

    private func place(_ sender: NSDraggingInfo, _ frame: (Int) -> CGRect) {
        let icons = icons
        var frames: [CGRect] = []
        for index in 0..<max(1, sender.numberOfValidItemsForDrop) { frames.append(frame(index)) }
        sender.enumerateDraggingItems(options: [], for: self, classes: [NSURL.self], searchOptions: [.urlReadingFileURLsOnly: true]) { item, index, _ in
            guard let url = item.item as? URL, let icon = icons[url] else { return }
            item.setDraggingFrame(frames[min(index, frames.count - 1)], contents: icon)
        }
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let action = action(sender) else { return false }
        setTarget(action)
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return true }
        // 收纳栏那格：文件飞进栏上的收纳篮；隔空投送那格：落到图标上。
        let end: CGRect
        if action == .shelf, let window, let frame = shelfFrame?() {
            end = convert(window.convertFromScreen(frame), from: nil).insetBy(dx: frame.width * 0.3, dy: frame.height * 0.3)
        } else {
            let cell = DockDropZoneLayout.cellFrame(action.rawValue)
            end = CGRect(x: cell.midX - 6, y: cell.midY + DockDropCell.symbolRise - 6, width: 12, height: 12)
        }
        sender.animatesToDestination = true
        place(sender) { _ in end }
        return true
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard let target, !urls.isEmpty else { return false }
        isReceiving = true
        onDrop?(target, urls)
        return true
    }
}

/// 一格：平时一块淡底，亮起时铺自己的颜色、描同色的边、微微放大；图标和字不跟着放大。
@MainActor
final class DockDropCell: NSView {
    static let symbolRise: CGFloat = 12
    let action: DockDropAction
    private let base = CALayer(), tint = CALayer()
    private let face: DockDropCellFace
    private(set) var isLit = false

    init(action: DockDropAction) {
        self.action = action
        face = DockDropCellFace(action: action)
        super.init(frame: CGRect(origin: .zero, size: DockDropZoneLayout.cell))
        wantsLayer = true
        clipsToBounds = false
        for layer in [base, tint] {
            layer.frame = bounds; layer.cornerRadius = DockDropZoneLayout.radius
            self.layer?.addSublayer(layer)
        }
        base.borderWidth = 1; tint.borderWidth = 1.75; tint.opacity = 0
        addSubview(face)
        face.place(in: bounds)
        recolor()
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    static func color(_ action: DockDropAction, dark: Bool) -> NSColor {
        switch (action, dark) {
        case (.shelf, false): NSColor(srgbRed: 0x0f / 255, green: 0x9f / 255, blue: 0x8a / 255, alpha: 1)
        case (.shelf, true): NSColor(srgbRed: 0x63 / 255, green: 0xe2 / 255, blue: 0xc6 / 255, alpha: 1)
        case (.airDrop, false): NSColor(srgbRed: 0x0a / 255, green: 0x72 / 255, blue: 0xf0 / 255, alpha: 1)
        case (.airDrop, true): NSColor(srgbRed: 0x6f / 255, green: 0xb3 / 255, blue: 0xff / 255, alpha: 1)
        }
    }

    private func recolor() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let color = Self.color(action, dark: dark)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        base.backgroundColor = NSColor(white: 1, alpha: dark ? 0.06 : 0.20).cgColor
        base.borderColor = NSColor(white: 1, alpha: dark ? 0.10 : 0.38).cgColor
        tint.backgroundColor = color.withAlphaComponent(dark ? 0.26 : 0.22).cgColor
        tint.borderColor = color.cgColor
        CATransaction.commit()
        face.needsDisplay = true
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); recolor() }

    func setLit(_ lit: Bool, animated: Bool) {
        guard lit != isLit else { return }
        isLit = lit
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(0.16)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        let scale: CGFloat = lit && !reduce ? 1.035 : 1
        for layer in [base, tint] { layer.transform = CATransform3DMakeScale(scale, scale, 1) }
        tint.opacity = lit ? 1 : 0
        CATransaction.commit()
    }
}

/// 格子里的图标和字。
@MainActor
final class DockDropCellFace: GlassCanvasView {
    private let action: DockDropAction

    init(action: DockDropAction) { self.action = action; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    override func draw(_ dirtyRect: NSRect) {
        let area = CGRect(origin: .zero, size: DockDropZoneLayout.cell)
        let symbol = action == .shelf ? NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: nil) : DockWidgetDrawing.airDropSymbol
        DockWidgetDrawing.draw(symbol: symbol, pointSize: 20, weight: .semibold, color: DockDropCell.color(action, dark: DockWidgetDrawing.isDark),
                               center: CGPoint(x: area.midX, y: area.midY + DockDropCell.symbolRise))
        let attributes = GlassInk.attributes(.systemFont(ofSize: 12, weight: .semibold))
        let size = (action.name as NSString).size(withAttributes: attributes)
        (action.name as NSString).draw(at: CGPoint(x: area.midX - size.width / 2, y: area.midY - 16 - size.height / 2), withAttributes: attributes)
    }
}
