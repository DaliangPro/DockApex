import AppKit
import CoreGraphics

private struct StackEntry: Sendable {
    let url: URL
    let name: String
    let modified: Date
    let directory: Bool
    /// 名字排成一行有多宽。文件多时逐个量要花不少时间，读清单时在后台量好。
    let width: CGFloat

    init(url: URL, name: String, modified: Date, directory: Bool) {
        self.url = url; self.name = name; self.modified = modified; self.directory = directory
        width = (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
    }
}

/// 废纸篓的清单：一共几项，列出来的最多 500 项。
private struct TrashListing: Sendable {
    let entries: [StackEntry]
    let total: Int
}

@MainActor
final class FileStackController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    private var panel: NSPanel?
    private var presentation: PopupPresentation?
    private var table: NSTableView?
    private var heading: NSTextField?
    private var footer: NSTextField?
    private var directory: URL?
    private var anchor = CGRect.zero
    private var position = DockPosition.bottom
    private var entries: [StackEntry] = []
    private var generation = 0
    private var presentationGeneration = 0
    private(set) var lastDismissalReason = ""
    private var sortByDate = true
    private var prefersKeyboardSelection = false
    private var monitors: [Any] = []
    private var isOpen = false
    private var site: DockGrowthSite?
    private var visibilityHeld = false
    private var isPresentingMenu = false
    /// 正在显示废纸篓：行更紧凑、右侧写移入日期，点一行不打开，右下角是“清空废纸篓”。
    private var showsTrash = false
    private var total = 0
    private var rowPitch: CGFloat { showsTrash ? 28 : 40 }
    /// 点了“清空废纸篓”；确认框由应用控制器弹出。
    var onEmptyTrash: (() -> Void)?
    /// 向访达要废纸篓清单；检查时换成假的。
    var readTrash: @Sendable (_ asking: Bool) -> Result<[TrashContents.Entry], TrashContents.Failure> = { TrashContents.read(asking: $0) }
    /// 上次读到的清单。访达交清单要 0.1 秒以上，面板先拿它按完整大小弹出，再在后台核对。
    private var trashListing: (listing: TrashListing, time: TimeInterval, cost: TimeInterval)?
    private var trashTask: Task<Result<TrashListing, TrashContents.Failure>, Never>?
    private var trashReads = 0
    private var emptyTrashButton: GlassOptionButton?
    private var trashWait = 0
    private var trashHover: DispatchWorkItem?
    /// 某一行的右键菜单，从那一行上方撑开，与分组里相同；按文件路径对应到行。
    private let menus = PanelRowMenus()
    /// 菜单各在第几行；文件被移走后，合拢时仍在原来的位置。
    private var menuRows: [String: Int] = [:]
    /// 菜单撑开前列表滚到哪里（离底边多远）。
    private var restingScroll: CGFloat = 0
    private let onVisibility: (Bool) -> Void
    var isVisible: Bool { isOpen }

    init(onVisibility: @escaping (Bool) -> Void) { self.onVisibility = onVisibility }

    func showTrash(anchor: CGRect, position: DockPosition, site: DockGrowthSite?) {
        show(directory: TrashContents.folder, anchor: anchor, position: position, site: site, trash: true)
    }

    func show(directory: URL, anchor: CGRect, position: DockPosition, site: DockGrowthSite? = nil, trash: Bool = false) {
        trashWait &+= 1
        if self.directory == directory, isVisible { hide(); return }
        removeMonitors()
        presentationGeneration += 1
        isOpen = true
        self.directory = directory
        self.anchor = anchor
        self.position = position
        self.site = site
        prefersKeyboardSelection = NSApp.currentEvent?.type == .keyDown
        if panel == nil { makePanel() }
        guard let panel else { return }
        resetMenus()
        let name = trash ? "废纸篓" : FileManager.default.displayName(atPath: directory.path)
        panel.title = trash ? "DockApex · \(name)" : "DockApex · 文件夹：\(name)"
        panel.setAccessibilityTitle(panel.title)
        heading?.stringValue = name
        showsTrash = trash
        table?.rowHeight = rowPitch - 2
        for (id, visible) in [("open-folder", !trash), ("sort-folder", !trash), ("open-trash", trash)] {
            heading?.superview?.subviews.first { $0.identifier?.rawValue == id }?.isHidden = !visible
        }
        entries = []; total = 0
        table?.deselectAll(nil)
        table?.reloadData()
        footer?.stringValue = "正在读取…"
        if trash, let trashListing { fillTrash(.success(trashListing.listing)) } else { fitPanelToContents() }
        table?.scroll(.zero)
        if !visibilityHeld { visibilityHeld = true; onVisibility(true) }
        presentation?.present()
        panel.makeFirstResponder(table)
        load(opening: true)
        let presentation = presentationGeneration
        let openedAt = ProcessInfo.processInfo.systemUptime
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.presentationGeneration == presentation else { return false }
                if event.type != .keyDown, event.timestamp > 0, event.timestamp < openedAt { return false }
                if event.type != .keyDown, let point = self.presentation?.canvasClickOutsideContent(event) {
                    // 展开动画还没走完时画布盖着应用栏上的入口：再次点入口照常收起，点别处按点外部收起。
                    self.hide(reason: self.anchor.insetBy(dx: -4, dy: -4).contains(point) ? "anchor-during-open" : "canvas-outside")
                    return true
                }
                if event.window === self.panel { self.presentation?.finishOpeningForInteraction() }
                if event.type == .keyDown, event.keyCode == 53 {
                    if !self.closeRowMenu() { self.hide() }
                    return true
                }
                // 点外面先合拢菜单，再点一次才收起。
                if event.type != .keyDown, event.window !== self.panel, NSApp.modalWindow == nil, self.closeRowMenu() { return false }
                if event.type != .keyDown, !self.isPresentingMenu, event.window !== self.panel,
                   event.window?.title.hasPrefix("DockApex · 应用栏") != true { self.hide(reason: "local-outside") }
                return false
            }
            return consumed ? nil : event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            let timestamp = event.timestamp
            Task { @MainActor [weak self] in
                guard let self, self.presentationGeneration == presentation, !self.isPresentingMenu,
                      timestamp == 0 || timestamp >= openedAt else { return }
                if self.closeRowMenu() { return }
                self.hide(reason: "global-outside")
            }
        }) { monitors.append(global) }
    }

    func hide(reason: String = "explicit", animated: Bool = true) {
        trashWait &+= 1
        guard isOpen else { return }
        isOpen = false
        generation += 1
        presentationGeneration += 1
        lastDismissalReason = reason
        menus.freeze()
        removeMonitors()
        // 收起一开始就释放应用栏，与分组面板一致。
        if visibilityHeld { visibilityHeld = false; onVisibility(false) }
        presentation?.dismiss(animated: animated) {}
    }

    private func removeMonitors() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
    }

    private func makePanel() {
        let panel = StackPanel(contentRect: CGRect(x: 0, y: 0, width: 280, height: 166), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        // 面板必须高于应用栏，避免底部的成员名称被遮挡。
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 3); panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        let content = NSView()
        let heading = GlassLabel.make("", font: .boldSystemFont(ofSize: 14))
        heading.lineBreakMode = .byTruncatingMiddle
        content.addSubview(heading); self.heading = heading
        let scroll = NSScrollView(); scroll.identifier = NSUserInterfaceItemIdentifier("files-scroll")
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        let table = StackTableView()
        table.onOpen = { [weak self] in self?.openSelected() }
        table.onHover = { [weak self] row in self?.hoverRow(row) }
        table.onKeyboardNavigation = { [weak self] in self?.prefersKeyboardSelection = true }
        table.style = .plain
        table.usesAutomaticRowHeights = false
        table.headerView = nil; table.rowHeight = 38; table.backgroundColor = .clear
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.intercellSpacing = CGSize(width: 0, height: 2)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("file")); column.width = 370
        table.addTableColumn(column); table.delegate = self; table.dataSource = self
        table.target = self; table.action = #selector(openClickedRow(_:))
        table.onContext = { [weak self] row in self?.openRowMenu(row) }
        table.onKey = { [weak self] event in
            guard let self, let menu = self.menus.active else { return false }
            let command = !event.modifierFlags.intersection([.command, .control]).isEmpty
            if menu.grown.handleKey(code: Int64(event.keyCode), command: command) != .handled { self.closeRowMenu() }
            return true
        }
        table.onPress = { [weak self] in self?.closeRowMenu() == true }
        table.onMenuDrag = { [weak self] ended in
            let point = NSEvent.mouseLocation
            _ = ended ? self?.menus.releasePress(at: point) : self?.menus.trackPress(at: point)
        }
        table.locksScrolling = { [weak self] in self?.menus.isEmpty == false }
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        scroll.documentView = table; content.addSubview(scroll); self.table = table
        let footer = GlassLabel.make("正在读取…", font: .systemFont(ofSize: 11), color: DockGlassBackdropView.isPreferred ? .labelColor : .secondaryLabelColor)
        content.addSubview(footer); self.footer = footer
        let open = GlassOptionButton.make("在 Finder 中打开", target: self, action: #selector(openDirectory)); open.identifier = NSUserInterfaceItemIdentifier("open-folder")
        content.addSubview(open)
        let sort = GlassOptionButton.make("排序", target: self, action: #selector(toggleSort)); sort.identifier = NSUserInterfaceItemIdentifier("sort-folder")
        content.addSubview(sort)
        let openTrash = GlassOptionButton.make("在访达中打开", target: self, action: #selector(openDirectory)); openTrash.identifier = NSUserInterfaceItemIdentifier("open-trash")
        content.addSubview(openTrash)
        let emptyTrash = GlassOptionButton.make("清空废纸篓", target: self, action: #selector(requestEmptyTrash)); emptyTrash.identifier = NSUserInterfaceItemIdentifier("empty-trash")
        emptyTrash.isDestructive = true
        content.addSubview(emptyTrash); emptyTrashButton = emptyTrash
        let surface = PopupSurfaceView(content: content, radius: DockGlassBackdropView.isPreferred ? DockGlassGrownShape.topRadius : 22, dockGlass: true)
        panel.contentView = surface
        self.panel = panel
        let presentation = PopupPresentation(panel: panel, surface: surface, onLayout: { [weak self] in self?.layout() })
        presentation.showsArrow = !surface.usesDockGlass
        presentation.onGrowthFrame = { [weak self] delta, reduceMotion in self?.advanceMenus(delta: delta, reduceMotion: reduceMotion) ?? false }
        presentation.onEvicted = { [weak self] in self?.hide(reason: "bar-growth", animated: false) }
        self.presentation = presentation
    }

    /// 读取和排序完成后重新拟合；始终围绕原入口定位，再夹到该屏可见区域。
    private func fitPanelToContents() {
        guard panel != nil else { return }
        let midpoint = CGPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(midpoint) }
            ?? NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let longestFilename = entries.reduce(CGFloat.zero) { max($0, $1.width) }
        let titleWidth = ((heading?.stringValue ?? "") as NSString).size(withAttributes: [.font: NSFont.boldSystemFont(ofSize: 14)]).width
        let desiredWidth = min(420, max(showsTrash ? 320 : 280, ceil(max(longestFilename + (showsTrash ? 134 : 100), titleWidth + 100))))
        let width = min(desiredWidth, max(1, visible.width - 24))
        presentation?.site = site
        moveEmptyButton(width: width)
        // 普通样式移除系统的额外列表内缩；同时以实际最后一行边界兜底，完整容纳所有短列表行。
        var rowsHeight = CGFloat(entries.count) * rowPitch
        if !entries.isEmpty, let table, table.numberOfRows == entries.count {
            // 撑开途中行高带小数，减去空当后向下取整，免得面板多出一点。
            let bottom = table.rect(ofRow: entries.count - 1).maxY
            rowsHeight = max(rowsHeight, menus.isEmpty ? ceil(bottom) : floor(bottom - menus.gap))
        }
        // 列表以外的高度：标题一行，加上底部那一行（清空按钮进了应用栏就只留边距）。
        let around: CGFloat = emptiesFromBar ? 56 : 88
        let desiredHeight = min(showsTrash ? 460 : 560, max(showsTrash ? 88 : 166, around + rowsHeight))
        let room = presentation?.maximumHeight
        let height = menus.panelHeight(base: min(desiredHeight, max(1, visible.height - 24), room ?? .infinity), limit: room ?? 0)
        let desired: CGPoint
        switch position {
        case .bottom: desired = CGPoint(x: anchor.midX - width / 2, y: anchor.maxY + 12)
        case .left: desired = CGPoint(x: anchor.maxX + 12, y: anchor.midY - height / 2)
        case .right: desired = CGPoint(x: anchor.minX - width - 12, y: anchor.midY - height / 2)
        }
        let origin = CGPoint(x: min(max(visible.minX + 12, desired.x), visible.maxX - width - 12),
                             y: min(max(visible.minY + 12, desired.y), visible.maxY - height - 12))
        let frame = CGRect(origin: origin, size: CGSize(width: width, height: height))
        presentation?.ridesTopOnResize = menus.isEmpty
        presentation?.setLayout(frame: frame, anchor: anchor, position: position)
    }

    /// “清空废纸篓”放进应用栏端头的留白：列表底部那一行就不用了，多少项写到标题旁边。
    private var emptiesFromBar = false
    private func moveEmptyButton(width: CGFloat) {
        guard let emptyTrashButton, let content = heading?.superview else { return }
        emptiesFromBar = showsTrash && total > 0 && presentation?.hasEndRoom(for: [emptyTrashButton], width: width) == true
        presentation?.endButtons = emptiesFromBar ? [emptyTrashButton] : []
        emptyTrashButton.isHidden = !showsTrash || total == 0
        guard !emptiesFromBar, emptyTrashButton.superview !== content else { return }
        emptyTrashButton.removeFromSuperview(); emptyTrashButton.followsPointer = true; emptyTrashButton.isOnBar = false
        content.addSubview(emptyTrashButton)
    }

    private func layout() {
        guard let content = heading?.superview else { return }
        // 菜单撑开、合拢途中跟着玻璃上沿走。
        let size = CGSize(width: content.bounds.width, height: menus.isEmpty ? content.bounds.height : menus.height)
        heading?.frame = CGRect(x: 18, y: size.height - 36, width: size.width - (showsTrash ? 140 : 90), height: 18)
        let title = ceil(heading?.intrinsicContentSize.width ?? 0)
        footer?.frame = emptiesFromBar ? CGRect(x: 18 + title + 6, y: size.height - 35, width: 90, height: 14)
            : CGRect(x: 18, y: 14, width: size.width - (showsTrash && total == 0 ? 36 : 165), height: 14)
        let bottom: CGFloat = emptiesFromBar ? 8 : 40
        content.subviews.first { $0.identifier?.rawValue == "files-scroll" }?.frame = CGRect(x: 8, y: bottom, width: size.width - 16, height: size.height - 48 - bottom)
        for (name, y) in [("open-folder", CGFloat(10)), ("sort-folder", size.height - 38), ("open-trash", size.height - 38), ("empty-trash", CGFloat(10))] {
            guard let button = content.subviews.first(where: { $0.identifier?.rawValue == name }) as? GlassOptionButton else { continue }
            button.frame = CGRect(x: size.width - 14 - button.fittingWidth, y: y, width: button.fittingWidth, height: 22)
        }
        let column = size.width - (showsTrash ? 16 : 34)
        if table?.tableColumns.first?.width != column { table?.tableColumns.first?.width = column }
    }

    private func load(opening: Bool = false) {
        guard let directory else { return }
        generation += 1; let token = generation
        if showsTrash { loadTrash(token, joining: opening); return }
        footer?.stringValue = "正在读取…"
        Task {
            let result: Result<[StackEntry], Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey, .localizedNameKey], options: [.skipsHiddenFiles])
                    return urls.map { url in
                        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey, .localizedNameKey])
                        return StackEntry(url: url, name: values?.localizedName ?? url.lastPathComponent, modified: values?.contentModificationDate ?? .distantPast, directory: values?.isDirectory ?? false)
                    }
                }
            }.value
            guard generation == token else { return }
            switch result {
            case .success(let files):
                // 排序期间保留用户选择的文件，而不是沿用旧行号或强行选中首项。
                let currentSelection = table.flatMap { entries.indices.contains($0.selectedRow) ? entries[$0.selectedRow].url : nil }
                entries = sortByDate ? files.sorted { $0.modified > $1.modified } : files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                entries = Array(entries.prefix(500))
                footer?.stringValue = files.isEmpty ? "文件夹为空" : "\(files.count) 项 · 按\(sortByDate ? "修改时间" : "名称")排序"
                reloadRows()
                fitPanelToContents()
                if menus.active == nil { table?.deselectAll(nil) }
                if let currentSelection, let row = entries.firstIndex(where: { $0.url == currentSelection }) {
                    table?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    table?.scrollRowToVisible(row)
                } else if currentSelection == nil, prefersKeyboardSelection, !entries.isEmpty {
                    table?.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    table?.scrollRowToVisible(0)
                }
            case .failure(let error):
                footer?.stringValue = "无法读取：\(error.localizedDescription)"
                entries = []; reloadRows(); fitPanelToContents()
            }
        }
    }
    private func loadTrash(_ token: Int, joining: Bool) {
        if trashListing == nil { footer?.stringValue = "正在读取…" }
        Task {
            let result = await fetchTrash(asking: true, joining: joining)
            guard generation == token, showsTrash else { return }
            // 与正显示的一样就不重排，免得打断指针选中的行。
            if case .success(let listing) = result, listing.total == total, total > 0,
               listing.entries.map(\.url) == entries.map(\.url) { return }
            fillTrash(result)
        }
    }

    private func fillTrash(_ result: Result<TrashListing, TrashContents.Failure>) {
        switch result {
        case .success(let listing):
            total = listing.total
            entries = listing.entries
            footer?.stringValue = total == 0 ? "废纸篓是空的" : "\(total) 项"
        case .failure(let failure):
            entries = []; total = 0
            if case .notPermitted = failure { footer?.stringValue = "要在系统设置“自动化”中允许控制访达" }
            else { footer?.stringValue = "访达没有回应，请再试一次" }
        }
        reloadRows()
        fitPanelToContents()
        if menus.active == nil { table?.deselectAll(nil) }
        if prefersKeyboardSelection, !entries.isEmpty { table?.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
    }

    /// 读一次清单并记下来。joining：正好有一次在读就等它，不再另问访达；内容刚变过时不能等旧的那次。
    private func fetchTrash(asking: Bool, joining: Bool) async -> Result<TrashListing, TrashContents.Failure> {
        if joining, let running = trashTask {
            let result = await running.value
            // 预读不弹授权询问，没读到时再正式问一次。
            if case .success = result { return result }
            if !asking { return result }
        }
        let read = readTrash, started = ProcessInfo.processInfo.systemUptime
        trashReads &+= 1
        let number = trashReads
        // 先记下清单再交回结果：几处同时在等时，谁先醒来都能看到。
        let task = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                read(asking).map { found in
                    TrashListing(entries: found.prefix(500).map { StackEntry(url: $0.url, name: $0.name, modified: $0.trashed, directory: $0.directory) }, total: found.count)
                }
            }.value
            // 等的时候内容又变了、开始了新的一次：以新的为准。
            guard let self, self.trashReads == number else { return result }
            self.trashTask = nil
            let now = ProcessInfo.processInfo.systemUptime
            if case .success(let listing) = result { self.trashListing = (listing, now, now - started) } else { self.trashListing = nil }
            return result
        }
        trashTask = task
        return await task.value
    }

    private var hasFreshTrash: Bool { trashListing.map { ProcessInfo.processInfo.systemUptime - $0.time < 10 } ?? false }

    /// 指针停到废纸篓图标上：先把清单读好，右键时就能一次弹到位。只是路过不读；上次读得很慢（东西极多）也不提前读，免得老去占用访达。
    func hoverTrash(_ inside: Bool) {
        trashHover?.cancel(); trashHover = nil
        guard inside, !isOpen, !hasFreshTrash, trashTask == nil, (trashListing?.cost ?? 0) < 0.5 else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isOpen, self.trashTask == nil else { return }
                Task { _ = await self.fetchTrash(asking: false, joining: true) }
            }
        }
        trashHover = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    /// 有清单了再展开，免得先弹出一小截、读到后又撑大。最多等 0.3 秒，到时用上次的清单，没有就先显示“正在读取…”。
    func whenTrashReady(_ open: @escaping () -> Void) {
        trashHover?.cancel(); trashHover = nil
        trashWait &+= 1
        if (isOpen && showsTrash) || hasFreshTrash { open(); return }
        let token = trashWait
        let proceed = { [weak self] in
            guard let self, self.trashWait == token else { return }
            self.trashWait &+= 1
            open()
        }
        Task { _ = await fetchTrash(asking: true, joining: true); proceed() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { proceed() } }
    }

    /// 废纸篓的内容变了（拖出、清空、又删了文件）：面板开着就重读，没开就不再用旧清单。
    func reloadTrash() {
        if isOpen, showsTrash { load() } else { trashListing = nil; trashTask = nil; trashReads &+= 1 }
    }

    @objc private func requestEmptyTrash() { hide(reason: "empty-trash"); onEmptyTrash?() }

    /// 今天、昨天，更早写日期，往年带年份。
    static func dayText(_ date: Date, now: Date = Date()) -> String {
        guard date != .distantPast else { return "" }
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "今天" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) { return "昨天" }
        let formatter = DateFormatter()
        formatter.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "M月d日" : "yyyy年M月d日"
        return formatter.string(from: date)
    }

    /// 收纳栏里大多是当天放的：今天写几点，更早写日期。
    static func addedText(_ date: Date) -> String {
        guard date.timeIntervalSince1970 > 0 else { return "" }
        return Calendar.current.isDateInToday(date) ? NextMeetingWidget.time(date) : dayText(date)
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // 接收方（访达）在松手之后才真正移动文件，稍等再读。
        guard !operation.isEmpty else { return }
        let dragged = directory, trash = showsTrash
        for delay in [0.4, 1.5] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isOpen, self.showsTrash == trash, self.directory == dragged else { return }
                self.load()
            }
        }
    }

    @objc private func openClickedRow(_ sender: NSTableView) {
        // NSTableView 的方向键选择也会发送 action；只有真正的鼠标行点击才能单击打开。
        guard let type = NSApp.currentEvent?.type, type == .leftMouseDown || type == .leftMouseUp,
              entries.indices.contains(sender.clickedRow) else { return }
        openEntry(at: sender.clickedRow)
    }
    @objc private func openSelected() {
        guard let row = table?.selectedRow else { return }
        openEntry(at: row)
    }
    private func openEntry(at row: Int) {
        // 废纸篓里的文件打不开（系统会要求先移出来），点一行什么也不做。
        guard !showsTrash, entries.indices.contains(row) else { return }
        NSWorkspace.shared.open(entries[row].url); hide()
    }
    @objc private func openDirectory() { if let directory { NSWorkspace.shared.open(directory) }; hide() }
    @objc private func toggleSort() { sortByDate.toggle(); load() }
    /// 正在移到桌面的文件，移完之前不再移第二次。
    private var movingToDesktop: Set<URL> = []
    private func menu(for row: Int) -> NSMenu {
        guard entries.indices.contains(row) else { return NSMenu() }
        let url = entries[row].url
        let menu = NSMenu()
        menu.delegate = self
        if showsTrash {
            menu.addItem(ShelfMenuItem("移到桌面") { [weak self] in
                guard let self, self.movingToDesktop.insert(url).inserted else { return }
                // 从外接磁盘移过来是整份拷贝，不能占着主线程。
                Task {
                    let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                        do { _ = try TrashContents.moveToDesktop(url); return nil } catch { return error.localizedDescription }
                    }.value
                    self.movingToDesktop.remove(url)
                    if let failure { ShelfAppActions.showError(title: "无法移到桌面", message: failure) }
                    self.reloadTrash()
                }
            })
            menu.addItem(ShelfMenuItem("在访达中显示") { [weak self] in NSWorkspace.shared.activateFileViewerSelecting([url]); self?.hide() })
            return menu
        }
        menu.addItem(ShelfMenuItem("打开") { [weak self] in NSWorkspace.shared.open(url); self?.hide() })
        menu.addItem(ShelfMenuItem("在访达中显示") { [weak self] in NSWorkspace.shared.activateFileViewerSelecting([url]); self?.hide() })
        menu.addItem(ShelfMenuItem("拷贝") { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([url as NSURL]) })
        menu.addItem(.separator())
        menu.addItem(ShelfMenuItem("移到废纸篓") { [weak self] in
            NSWorkspace.shared.recycle([url]) { [weak self] _, error in
                let message = error?.localizedDescription
                Task { @MainActor [weak self] in
                    if let message { ShelfAppActions.showError(title: "无法移到废纸篓", message: message) }
                    if let self, self.isOpen { self.load() }
                }
            }
        })
        return menu
    }
    /// 指针移到哪一行就选中哪一行，移开就取消；与键盘选中是同一个状态。
    private func hoverRow(_ row: Int?) {
        guard isOpen, !isPresentingMenu, let table else { return }
        if let menu = menus.active { menu.grown.hover(atScreenPoint: NSEvent.mouseLocation); return }
        if let row { if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) } }
        else if table.selectedRow >= 0 { table.deselectAll(nil) }
    }
    // MARK: 从某一行上方撑开的右键菜单

    /// 长在应用栏玻璃上时撑开，返回 nil；放不下或单独弹出时返回菜单，由系统弹出。
    private func openRowMenu(_ row: Int) -> NSMenu? {
        let menu = menu(for: row)
        guard entries.indices.contains(row), menu.numberOfItems > 0, let table, let scroll = table.enclosingScrollView,
              let width = heading?.superview?.bounds.width, let room = presentation?.maximumHeight else { return menu }
        let key = entries[row].url.path
        if menus.active?.key == key { closeRowMenu(); return nil }
        guard DockGrownMenu(id: "", menu: menu, width: width).size.height + rowPitch + 120 <= room else { closeRowMenu(); return menu }
        menus.close()
        if menus.isEmpty { restingScroll = max(0, table.frame.height - scroll.contentView.bounds.maxY) }
        if let old = menus.openings.first(where: { $0.key == key }) { menus.drop(old) }
        menuRows[key] = row
        let opening = menus.open(key: key, menu: menu, width: width)
        opening.grown.onActivate = { [weak self, weak opening] item in
            guard let self, let opening, self.menus.active === opening else { return }
            self.closeRowMenu()
            DockGrownMenu.perform(item)
        }
        opening.grown.onHighlight = { [weak self] _ in self?.updateMenuRows() }
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        updateMenuRows()
        fitPanelToContents()
        return nil
    }

    @discardableResult
    private func closeRowMenu() -> Bool {
        guard menus.close() else { return false }
        updateMenuRows()
        fitPanelToContents()
        return true
    }

    private func resetMenus() {
        guard !menus.isEmpty else { return }
        menus.removeAll()
        placeMenuRows()
        menuRows = [:]
        // 正收起时又展开，内容尺寸可能没变，不会自动重排。
        layout()
        for row in 0..<(table?.numberOfRows ?? 0) { table?.rowView(atRow: row, makeIfNecessary: false)?.alphaValue = 1 }
        updateMenuRows()
    }

    /// 内容变了：开着菜单的文件还在就跟到新的行，不在了就合拢。
    private func reloadRows() {
        for opening in menus.openings {
            if let row = entries.firstIndex(where: { $0.url.path == opening.key }) { menuRows[opening.key] = row }
            else if menus.active === opening { menus.close() }
        }
        table?.reloadData()
        placeMenuRows()
        if let active = menus.active, let row = menuRows[active.key] { table?.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        updateMenuRows()
    }

    private func advanceMenus(delta: TimeInterval, reduceMotion: Bool) -> Bool {
        guard !menus.isEmpty, !menus.isFrozen else { return false }
        let moving = menus.step(delta, reduceMotion: reduceMotion)
        layout()
        placeMenuRows()
        guard menus.isEmpty else { return moving }
        menuRows = [:]
        placeMenuScroll(top: 0)
        updateMenuRows()
        // 指针可能就停在某一行上，系统不会再发一次移动。
        (table as? StackTableView)?.refreshHover()
        return false
    }

    /// 空当做成那一行自己的高度，上面的行自然往上让；菜单视图放在这一行里，跟着行走。
    private func placeMenuRows() {
        guard let table, table.enclosingScrollView != nil else { return }
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        table.noteHeightOfRows(withIndexesChanged: IndexSet(menuRows.values.filter(entries.indices.contains)))
        NSAnimationContext.endGrouping()
        table.layoutSubtreeIfNeeded()
        let document = entries.isEmpty ? 0 : table.rect(ofRow: entries.count - 1).maxY
        var top: CGFloat = 0
        for opening in menus.openings {
            guard let row = menuRows[opening.key], entries.indices.contains(row), let view = table.rowView(atRow: row, makeIfNecessary: true) else {
                opening.grown.clip.removeFromSuperview(); continue
            }
            if opening.grown.clip.superview !== view { view.addSubview(opening.grown.clip) }
            opening.place(in: CGRect(x: -8, y: 0, width: view.bounds.width + 16, height: opening.gap))
            top = document - table.rect(ofRow: row).minY
        }
        updateRowAlpha()
        if !menus.isEmpty { placeMenuScroll(top: top) }
    }

    private func placeMenuScroll(top: CGFloat) {
        guard let table, let scroll = table.enclosingScrollView else { return }
        let document = entries.isEmpty ? 0 : table.rect(ofRow: entries.count - 1).maxY
        let viewport = scroll.contentSize.height
        let offset = menus.scrollOffset(resting: restingScroll, menuTop: top, viewport: viewport, document: document)
        let y = max(0, document - viewport - offset)
        if abs(scroll.contentView.bounds.minY - y) > 0.01 { scroll.contentView.scroll(to: CGPoint(x: 0, y: y)); scroll.reflectScrolledClipView(scroll.contentView) }
    }

    private func updateRowAlpha() {
        table?.enumerateAvailableRowViews { view, row in
            guard self.entries.indices.contains(row) else { return }
            let alpha = self.menus.alpha(of: self.entries[row].url.path)
            if view.alphaValue != alpha { view.alphaValue = alpha }
        }
    }

    /// 开着菜单的那一行保持选中的底色；指针移到菜单项上时换成淡底，强调色只留给那一项。
    private func updateMenuRows() {
        let active = menus.active
        table?.enumerateAvailableRowViews { view, row in
            guard self.entries.indices.contains(row) else { return }
            (view as? StackRowView)?.isQuiet = active?.key == self.entries[row].url.path && active?.grown.hasHighlight == true
        }
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let extra = entries.indices.contains(row) ? menus.openings.reduce(CGFloat(0)) { $0 + (menuRows[$1.key] == row ? $1.gap : 0) } : 0
        return rowPitch - 2 + extra
    }
    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        guard entries.indices.contains(row) else { return }
        rowView.alphaValue = menus.alpha(of: entries[row].url.path)
    }

    func menuWillOpen(_ menu: NSMenu) { isPresentingMenu = true }
    func menuDidClose(_ menu: NSMenu) { isPresentingMenu = false }
    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        entries.indices.contains(row) ? entries[row].url as NSURL : nil
    }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        let cell = StackCellView(frame: CGRect(x: 0, y: 0, width: tableColumn?.width ?? tableView.bounds.width, height: tableView.rowHeight))
        if showsTrash { fillTrashCell(cell, entry: entry); return cell }
        let icon = NSImageView(frame: CGRect(x: 8, y: 4, width: 30, height: 30)); icon.image = NSWorkspace.shared.icon(forFile: entry.url.path)
        let text = GlassLabel.make(entry.name, font: .systemFont(ofSize: 13)); text.lineBreakMode = .byTruncatingMiddle
        text.frame = CGRect(x: 48, y: 11, width: max(80, cell.bounds.width - 59), height: 16)
        text.autoresizingMask = [.width]
        cell.addSubview(icon); cell.addSubview(text); cell.textField = text; cell.imageView = icon
        cell.setAccessibilityLabel(entry.name)
        return cell
    }
    private func fillTrashCell(_ cell: StackCellView, entry: StackEntry) {
        let height = cell.bounds.height
        let icon = NSImageView(frame: CGRect(x: 10, y: (height - 18) / 2, width: 18, height: 18)); icon.image = NSWorkspace.shared.icon(forFile: entry.url.path)
        let date = GlassLabel.make(Self.dayText(entry.modified), font: .systemFont(ofSize: 11), color: GlassInk.secondary)
        date.sizeToFit()
        date.frame.origin = CGPoint(x: cell.bounds.width - 10 - date.frame.width, y: (height - date.frame.height) / 2)
        date.autoresizingMask = [.minXMargin]
        let text = GlassLabel.make(entry.name, font: .systemFont(ofSize: 13)); text.lineBreakMode = .byTruncatingMiddle
        text.frame = CGRect(x: 36, y: (height - 16) / 2, width: max(60, date.frame.minX - 8 - 36), height: 16)
        text.autoresizingMask = [.width]
        cell.addSubview(icon); cell.addSubview(text); cell.addSubview(date)
        cell.textField = text; cell.imageView = icon; cell.detail = date
        cell.setAccessibilityLabel([entry.name, date.stringValue].filter { !$0.isEmpty }.joined(separator: "，"))
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = StackRowView(); view.lineHeight = rowPitch - 2
        return view
    }
}

/// 选中（悬停或键盘）铺强调色圆角底，面板圆角 20、四周留 8，这里 12 同心。
@MainActor private final class StackRowView: NSTableRowView {
    /// 这一行本来的高度；上方撑开了菜单时，视图比它高，内容和底色都在最下面这一截。
    var lineHeight: CGFloat = 0
    /// 正开着右键菜单、指针在菜单项上：底色换成淡的。
    var isQuiet = false { didSet { if oldValue != isQuiet { updateCells(); needsDisplay = true } } }
    override var isSelected: Bool { didSet { updateCells() } }
    private func updateCells() { for case let cell as StackCellView in subviews { cell.isOnAccent = isSelected && !isQuiet } }
    override func didAddSubview(_ subview: NSView) { super.didAddSubview(subview); (subview as? StackCellView)?.isOnAccent = isSelected && !isQuiet }
    override func drawSelection(in dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (isQuiet ? NSColor.white.withAlphaComponent(dark ? 0.18 : 0.5) : .controlAccentColor).setFill()
        let height = lineHeight > 0 ? min(lineHeight, bounds.height) : bounds.height
        let line = CGRect(x: 0, y: isFlipped ? bounds.height - height : 0, width: bounds.width, height: height)
        let radius = min(12, height / 2)
        NSBezierPath(roundedRect: line, xRadius: radius, yRadius: radius).fill()
    }
}
@MainActor private final class StackCellView: NSTableCellView {
    var detail: GlassLabel?
    var isOnAccent = false { didSet { (textField as? GlassLabel)?.isOnAccent = isOnAccent; detail?.isOnAccent = isOnAccent } }
}

@MainActor private final class StackPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}
@MainActor private final class StackTableView: NSTableView {
    var onOpen: (() -> Void)?
    /// 自己撑开菜单时返回 nil，否则返回要由系统弹出的菜单。
    var onContext: ((Int) -> NSMenu?)?
    /// 菜单开着时按键先给它；返回 true 表示已处理。
    var onKey: ((NSEvent) -> Bool)?
    /// 按下左键：菜单开着时只合拢菜单，返回 true。
    var onPress: (() -> Bool)?
    /// 右键按下后拖动、松开。
    var onMenuDrag: ((_ ended: Bool) -> Void)?
    var locksScrolling: (() -> Bool)?
    var onKeyboardNavigation: (() -> Void)?
    var onHover: ((Int?) -> Void)?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    private func hover(_ event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        onHover?(row >= 0 ? row : nil)
    }
    override func mouseEntered(with event: NSEvent) { hover(event) }
    override func mouseMoved(with event: NSEvent) { hover(event) }
    override func mouseExited(with event: NSEvent) { onHover?(nil) }
    override func scrollWheel(with event: NSEvent) {
        if locksScrolling?() == true { return }
        super.scrollWheel(with: event); hover(event)
    }
    func refreshHover() {
        guard let window, window.isVisible else { return }
        let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        let row = visibleRect.contains(point) ? row(at: point) : -1
        onHover?(row >= 0 ? row : nil)
    }
    override func mouseDown(with event: NSEvent) { if onPress?() != true { super.mouseDown(with: event) } }
    override func rightMouseDragged(with event: NSEvent) { onMenuDrag?(false) }
    override func rightMouseUp(with event: NSEvent) { onMenuDrag?(true) }
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0 else { _ = onPress?(); return nil }
        selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        return onContext?(row)
    }
    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true { return }
        let plainNavigation = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if plainNavigation, [123, 124, 125, 126, 115, 119].contains(event.keyCode) {
            onKeyboardNavigation?()
            if selectedRow < 0, numberOfRows > 0, [125, 126, 115, 119].contains(event.keyCode) {
                let row = event.keyCode == 119 || event.keyCode == 126 ? numberOfRows - 1 : 0
                selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                scrollRowToVisible(row)
                return
            }
        }
        if event.keyCode == 36 || event.keyCode == 76 { onOpen?() } else { super.keyDown(with: event) }
    }
}
