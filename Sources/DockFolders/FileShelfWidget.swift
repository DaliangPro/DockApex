import AppKit

/// 收纳栏：把文件拖到小组件上收着，之后从展开面板拖到别处，也可以隔空投送、压缩、移到别的文件夹。
/// 只记路径，不拷贝、不移动文件；文件被删或挪走后自动去掉。
/// 栏上是收纳篮，最新的几个文件从篮子里探出来：1 格两个，2 格是加宽的篮子、四个。文件从展开的列表里拖出。
@MainActor
final class FileShelfWidget: DockWidget {
    var module: ShelfModule {
        didSet { if module.files != oldValue.files || module.unseen != oldValue.unseen || module.autoFiles != oldValue.autoFiles { filesChanged() } }
    }
    /// 自动收进的文件放多久后自己移走。
    static let autoLifetime: TimeInterval = 60 * 60
    private let intake = FileShelfIntake()
    private var expiryTimer: Timer?
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    private weak var panelView: FileShelfPanelView?
    /// 刚下载完的文件，用来弹提示。
    var onDownloads: (([DownloadedFile]) -> Void)?
    /// 收纳栏自己做的改动（自动收进、到时移走、看过了）：要存盘，但不占用撤销。
    var onAutomaticChange: ((ShelfModule, String) -> Void)?
    private var downloading: Double? { didSet { if oldValue != downloading { onContentChange?() } } }

    init(module: ShelfModule) {
        self.module = module
        intake.onFiles = { [weak self] urls in self?.collect(urls) }
        intake.onDownloads = { [weak self] files in self?.onDownloads?(files) }
        intake.onProgress = { [weak self] value in self?.downloading = value }
        // 启动时先去掉已不存在和过期的文件；放到下一拍，避免在配置同步途中又存盘。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pruneMissing()
            if self.module.autoIntake == true { self.intake.start() }
            self.updateExpiryTimer()
        }
    }

    deinit { MainActor.assumeIsolated { intake.stop(); expiryTimer?.invalidate() } }

    /// 第一次用收纳栏（点开或拖入）时开始自动收件；系统此时弹出“桌面”“下载”的访问请求，用户明白为什么要。
    private func beginAutoIntakeIfNeeded(_ next: inout ShelfModule) {
        guard next.autoIntake != true else { return }
        next.autoIntake = true
        intake.start()
    }

    /// 自动收进新截图、新下载：排最前、标为未看，计时后自己移走。
    private func collect(_ urls: [URL]) {
        var next = module
        let existing = Set(next.files ?? [])
        let added = urls.map(\.path).filter { !existing.contains($0) }
        guard !added.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        next.files = added + (next.files ?? [])
        var dates = next.fileDates ?? [:]
        for path in added { dates[path] = now }
        next.fileDates = dates
        next.autoFiles = (next.autoFiles ?? []) + added
        next.unseen = added + (next.unseen ?? [])
        saveAutomatically(next, "已自动收进收纳栏：\(added.count) 个文件。")
        updateExpiryTimer()
    }

    private func saveAutomatically(_ next: ShelfModule, _ message: String) { (onAutomaticChange ?? onModuleChange)?(next, message) }

    private func updateExpiryTimer() {
        let hasAuto = !(module.autoFiles ?? []).isEmpty
        if !hasAuto { expiryTimer?.invalidate(); expiryTimer = nil; return }
        guard expiryTimer == nil else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.expire() } }
        expiryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func expire() {
        let now = Date().timeIntervalSince1970
        let old = (module.autoFiles ?? []).filter { now - (module.fileDates?[$0] ?? 0) >= Self.autoLifetime }
        if !old.isEmpty { remove(old, message: "收纳栏里自动收进的文件已到时移走。", automatic: true) }
        updateExpiryTimer()
    }

    var acceptsFileDrops: Bool { true }

    private var urls: [URL] { (module.files ?? []).map { URL(fileURLWithPath: $0) } }

    var summary: String {
        if let downloading { return "收纳栏：正在下载 \(Int(downloading * 100))%" }
        let count = module.files?.count ?? 0
        return count == 0 ? "收纳栏：空，可把文件拖到这里" : "收纳栏：\(count) 个文件"
    }

    /// 用户拖进来的文件排最前、一直留着；原本是自动收进的，拖进来后也改成一直留着。
    func drop(_ urls: [URL]) {
        var next = module
        beginAutoIntakeIfNeeded(&next)
        let paths = urls.map(\.path)
        let added = paths.filter { !(next.files ?? []).contains($0) }
        let kept = Set(paths)
        let now = Date().timeIntervalSince1970
        next.files = added + (next.files ?? [])
        var dates = next.fileDates ?? [:]
        for path in added { dates[path] = now }
        next.fileDates = dates
        next.autoFiles = Self.nilIfEmpty((next.autoFiles ?? []).filter { !kept.contains($0) })
        guard next != module else { return }
        onModuleChange?(next, added.isEmpty ? "收纳栏里的文件改为一直保留。" : "已放入收纳栏：\(added.count) 个文件。")
        updateExpiryTimer()
    }

    func remove(_ paths: [String], message: String? = nil, automatic: Bool = false) {
        var next = module
        let gone = Set(paths)
        next.files = Self.nilIfEmpty((module.files ?? []).filter { !gone.contains($0) })
        guard next.files != module.files else { return }
        next.fileDates = next.fileDates?.filter { !gone.contains($0.key) }
        if next.fileDates?.isEmpty == true { next.fileDates = nil }
        next.autoFiles = Self.nilIfEmpty((next.autoFiles ?? []).filter { !gone.contains($0) })
        next.unseen = Self.nilIfEmpty((next.unseen ?? []).filter { !gone.contains($0) })
        let message = message ?? (paths.count == module.files?.count ? "收纳栏已清空。" : "已从收纳栏移除。")
        if automatic { saveAutomatically(next, message) } else { onModuleChange?(next, message) }
        updateExpiryTimer()
    }

    private static func nilIfEmpty(_ list: [String]) -> [String]? { list.isEmpty ? nil : list }

    /// 展开面板后，新文件算看过。
    private func markSeen() {
        guard module.unseen != nil else { return }
        var next = module; next.unseen = nil
        saveAutomatically(next, "收纳栏的新文件已看过。")
    }

    private func pruneMissing() {
        let now = Date().timeIntervalSince1970
        let missing = (module.files ?? []).filter {
            !FileManager.default.fileExists(atPath: $0)
                || ((module.autoFiles ?? []).contains($0) && now - (module.fileDates?[$0] ?? 0) >= Self.autoLifetime)
        }
        if !missing.isEmpty { remove(missing, automatic: true) }
    }

    private func filesChanged() {
        onContentChange?()
        FileThumbnailCache.shared.keep(Set(module.files ?? []))
        guard panelView != nil else { return }
        updatePanel()
        onPanelContentChange?()
    }

    func activate(unit: CGPoint?, span: Int) -> Bool {
        pruneMissing()
        var next = module
        beginAutoIntakeIfNeeded(&next)
        if next != module { saveAutomatically(next, "收纳栏开始自动收进新截图和新下载。") }
        return true
    }

    func panelVisibilityChanged(_ visible: Bool) {
        if visible { markSeen() }
    }

    func makePanelContent(width: CGFloat) -> NSView? {
        let view = FileShelfPanelView(width: width, actions: .init(
            remove: { [weak self] in self?.remove($0) },
            keep: { [weak self] in self?.drop($0.map { URL(fileURLWithPath: $0) }) },
            airDrop: { [weak self] in self?.airDrop($0) },
            compress: { [weak self] in self?.compress($0) },
            move: { [weak self] in self?.move($0) },
            dragEnded: { [weak self] in
                // 对方是移走文件的，松手后稍等才真正移动；移走的从这里去掉，拷贝走的留着。
                for delay in [0.5, 2] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self?.pruneMissing() } }
            }))
        panelView = view
        updatePanel()
        return view
    }

    var panelWidth: CGFloat? { 320 }

    private func updatePanel() {
        let auto = Set(module.autoFiles ?? [])
        panelView?.update(mine: urls.filter { !auto.contains($0.path) }, recent: urls.filter { auto.contains($0.path) }, unseen: Set(module.unseen ?? []), dates: module.fileDates ?? [:])
    }

    func airDrop(_ urls: [URL]) {
        guard let service = NSSharingService(named: .sendViaAirDrop), service.canPerform(withItems: urls) else {
            ShelfAppActions.showError(title: "无法隔空投送", message: "请确认已打开无线局域网和蓝牙。"); return
        }
        panelView?.closeWidgetPanel()
        NSApp.activate(ignoringOtherApps: true)
        service.perform(withItems: urls)
    }

    private func compress(_ urls: [URL]) {
        panelView?.isBusy = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try FileShelfActions.compress(urls) } }.value
            guard let self else { return }
            self.panelView?.isBusy = false
            switch result {
            case .success(let archive): self.drop([archive])
            case .failure(let error): ShelfAppActions.showError(title: "无法压缩", message: error.localizedDescription)
            }
        }
    }

    private func move(_ urls: [URL]) {
        // 选文件夹的窗口层级比面板低，先收起面板。
        panelView?.closeWidgetPanel()
        let chooser = NSOpenPanel()
        chooser.canChooseFiles = false; chooser.canChooseDirectories = true; chooser.canCreateDirectories = true
        chooser.message = urls.count == 1 ? "把“\(urls[0].lastPathComponent)”移到：" : "把 \(urls.count) 个文件移到："
        chooser.prompt = "移到这里"
        NSApp.activate(ignoringOtherApps: true)
        chooser.begin { [weak self] response in
            guard response == .OK, let folder = chooser.url else { return }
            Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .userInitiated) { FileShelfActions.move(urls, to: folder) }.value
                if !result.moved.isEmpty { self?.remove(result.moved.map(\.path), message: "已移到“\(folder.lastPathComponent)”。") }
                if !result.failures.isEmpty { ShelfAppActions.showError(title: "有文件没移过去", message: result.failures.joined(separator: "\n")) }
            }
        }
    }

    /// 左键就是文件列表，右键只有大小和移除。
    func menuItems() -> [NSMenuItem] { [] }

    func draw(in rect: CGRect, span: Int, base: CGFloat) {
        let papers = urls.prefix(DockWidgetTile.trayCapacity(span: span)).map { url -> DockWidgetTile.Paper in
            if let picture = FileThumbnailCache.shared.thumbnail(forFile: url.path, then: { [weak self] in self?.onContentChange?() }) { return .picture(picture) }
            if let icon = DockWidgetIconCache.shared.icon(forFile: url.path, then: { [weak self] in self?.onContentChange?() }) { return .icon(icon) }
            return .lines
        }
        DockWidgetTile.tray(in: rect, papers: papers, isNew: !(module.unseen ?? []).isEmpty, progress: downloading)
    }
}

extension FileShelfWidget {
    /// 设置里卡片上的样例：一份文稿和一张照片。
    static func drawSample(in rect: CGRect) {
        let photo = NSImage(size: NSSize(width: 60, height: 56), flipped: false) { box in
            NSGradient(starting: DockWidgetTile.rgb(0xFFC27A), ending: DockWidgetTile.rgb(0x6FB7F2))?.draw(in: box, angle: 90)
            NSColor.white.withAlphaComponent(0.95).setFill()
            NSBezierPath(ovalIn: CGRect(x: 38, y: 34, width: 11, height: 11)).fill()
            for (color, points) in [(UInt32(0x4E86B8), [(0, 0), (0, 22), (18, 36), (36, 18), (60, 26), (60, 0)]), (0x2F5F8A, [(0, 0), (0, 10), (22, 18), (42, 10), (60, 15), (60, 0)])] {
                let hill = NSBezierPath()
                for (index, point) in points.enumerated() { let p = CGPoint(x: point.0, y: point.1); if index == 0 { hill.move(to: p) } else { hill.line(to: p) } }
                hill.close(); DockWidgetTile.rgb(color).setFill(); hill.fill()
            }
            return true
        }
        DockWidgetTile.tray(in: rect, papers: [.picture(photo), .lines], isNew: false)
    }

    /// 新文件的小点：系统强调色，外圈一道白边，与图标角标的位置习惯一致（右上）。
    static func newDot(at center: CGPoint, base: CGFloat) {
        let radius = base * 0.075, ring = max(1, base * 0.022)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - radius - ring, y: center.y - radius - ring,
                                    width: (radius + ring) * 2, height: (radius + ring) * 2)).fill()
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)).fill()
    }
}

/// 收纳栏展开面板：标题行（右边是对全部文件的“清空全部”“全部拖走”）、文件列表、底部对选中文件的操作（图标）。
@MainActor
final class FileShelfPanelView: NSView, PanelRowMenuContent {
    private static let headerHeight: CGFloat = 22
    private static let footerHeight: CGFloat = 22
    private static let maxListHeight: CGFloat = 400
    struct Actions {
        var remove: ([String]) -> Void
        var keep: ([String]) -> Void
        var airDrop: ([URL]) -> Void
        var compress: ([URL]) -> Void
        var move: ([URL]) -> Void
        var dragEnded: () -> Void
    }
    private let width: CGFloat
    private let actions: Actions
    private let scroll = NSScrollView()
    private let list: FileShelfListView
    var menus: PanelRowMenus { list.menus }
    var menuRoom: (() -> CGFloat?)?
    var onMenusChange: (() -> Void)?
    private let title = GlassLabel.make("收纳栏", font: .systemFont(ofSize: 13, weight: .semibold))
    private let countLabel = GlassLabel.make("", font: .systemFont(ofSize: 11), color: GlassInk.secondary)
    private lazy var dragAll = FileShelfDragHandle(title: "全部拖走")
    /// 只清收纳栏，不动原文件，所以不用确认。写字不用废纸篓图标，免得以为会删文件。
    private lazy var clearAll = GlassOptionButton.make("清空全部", target: self, action: #selector(clear))
    private lazy var buttons = [
        GlassOptionButton.make(symbol: DockWidgetDrawing.airDropSymbol, name: "隔空投送", target: self, action: #selector(airDrop)),
        GlassOptionButton.make(symbol: NSImage(systemSymbolName: "doc.zipper", accessibilityDescription: nil), name: "压缩", target: self, action: #selector(compress)),
        GlassOptionButton.make(symbol: NSImage(systemSymbolName: "folder", accessibilityDescription: nil), name: "移动", target: self, action: #selector(move)),
    ]
    /// 压缩要一会儿，期间底部写“正在压缩…”。
    var isBusy = false { didSet { updateFooter() } }

    init(width: CGFloat, actions: Actions) {
        self.width = width; self.actions = actions
        list = FileShelfListView(width: width + 12)
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 100))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        for view in [title, clearAll, dragAll, scroll, countLabel] + buttons { addSubview(view) }
        for button in buttons { button.onHoverChange = { [weak self] in self?.updateFooter() } }
        list.onSelectionChange = { [weak self] in self?.updateFooter() }
        list.menuWidth = width + DockWidgetPanel.padding * 2
        list.menuRoom = { [weak self] in self?.menuRoom?() }
        list.onMenusChange = { [weak self] in self?.onMenusChange?() }
        list.onReveal = { [weak self] urls in NSWorkspace.shared.activateFileViewerSelecting(urls); self?.closeWidgetPanel() }
        list.onOpen = { [weak self] url in NSWorkspace.shared.open(url); self?.closeWidgetPanel() }
        list.onRemove = { [weak self] in self?.actions.remove($0) }
        list.onKeep = { [weak self] in self?.actions.keep($0) }
        list.onDragEnded = { [weak self] in self?.actions.dragEnded() }
        dragAll.onDrag = { [weak self] event in
            guard let list = self?.list else { return }
            list.beginDrag(list.allURLs, event: event)
        }
        dragAll.onClick = { [weak self] in self?.list.selectAll() }
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    override var isFlipped: Bool { true }

    /// mine 是用户放的，recent 是自动收进的。
    func update(mine: [URL], recent: [URL], unseen: Set<String>, dates: [String: Double] = [:]) {
        list.update(mine: mine, recent: recent, unseen: unseen, dates: dates)
        updateFooter(); needsLayout = true
    }

    func placeMenus() { arrange(); list.finishMenus() }
    @discardableResult func closeRowMenu() -> Bool { list.closeRowMenu() }
    func handleMenuKey(_ event: NSEvent) -> Bool { list.handleMenuKey(event) }

    /// 不算撑开的菜单；撑开多高由外壳另加。
    private var listHeight: CGFloat { min(Self.maxListHeight, list.contentHeight - menus.gap) }
    override var fittingSize: NSSize {
        NSSize(width: width, height: Self.headerHeight + 8 + listHeight + (list.allURLs.isEmpty ? 0 : 8 + Self.footerHeight))
    }

    override func layout() {
        super.layout()
        arrange()
    }

    private func arrange() {
        title.sizeToFit()
        title.frame.origin = CGPoint(x: 0, y: (Self.headerHeight - title.frame.height) / 2)
        dragAll.frame = CGRect(x: bounds.width - dragAll.fittingWidth, y: 0, width: dragAll.fittingWidth, height: Self.headerHeight)
        clearAll.frame = CGRect(x: dragAll.frame.minX - 6 - clearAll.fittingWidth, y: 0, width: clearAll.fittingWidth, height: Self.headerHeight)
        let footerY = bounds.height - Self.footerHeight
        // 选中底左右各伸出 6 点。
        let top = Self.headerHeight + 8
        scroll.frame = CGRect(x: -6, y: top, width: bounds.width + 12, height: max(0, (list.allURLs.isEmpty ? bounds.height : footerY - 8) - top))
        list.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width, height: max(scroll.contentSize.height, list.contentHeight))
        // 撑开途中内容比可见区高一点，不要冒出滚动条。
        if scroll.hasVerticalScroller != menus.isEmpty { scroll.hasVerticalScroller = menus.isEmpty }
        list.arrange()
        var right = bounds.width
        for button in buttons.reversed() {
            button.frame = CGRect(x: right - button.fittingWidth, y: footerY, width: button.fittingWidth, height: Self.footerHeight)
            right = button.frame.minX - 6
        }
        countLabel.sizeToFit()
        countLabel.frame.origin = CGPoint(x: 0, y: footerY + (Self.footerHeight - countLabel.frame.height) / 2)
    }

    private func updateFooter() {
        let all = list.allURLs.count, chosen = list.selected.count
        // 指针停在图标上时，这里写出它做什么、对几个文件。
        let action = buttons.first { $0.hovered && $0.isEnabled }?.title
        countLabel.stringValue = isBusy ? "正在压缩…" : action.map { "\($0) \(chosen > 0 ? chosen : all) 个文件" } ?? (chosen > 0 ? "已选 \(chosen) 个" : "\(all) 个文件")
        for view in [countLabel, dragAll, clearAll] { view.isHidden = all == 0 }
        for button in buttons { button.isHidden = all == 0; button.isEnabled = !isBusy }
        needsLayout = true
    }

    /// 选中的；没选就是全部。
    private var targets: [URL] { list.selected.isEmpty ? list.allURLs : list.allURLs.filter { list.selected.contains($0.path) } }
    @objc private func clear() { closeRowMenu(); actions.remove(list.allURLs.map(\.path)) }
    @objc private func airDrop() { actions.airDrop(targets) }
    @objc private func compress() { actions.compress(targets) }
    @objc private func move() { actions.move(targets) }
}

/// “全部拖走”：按住拖动就把全部文件一起拖出去；只点一下是全选。
@MainActor
private final class FileShelfDragHandle: NSView {
    var onDrag: ((NSEvent) -> Void)?
    var onClick: (() -> Void)?
    private let title: String
    private var hovered = false { didSet { if oldValue != hovered { needsDisplay = true } } }
    private var pressed: CGPoint?

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    var fittingWidth: CGFloat { GlassInk.capsuleWidth(title) }
    override func draw(_ dirtyRect: NSRect) { GlassInk.capsule(title, in: bounds, hovered: hovered) }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { pressed = event.locationInWindow }
    override func mouseDragged(with event: NSEvent) {
        guard let start = pressed, hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) >= 3 else { return }
        pressed = nil; onDrag?(event)
    }
    override func mouseUp(with event: NSEvent) { if pressed != nil { pressed = nil; onClick?() } }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// 收纳栏的文件列表，一行一个，行的样子与废纸篓列表相同。底色只给指针停着的那一行；点一下选中（图标角上打勾），按住 Command 或 Shift 多选，双击打开；拖选中的任意一个就把选中的一起拖走。
@MainActor
final class FileShelfListView: NSView, NSDraggingSource {
    private static let rowHeight: CGFloat = 26
    private static let gap: CGFloat = 2
    private static let labelHeight: CGFloat = 20
    /// 行左右各伸出内容区 6 点，图标和时间就与标题、按钮对齐。
    private static let inset: CGFloat = 6
    private var mine: [URL] = [], recent: [URL] = []
    private var unseen: Set<String> = []
    private(set) var selected: Set<String> = []
    var onSelectionChange: (() -> Void)?
    var onOpen: ((URL) -> Void)?
    var onRemove: (([String]) -> Void)?
    var onKeep: (([String]) -> Void)?
    var onDragEnded: (() -> Void)?
    var onReveal: (([URL]) -> Void)?
    private var hovered: String?
    private var pressed: (url: URL, point: CGPoint)?
    /// 一个文件一层，撑开菜单时只移动和变淡，不重画。
    private var cells: [String: FileShelfRow] = [:]
    private let sectionLabels = ["我放的", "刚截图和下载的"].map { GlassLabel.make($0, font: .systemFont(ofSize: 11), color: GlassInk.secondary) }
    private let emptyLabel = GlassLabel.make("把文件拖到收纳栏上", font: .systemFont(ofSize: 13), color: GlassInk.secondary)

    // 从被点那一行上方撑开的右键菜单
    let menus = PanelRowMenus()
    var menuWidth: CGFloat = 0
    var menuRoom: (() -> CGFloat?)?
    var onMenusChange: (() -> Void)?
    /// 每个撑开的菜单在第几行上方，以及它管哪些文件（多选时是一批）。
    private var menuRows: [String: Int] = [:], menuTargets: [String: Set<String>] = [:]
    private var restingScroll: CGFloat = 0

    init(width: CGFloat) {
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 100))
        for label in sectionLabels + [emptyLabel] { label.isHidden = true; addSubview(label) }
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    override var isFlipped: Bool { true }
    var allURLs: [URL] { mine + recent }

    func update(mine: [URL], recent: [URL], unseen: Set<String>, dates: [String: Double]) {
        self.mine = mine; self.recent = recent; self.unseen = unseen
        selected.formIntersection(allURLs.map(\.path))
        hovered = nil
        let paths = Set(allURLs.map(\.path))
        for (path, cell) in cells where !paths.contains(path) { cell.removeFromSuperview(); cells[path] = nil }
        for url in allURLs where cells[url.path] == nil {
            let cell = FileShelfRow(url: url)
            addSubview(cell, positioned: .below, relativeTo: nil); cells[url.path] = cell
        }
        // 开着菜单的文件还在就跟到新的行，不在了就在原处合拢。
        let rows = rowIndexes()
        for opening in menus.openings {
            if let row = rows[opening.key] { menuRows[opening.key] = row }
            else {
                menuRows[opening.key] = min(menuRows[opening.key] ?? 0, max(0, (rows.values.max() ?? 0)))
                if menus.active === opening { menus.close() }
            }
        }
        for (path, cell) in cells { cell.isNew = unseen.contains(path); cell.added = dates[path].map { FileStackController.addedText(Date(timeIntervalSince1970: $0)) } ?? "" }
        arrange()
    }

    func selectAll() { selected = Set(allURLs.map(\.path)); changed() }
    private func changed() { updateCells(); onSelectionChange?() }

    // MARK: 排布

    private struct Layout { var cells: [(url: URL, rect: CGRect)] = []; var labels: [(index: Int, y: CGFloat)] = []; var gaps: [Int: CGFloat] = [:]; var height: CGFloat = 0 }
    /// 有自动收进的才分两区、写区名；只有自己放的就一列到底。撑开的菜单占在那一行上方。
    private func arranged() -> Layout {
        var layout = Layout(), row = 0
        for (section, urls) in [mine, recent].enumerated() where !urls.isEmpty {
            if !recent.isEmpty {
                if layout.height > 0 { layout.height += 6 }
                layout.labels.append((section, layout.height)); layout.height += Self.labelHeight
            }
            for (index, url) in urls.enumerated() {
                if index > 0 { layout.height += Self.gap }
                layout.gaps[row] = layout.height
                layout.height += gap(aboveRow: row)
                layout.cells.append((url, CGRect(x: 0, y: layout.height, width: bounds.width, height: Self.rowHeight)))
                layout.height += Self.rowHeight; row += 1
            }
        }
        if allURLs.isEmpty { layout.gaps[0] = 0; layout.height = 44 + gap(aboveRow: 0) }
        return layout
    }
    var contentHeight: CGFloat { arranged().height }
    private func url(at point: CGPoint) -> URL? { arranged().cells.first { $0.rect.contains(point) }?.url }
    private func gap(aboveRow row: Int) -> CGFloat { menus.openings.reduce(0) { $0 + (menuRows[$1.key] == row ? $1.gap : 0) } }
    private func rowIndexes() -> [String: Int] {
        Dictionary(allURLs.enumerated().map { ($1.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// 摆好每一行、区名和撑开的菜单。
    func arrange() {
        let layout = arranged(), others = menus.alpha(of: "")
        for (url, rect) in layout.cells { cells[url.path]?.place(in: rect) }
        for (index, label) in sectionLabels.enumerated() {
            let y = layout.labels.first { $0.index == index }?.y
            label.isHidden = y == nil
            if let y { label.sizeToFit(); label.frame.origin = CGPoint(x: Self.inset, y: y + 1); label.alphaValue = others }
        }
        emptyLabel.isHidden = !allURLs.isEmpty
        if allURLs.isEmpty {
            emptyLabel.sizeToFit()
            emptyLabel.frame.origin = CGPoint(x: ((bounds.width - emptyLabel.frame.width) / 2).rounded(), y: layout.height - 31)
        }
        var top: CGFloat = 0
        for opening in menus.openings {
            guard let row = menuRows[opening.key], let y = layout.gaps[row] else { continue }
            if opening.grown.clip.superview !== self { addSubview(opening.grown.clip) }
            opening.place(in: CGRect(x: (bounds.width - menuWidth) / 2, y: y, width: menuWidth, height: opening.gap))
            top = layout.height - y
        }
        if !menus.isEmpty { placeScroll(top: top, document: layout.height) }
        updateCells()
    }

    /// 平时离底边的距离不变，下面的行就不动；菜单上端露不全时往上挪到露全。
    private func placeScroll(top: CGFloat, document: CGFloat) {
        guard let scroll = enclosingScrollView else { return }
        let viewport = scroll.contentSize.height
        let y = max(0, document - viewport - menus.scrollOffset(resting: restingScroll, menuTop: top, viewport: viewport, document: document))
        if abs(scroll.contentView.bounds.minY - y) > 0.01 { scroll.contentView.scroll(to: CGPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView) }
    }

    private func updateCells() {
        let active = menus.active, chosen = active.flatMap { menuTargets[$0.key] }
        for (path, cell) in cells {
            if let chosen {
                // 菜单管着的只铺淡底，看得出是哪几个；强调色只给指针停着的菜单项。
                cell.fill = chosen.contains(path) ? .quiet : .none
            } else { cell.fill = hovered == path ? .accent : .none }
            cell.isChosen = selected.contains(path)
            let alpha = menus.openings.reduce(menus.alpha(of: "")) { max($0, menuTargets[$1.key]?.contains(path) == true ? menus.alpha(of: $1.key) : 0) }
            if cell.alphaValue != alpha { cell.alphaValue = alpha }
        }
    }

    // MARK: 从某一行上方撑开的右键菜单

    /// 长在应用栏玻璃上时撑开，返回 nil；放不下或单独弹出时返回菜单，由系统弹出。
    private func openRowMenu(_ url: URL, paths: [String]) -> NSMenu? {
        let menu = menu(for: url, paths: paths), key = url.path
        guard let room = menuRoom?(), let scroll = enclosingScrollView, let row = rowIndexes()[key] else { return menu }
        if menus.active?.key == key { closeRowMenu(); return nil }
        guard DockGrownMenu(id: "", menu: menu, width: menuWidth).size.height + Self.rowHeight + 120 <= room else { closeRowMenu(); return menu }
        menus.close()
        if menus.isEmpty { restingScroll = max(0, contentHeight - scroll.contentView.bounds.maxY) }
        if let old = menus.openings.first(where: { $0.key == key }) { menus.drop(old) }
        menuRows[key] = row; menuTargets[key] = Set(paths)
        let opening = menus.open(key: key, menu: menu, width: menuWidth)
        opening.grown.onActivate = { [weak self, weak opening] item in
            guard let self, let opening, self.menus.active === opening else { return }
            self.closeRowMenu()
            DockGrownMenu.perform(item)
        }
        hovered = nil; pressed = nil
        updateCells()
        onMenusChange?()
        return nil
    }

    @discardableResult
    func closeRowMenu() -> Bool {
        guard menus.close() else { return false }
        updateCells()
        onMenusChange?()
        return true
    }

    /// 全部合拢后复位：滚动回到原处，指针可能就停在某一行上，系统不会再发一次移动。
    func finishMenus() {
        guard menus.isEmpty, !menuRows.isEmpty else { return }
        menuRows = [:]; menuTargets = [:]
        placeScroll(top: 0, document: contentHeight)
        refreshHover()
    }

    /// 按指针此刻的位置重新认一遍：拖动、滚动、面板改高度时，系统不一定补发移动和离开。
    private func refreshHover() {
        guard menus.isEmpty else { return }
        var path: String?
        if let window, window.isVisible {
            let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
            if visibleRect.contains(point) { path = url(at: point)?.path }
        }
        if path != hovered { hovered = path; updateCells() }
    }

    func handleMenuKey(_ event: NSEvent) -> Bool {
        guard let menu = menus.active else { return false }
        let command = !event.modifierFlags.intersection([.command, .control]).isEmpty
        if menu.grown.handleKey(code: Int64(event.keyCode), command: command) != .handled { closeRowMenu() }
        return true
    }

    override func scrollWheel(with event: NSEvent) { if menus.isEmpty { super.scrollWheel(with: event); refreshHover() } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { !menus.isEmpty || super.acceptsFirstMouse(for: event) }
    override func rightMouseDragged(with event: NSEvent) { if !menus.trackPress(at: NSEvent.mouseLocation) { super.rightMouseDragged(with: event) } }
    override func rightMouseUp(with event: NSEvent) { if !menus.releasePress(at: NSEvent.mouseLocation) { super.rightMouseUp(with: event) } }

    // MARK: 指针

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        // 重建后，指针已经不在里面的不会再有离开通知。
        if hovered != nil { refreshHover() }
    }
    override func mouseMoved(with event: NSEvent) {
        if let menu = menus.active { menu.grown.hover(atScreenPoint: NSEvent.mouseLocation); return }
        let path = url(at: convert(event.locationInWindow, from: nil))?.path
        if path != hovered { hovered = path; updateCells() }
    }
    override func mouseExited(with event: NSEvent) {
        if let menu = menus.active { menu.grown.hover(atScreenPoint: NSEvent.mouseLocation); return }
        if hovered != nil { hovered = nil; updateCells() }
    }

    override func mouseDown(with event: NSEvent) {
        if closeRowMenu() { pressed = nil; return }
        let point = convert(event.locationInWindow, from: nil)
        guard let url = url(at: point) else {
            pressed = nil
            if !selected.isEmpty { selected = []; changed() }
            return
        }
        if event.clickCount == 2 { pressed = nil; onOpen?(url); return }
        pressed = (url, point)
    }
    override func mouseDragged(with event: NSEvent) {
        guard let pressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - pressed.point.x, point.y - pressed.point.y) >= 3 else { return }
        self.pressed = nil
        beginDrag(selected.contains(pressed.url.path) ? allURLs.filter { selected.contains($0.path) } : [pressed.url], event: event)
    }
    override func mouseUp(with event: NSEvent) {
        guard let path = pressed?.url.path else { return }
        pressed = nil
        if !event.modifierFlags.intersection([.command, .shift]).isEmpty { selected.formSymmetricDifference([path]) }
        else { selected = selected == [path] ? [] : [path] }
        changed()
    }

    func beginDrag(_ urls: [URL], event: NSEvent) {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return }
        let point = convert(event.locationInWindow, from: nil)
        let items = existing.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let image = cells[url.path]?.picture ?? NSImage(systemSymbolName: "doc", accessibilityDescription: nil) ?? NSImage()
            let size = FileShelfRow.fit(image.size, in: 48)
            item.setDraggingFrame(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), contents: image)
            return item
        }
        if hovered != nil { hovered = nil; updateCells() }
        let session = beginDraggingSession(with: items, event: event, source: self)
        session.draggingFormation = .pile
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .move, .link, .generic] : [.copy, .move, .generic]
    }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        refreshHover()
        if !operation.isEmpty { onDragEnded?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url = url(at: convert(event.locationInWindow, from: nil)) else { closeRowMenu(); return nil }
        return openRowMenu(url, paths: selected.contains(url.path) ? allURLs.map(\.path).filter(selected.contains) : [url.path])
    }

    private func menu(for url: URL, paths: [String]) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ShelfMenuItem("打开") { [weak self] in self?.onOpen?(url) })
        menu.addItem(ShelfMenuItem("在访达中显示") { [weak self] in self?.onReveal?(paths.map { URL(fileURLWithPath: $0) }) })
        menu.addItem(.separator())
        if recent.contains(where: { paths.contains($0.path) }) { menu.addItem(ShelfMenuItem("一直留着") { [weak self] in self?.onKeep?(paths) }) }
        menu.addItem(ShelfMenuItem("从收纳栏移除") { [weak self] in self?.onRemove?(paths) })
        return menu
    }
}

/// 收纳栏里的一行：文件图标、名字、放进来的时间，尺寸与废纸篓列表的行相同。
@MainActor
private final class FileShelfRow: GlassCanvasView {
    enum Fill { case none, accent, quiet }
    let url: URL
    var fill = Fill.none { didSet { if oldValue != fill { needsDisplay = true } } }
    /// 点选过的：图标右下角打勾，不铺底色。
    var isChosen = false { didSet { if oldValue != isChosen { needsDisplay = true } } }
    var isNew = false { didSet { if oldValue != isNew { needsDisplay = true } } }
    var added = "" { didSet { if oldValue != added { needsDisplay = true } } }
    private lazy var name = FileManager.default.displayName(atPath: url.path)
    private var size = CGSize.zero

    init(url: URL) { self.url = url; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func place(in rect: CGRect) {
        super.place(in: rect)
        if size != rect.size { size = rect.size; needsDisplay = true }
    }

    /// 拖走时跟着指针的图：内容缩略图优先，没有就用文件图标。
    var picture: NSImage? { FileThumbnailCache.shared.thumbnail(forFile: url.path, then: {}) ?? icon }
    private var icon: NSImage? { DockWidgetIconCache.shared.icon(forFile: url.path, then: { [weak self] in self?.needsDisplay = true }) }
    static func fit(_ size: NSSize, in side: CGFloat) -> CGSize {
        let scale = side / max(1, size.width, size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    override func draw(_ dirtyRect: NSRect) {
        let row = CGRect(origin: .zero, size: size)
        let color: NSColor? = switch fill {
        case .none: nil
        case .accent: .controlAccentColor
        case .quiet: .labelColor.withAlphaComponent(0.12)
        }
        if let color { color.setFill(); NSBezierPath(roundedRect: row, xRadius: 12, yRadius: 12).fill() }
        let picture = CGRect(x: 6, y: row.midY - 9, width: 18, height: 18)
        icon?.draw(in: picture, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
        if isNew { FileShelfWidget.newDot(at: CGPoint(x: picture.maxX - 1, y: picture.minY + 2), base: 32) }
        if isChosen { drawCheck(at: CGPoint(x: picture.maxX - 2, y: picture.maxY - 3)) }
        let onAccent = fill == .accent, time = GlassInk.attributes(.systemFont(ofSize: 11), onAccent ? .labelColor : GlassInk.secondary, onAccent: onAccent)
        let used = (added as NSString).size(withAttributes: time)
        (added as NSString).draw(at: CGPoint(x: row.maxX - 6 - used.width, y: row.midY - used.height / 2), withAttributes: time)
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingMiddle
        let ink = GlassInk.attributes(.systemFont(ofSize: 13), onAccent: onAccent, style: style), height = (name as NSString).size(withAttributes: ink).height
        (name as NSString).draw(with: CGRect(x: 32, y: row.midY - height / 2, width: row.maxX - 6 - (added.isEmpty ? 0 : used.width + 8) - 32, height: height),
                                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: ink)
    }

    private func drawCheck(at center: CGPoint) {
        NSColor.white.setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)).fill()
        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)).fill()
        let tick = NSBezierPath()
        tick.move(to: CGPoint(x: center.x - 2.3, y: center.y + 0.1)); tick.line(to: CGPoint(x: center.x - 0.6, y: center.y + 1.8)); tick.line(to: CGPoint(x: center.x + 2.4, y: center.y - 1.7))
        tick.lineWidth = 1.4; tick.lineCapStyle = .round; tick.lineJoinStyle = .round
        NSColor.white.setStroke(); tick.stroke()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { [name, isChosen ? "已选" : "", added].filter { !$0.isEmpty }.joined(separator: "，") }
}
