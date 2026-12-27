import AppKit

/// 一个外接磁盘（U 盘、移动硬盘、存储卡、打开的安装映像）。
struct ExternalDisk: Sendable, Equatable {
    var url: URL
    var name: String
    var free: Int64
    var total: Int64

    /// 列出能推出的本地磁盘，不含网络磁盘。磁盘休眠时读容量可能要等它转起来，只在后台调用。
    static func list() -> [ExternalDisk] {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsRootFileSystemKey,
                                         .volumeLocalizedNameKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]
        return (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: Array(keys), options: .skipHiddenVolumes) ?? []).compactMap { url in
            guard url.path.hasPrefix("/Volumes/"), let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsRootFileSystem != true, values.volumeIsLocal == true,
                  values.volumeIsInternal != true || values.volumeIsEjectable == true || values.volumeIsRemovable == true else { return nil }
            return ExternalDisk(url: url, name: values.volumeLocalizedName ?? url.lastPathComponent,
                                free: Int64(values.volumeAvailableCapacity ?? 0), total: Int64(values.volumeTotalCapacity ?? 0))
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func size(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter(); formatter.countStyle = .file; formatter.allowedUnits = [.useMB, .useGB, .useTB]
        return formatter.string(fromByteCount: bytes)
    }
}

/// 外接磁盘小组件：插上才出现在栏上，全部推出后自己消失。栏上是系统的外接磁盘图标，剩余空间靠悬停提示。
/// 展开后每个磁盘一张卡片，点卡片在访达打开，右边圆钮推出；不止一个时底部有“全部推出”。
@MainActor
final class DiskWidget: DockWidget {
    var module: ShelfModule
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?

    private var disks: [ExternalDisk] = []
    /// 正在推出的磁盘路径。
    private var ejecting: Set<String> = []
    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private var generation = 0
    private weak var panelView: DiskPanelView?

    init(module: ShelfModule) {
        self.module = module
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            })
        }
        // 剩余空间会随拷贝变化，插着磁盘时每分钟核对一次。
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, !self.disks.isEmpty { self.reload() } }
        }
        timer.tolerance = 15
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        reload()
    }

    isolated deinit {
        timer?.invalidate()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    private func reload() {
        generation += 1
        let token = generation
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) { ExternalDisk.list() }.value
            guard let self, token == self.generation else { return }
            self.receive(found)
        }
    }

    func receive(_ found: [ExternalDisk]) {
        guard found != disks else { return }
        disks = found
        ejecting.formIntersection(found.map(\.url.path))
        onContentChange?()
        panelView?.update(disks: disks, ejecting: ejecting)
    }

    private func eject(_ targets: [ExternalDisk]) {
        for disk in targets where !ejecting.contains(disk.url.path) {
            ejecting.insert(disk.url.path)
            FileManager.default.unmountVolume(at: disk.url, options: [.allPartitionsAndEjectDisk, .withoutUI]) { [weak self] error in
                let blocker = (error as NSError?)?.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? Int
                // 同一块盘上的几个分区一起推出时，后一个会报找不到；磁盘已经不在就算成功。
                let failed = error != nil && FileManager.default.fileExists(atPath: disk.url.path)
                Task { @MainActor in self?.finishEject(disk, failed: failed, blocker: blocker) }
            }
        }
        panelView?.update(disks: disks, ejecting: ejecting)
    }

    private func finishEject(_ disk: ExternalDisk, failed: Bool, blocker: Int?) {
        ejecting.remove(disk.url.path)
        panelView?.update(disks: disks, ejecting: ejecting)
        reload()
        guard failed else { return }
        let app = blocker.flatMap { NSRunningApplication(processIdentifier: pid_t($0))?.localizedName }
        ShelfAppActions.showError(title: "“\(disk.name)”没能推出", message: app.map { "“\($0)”正在使用它，关掉后再试。" } ?? "有 App 正在使用它，关掉其中打开的文件后再试。")
    }

    // MARK: DockWidget

    var isShown: Bool { !disks.isEmpty }
    var summary: String {
        guard let first = disks.first else { return "外接磁盘" }
        return disks.count == 1 ? "\(first.name)：剩 \(ExternalDisk.size(first.free))" : "\(disks.count) 个外接磁盘"
    }
    var panelWidth: CGFloat? { 300 }
    func activate(unit: CGPoint?, span: Int) -> Bool { true }
    func panelVisibilityChanged(_ visible: Bool) { if visible { reload() } }

    func makePanelContent(width: CGFloat) -> NSView? {
        let view = DiskPanelView(width: width)
        view.update(disks: disks, ejecting: ejecting)
        view.onOpen = { NSWorkspace.shared.open($0.url) }
        view.onEject = { [weak self] in self?.eject($0) }
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        panelView = view
        return view
    }

    func menuItems() -> [NSMenuItem] {
        let title = disks.count == 1 ? "推出“\(disks[0].name)”" : "全部推出"
        return [ShelfMenuItem(title) { [weak self] in if let self { self.eject(self.disks) } }]
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) { Self.drawIcon(in: rect) }

    /// 系统给外接磁盘用的那张黄色图标，访达里也是它。
    private static let icon = NSImage(contentsOfFile: "/System/Library/Extensions/IOStorageFamily.kext/Contents/Resources/External.icns")
        ?? NSImage(systemSymbolName: "externaldrive.fill", accessibilityDescription: nil)

    static func drawIcon(in rect: CGRect) {
        icon?.draw(in: rect.insetBy(dx: rect.width * 0.0235, dy: rect.height * 0.0235), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                   hints: [.interpolation: NSImageInterpolation.high.rawValue])
    }
}

/// 外接磁盘的展开面板：一个磁盘一张卡片，细条是用了多少。
@MainActor
final class DiskPanelView: WidgetPanelView {
    var onOpen: ((ExternalDisk) -> Void)?
    var onEject: (([ExternalDisk]) -> Void)?
    private var disks: [ExternalDisk] = []
    private var ejecting: Set<String> = []

    func update(disks: [ExternalDisk], ejecting: Set<String>) {
        self.disks = disks; self.ejecting = ejecting
        reloadRows()
    }

    override func compose() -> CGFloat {
        var y: CGFloat = 0
        for (index, disk) in disks.enumerated() {
            let row = CGRect(x: 0, y: y + (index == 0 ? 0 : Self.rowGap), width: width, height: 72), path = disk.url.path, isBusy = ejecting.contains(path)
            let note = "剩 \(ExternalDisk.size(disk.free))，共 \(ExternalDisk.size(disk.total))"
            let button = CGRect(x: width - 38, y: row.minY + 14, width: 26, height: 26)
            let onRow = zone("open-\(path)", row, disk.name, value: note, press: { [weak self] in self?.onOpen?(disk); self?.closeWidgetPanel() })
            let onButton = !isBusy && zone("eject-\(path)", button.insetBy(dx: -5, dy: -5), "推出“\(disk.name)”", needsHover: true, press: { [weak self] in self?.onEject?([disk]) })
            let hot = onRow || onButton
            card(row, hovered: hot)
            if painting { DiskWidget.drawIcon(in: CGRect(x: 10, y: row.minY + 9, width: 36, height: 36)) }
            var trailing = width - button.minX
            if isBusy {
                trailing = 12 + text("正在推出…", 11, .regular, hot ? .white : GlassInk.secondary, x: width - 12, middle: button.midY, anchor: 1, plain: hot)
            } else {
                fill(button, radius: 13, onButton ? .white : hot ? NSColor(white: 1, alpha: 0.28) : .labelColor.withAlphaComponent(0.1))
                symbol("eject.fill", 11, onButton ? .controlAccentColor : hot ? .white : .labelColor, at: CGPoint(x: button.midX, y: button.midY))
            }
            let limit = width - trailing - 8 - 54
            text(disk.name, 13, .semibold, hot ? .white : .labelColor, x: 54, middle: row.minY + 19, limit: limit, plain: hot)
            text(note, 11, .regular, hot ? .white : GlassInk.secondary, x: 54, middle: row.minY + 36, limit: limit, plain: hot)
            let used = disk.total > 0 ? CGFloat(disk.total - disk.free) / CGFloat(disk.total) : 0
            meter(CGRect(x: 12, y: row.maxY - 16, width: width - 24, height: 6), used, hot ? .white : DockWidgetTile.rgb(0xF5A800), track: hot ? NSColor(white: 1, alpha: 0.3) : .labelColor.withAlphaComponent(0.12))
            y = row.maxY
        }
        guard disks.count > 1 else { return y }
        let all = CGRect(x: 0, y: y + Self.blockGap, width: width, height: 32)
        button("eject-all", "全部推出", all, size: 13) { [weak self] in if let self { self.onEject?(self.disks) } }
        return all.maxY
    }
}
