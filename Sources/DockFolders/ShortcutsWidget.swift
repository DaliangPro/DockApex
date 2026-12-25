import AppKit

/// 读取与运行系统“快捷指令”：用系统自带的 shortcuts 命令（公开），快捷指令本身要的权限由它自己申请。
enum ShortcutsRunner {
    nonisolated static let tool = "/usr/bin/shortcuts"

    /// 列出所有快捷指令名称（每行一个）。
    nonisolated static func list() async -> [String] {
        let result = await run([ "list" ])
        guard result.status == 0 else { return [] }
        return result.output.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
    }

    /// 运行一个快捷指令，返回退出码与错误输出。
    nonisolated static func run(name: String) async -> (status: Int32, error: String) {
        let result = await run(["run", name])
        return (result.status, result.error)
    }

    private nonisolated static func run(_ arguments: [String]) async -> (status: Int32, output: String, error: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: tool)
                process.arguments = arguments
                let output = Pipe(), error = Pipe()
                process.standardOutput = output; process.standardError = error
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: (-1, "", error.localizedDescription)); return
                }
                let out = output.fileHandleForReading.readDataToEndOfFile()
                let err = error.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: (process.terminationStatus, String(decoding: out, as: UTF8.self),
                                                String(decoding: err, as: UTF8.self)))
            }
        }
    }
}

/// 按钮的图标：快捷指令自己的图标系统不对外提供，按名称猜一个，不合适可以自己换。
enum ShortcutIcon {
    /// 可以挑的图标。
    static let choices = ["bolt.fill", "moon.fill", "character.bubble.fill", "doc.on.doc.fill", "house.fill", "briefcase.fill", "camera.fill", "photo.fill",
                          "music.note", "speaker.slash.fill", "video.fill", "message.fill", "envelope.fill", "calendar", "timer", "lightbulb.fill",
                          "battery.100percent.bolt", "wifi", "folder.fill", "doc.text.fill", "link", "sparkles", "cart.fill", "star.fill"]
    private static let guesses: [(words: [String], icon: String)] = [
        (["专注", "勿扰", "睡", "晚安"], "moon.fill"), (["翻译", "译"], "character.bubble.fill"), (["剪贴板", "复制", "拷贝", "合并"], "doc.on.doc.fill"),
        (["回家", "下班", "到家"], "house.fill"), (["上班", "工作"], "briefcase.fill"), (["截图", "截屏", "拍"], "camera.fill"), (["图", "照片"], "photo.fill"),
        (["音乐", "歌", "播放"], "music.note"), (["静音"], "speaker.slash.fill"), (["会议", "开会"], "video.fill"), (["消息", "微信", "短信"], "message.fill"),
        (["邮件"], "envelope.fill"), (["日历", "日程"], "calendar"), (["计时", "闹钟", "倒计时"], "timer"), (["灯"], "lightbulb.fill"),
        (["充电", "电池", "电量"], "battery.100percent.bolt"), (["网络", "wifi", "热点"], "wifi"), (["文件夹", "整理"], "folder.fill"),
        (["pdf", "文档", "笔记", "备忘"], "doc.text.fill"), (["链接", "网址"], "link"), (["ai", "总结"], "sparkles"), (["买", "购物"], "cart.fill"),
    ]
    static func guess(_ name: String) -> String {
        let name = name.lowercased()
        return guesses.first { $0.words.contains { name.contains($0) } }?.icon ?? choices[0]
    }
}

/// 快捷指令小组件：1、2、4 个按钮，点按钮直接运行，不展开；空按钮点了展开选择列表。右键选一个按钮，在同一个面板里换图标、颜色，更换或清除。
@MainActor
final class ShortcutsWidget: DockWidget {
    var module: ShelfModule
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    private static var cachedNames: [String] = []
    static var names: [String] { cachedNames }
    private static var loading = false
    /// 读取途中又来要的，读完一起告诉。
    private static var waiting: [@MainActor () -> Void] = []
    private var running: Set<Int> = []
    /// 空按钮展开选择列表时，记下要填哪个位置。
    private var pickingSlot = 0
    /// 右键菜单里选了要更换的位置：下一次展开就是给它选，不运行。
    private var requestedSlot: Int?

    init(module: ShelfModule) {
        self.module = module
        Self.reloadNames()
    }

    /// 后台刷新快捷指令列表，供右键菜单和选择列表使用。
    static func reloadNames(then completion: (@MainActor () -> Void)? = nil) {
        if let completion { waiting.append(completion) }
        guard !loading else { return }
        loading = true
        Task {
            let names = await ShortcutsRunner.list()
            await MainActor.run {
                cachedNames = names; loading = false
                let ready = waiting; waiting = []
                ready.forEach { $0() }
            }
        }
    }

    func name(at slot: Int) -> String? {
        guard let names = module.shortcuts, names.indices.contains(slot), !names[slot].isEmpty else { return nil }
        return names[slot]
    }

    private func icon(at slot: Int) -> String {
        if let icons = module.shortcutIcons, icons.indices.contains(slot), !icons[slot].isEmpty { return icons[slot] }
        return ShortcutIcon.guess(name(at: slot) ?? "")
    }
    private func color(at slot: Int) -> Int {
        if let colors = module.shortcutColors, colors.indices.contains(slot), DockWidgetTile.lamps.indices.contains(colors[slot]) { return colors[slot] }
        return slot % DockWidgetTile.lamps.count
    }

    var summary: String {
        let names = (0..<4).compactMap(name(at:))
        return names.isEmpty ? "快捷指令：点按选择" : "快捷指令：" + names.joined(separator: "、")
    }

    func activate(unit: CGPoint?, span: Int) -> Bool {
        if let slot = requestedSlot {
            requestedSlot = nil; pickingSlot = slot
            Self.reloadNames()
            return true
        }
        let slot = unit.map { min(span - 1, max(0, Int($0.x * CGFloat(span)))) } ?? 0
        guard let name = name(at: slot) else {
            pickingSlot = slot
            Self.reloadNames()
            return true
        }
        run(name, slot: slot)
        return false
    }

    private func run(_ name: String, slot: Int) {
        guard !running.contains(slot) else { return }
        running.insert(slot); onContentChange?()
        Task { [weak self] in
            let result = await ShortcutsRunner.run(name: name)
            guard let self else { return }
            self.running.remove(slot); self.onContentChange?()
            if result.status != 0 {
                let message = result.error.trimmingCharacters(in: .whitespacesAndNewlines)
                ShelfAppActions.showError(title: "快捷指令“\(name)”没有运行成功", message: message.isEmpty ? "退出码 \(result.status)。" : message)
            }
        }
    }

    func assign(_ name: String?, slot: Int) {
        var names = module.shortcuts ?? []
        while names.count <= slot { names.append("") }
        names[slot] = name ?? ""
        while names.last == "" { names.removeLast() }
        var next = module; next.shortcuts = names.isEmpty ? nil : names
        // 清除时图标和颜色一起回到默认；换成另一个时图标重新按名称猜，颜色留着。
        if var icons = next.shortcutIcons, icons.indices.contains(slot) { icons[slot] = ""; next.shortcutIcons = icons.allSatisfy(\.isEmpty) ? nil : icons }
        if name == nil, var colors = next.shortcutColors, colors.indices.contains(slot) { colors[slot] = -1; next.shortcutColors = colors.allSatisfy { $0 < 0 } ? nil : colors }
        onModuleChange?(next, name.map { "快捷指令按钮已设为“\($0)”。" } ?? "快捷指令按钮已清除。")
    }

    private func setLook(icon: String? = nil, color: Int? = nil, slot: Int) {
        var next = module
        if let icon {
            var icons = next.shortcutIcons ?? []
            while icons.count <= slot { icons.append("") }
            icons[slot] = icon; next.shortcutIcons = icons
        }
        if let color {
            var colors = next.shortcutColors ?? []
            while colors.count <= slot { colors.append(-1) }
            colors[slot] = color; next.shortcutColors = colors
        }
        onModuleChange?(next, "快捷指令按钮的\(icon == nil ? "颜色" : "图标")已更新。")
    }

    /// 图标一行八个，比默认的面板宽一点。
    var panelWidth: CGFloat? { name(at: pickingSlot) == nil ? nil : 244 }

    func makePanelContent(width: CGFloat) -> NSView? {
        let slot = pickingSlot
        let look = name(at: slot) == nil ? nil : ShortcutLookView(width: width, icon: icon(at: slot), color: color(at: slot))
        look?.onIcon = { [weak self] in self?.setLook(icon: $0, slot: slot) }
        look?.onColor = { [weak self] in self?.setLook(color: $0, slot: slot) }
        let view = ShortcutPickerView(width: width, names: Self.cachedNames, loading: Self.loading, current: name(at: slot), look: look)
        view.onClear = { [weak self, weak view] in
            self?.assign(nil, slot: slot)
            view?.closeWidgetPanel()
        }
        view.onPick = { [weak self, weak view] name in
            self?.assign(name, slot: slot)
            view?.closeWidgetPanel()
        }
        if Self.loading || Self.cachedNames.isEmpty {
            Self.reloadNames { [weak self, weak view] in
                view?.update(names: ShortcutsWidget.cachedNames, loading: false)
                self?.onPanelContentChange?()
            }
        }
        return view
    }

    func menuItems() -> [NSMenuItem] {
        Self.reloadNames()
        let span = max(1, module.span)
        var items: [NSMenuItem] = []
        for slot in 0..<span {
            let current = name(at: slot)
            let title = span == 1 ? (current == nil ? "选择快捷指令…" : "更换或改图标…") : "按钮 \(slot + 1)：\(current ?? "未设置")"
            let item = ShelfMenuItem(title) { [weak self] in self?.requestedSlot = slot; self?.onOpenRequest?() }
            items.append(item)
        }
        items.append(ShelfMenuItem("打开快捷指令") {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.shortcuts") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        })
        return items
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) {
        DockWidgetTile.keys(in: rect, (0..<max(1, span)).map { slot in
            name(at: slot).map { .init(symbol: icon(at: slot), name: $0, color: color(at: slot), lit: running.contains(slot)) } ?? .init(symbol: "plus", name: "添加", color: nil)
        })
    }

    /// 设置里卡片上的样例。
    static func drawSample(in rect: CGRect, span: Int) {
        DockWidgetTile.keys(in: rect, Array([.init(symbol: "character.bubble.fill", name: "翻译", color: 0), .init(symbol: "doc.on.doc.fill", name: "拷贝", color: 2),
                                             .init(symbol: "moon.fill", name: "专注", color: 1), .init(symbol: "house.fill", name: "回家", color: 3)].prefix(max(1, span))))
    }
}

/// 换按钮的图标和颜色：点了马上换，面板不收起。选中的图标铺强调色，选中的颜色大一圈。
@MainActor
final class ShortcutLookView: NSView {
    private static let columns = 8, iconHeight: CGFloat = 26, colorHeight: CGFloat = 30
    var onIcon: ((String) -> Void)?
    var onColor: ((Int) -> Void)?
    private var icon: String, color: Int
    private var hovered: Int?

    init(width: CGFloat, icon: String, color: Int) {
        self.icon = icon; self.color = color
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: Self.height))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    static var height: CGFloat { colorHeight + iconHeight * CGFloat((ShortcutIcon.choices.count + columns - 1) / columns) }
    override var isFlipped: Bool { true }

    /// 0 起是颜色，100 起是图标。
    private func rect(_ index: Int) -> CGRect {
        if index < 100 {
            let pitch = bounds.width / CGFloat(DockWidgetTile.lamps.count)
            return CGRect(x: pitch * CGFloat(index), y: 0, width: pitch, height: Self.colorHeight)
        }
        let cell = bounds.width / CGFloat(Self.columns), position = index - 100
        return CGRect(x: cell * CGFloat(position % Self.columns), y: Self.colorHeight + Self.iconHeight * CGFloat(position / Self.columns), width: cell, height: Self.iconHeight)
    }
    private var all: [Int] { Array(DockWidgetTile.lamps.indices) + ShortcutIcon.choices.indices.map { $0 + 100 } }
    private func hit(_ event: NSEvent) -> Int? { let point = convert(event.locationInWindow, from: nil); return all.first { rect($0).contains(point) } }

    override func mouseMoved(with event: NSEvent) { let index = hit(event); if index != hovered { hovered = index; needsDisplay = true } }
    override func mouseExited(with event: NSEvent) { if hovered != nil { hovered = nil; needsDisplay = true } }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard let index = hit(event) else { return }
        choose(index)
    }
    private func choose(_ index: Int) {
        if index < 100 { color = index; onColor?(index) } else { icon = ShortcutIcon.choices[index - 100]; onIcon?(icon) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        for (index, lamp) in DockWidgetTile.lamps.enumerated() {
            let box = rect(index), side: CGFloat = index == color ? 20 : hovered == index ? 16 : 13
            lamp.deep.setFill()
            NSBezierPath(ovalIn: CGRect(x: box.midX - side / 2, y: box.midY - side / 2 - 2, width: side, height: side)).fill()
        }
        for (index, name) in ShortcutIcon.choices.enumerated() {
            let box = rect(index + 100), chosen = name == icon
            if chosen || hovered == index + 100 {
                (chosen ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.12)).setFill()
                NSBezierPath(roundedRect: CGRect(x: box.midX - 12, y: box.midY - 12, width: 24, height: 24), xRadius: 7, yRadius: 7).fill()
            }
            DockWidgetDrawing.symbol(name, pointSize: 12.5, color: chosen ? .white : .labelColor, center: CGPoint(x: box.midX, y: box.midY))
        }
    }

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? {
        all.map { index in
            let element = LookElement()
            element.setAccessibilityRole(.button); element.setAccessibilityParent(self)
            element.setAccessibilityLabel(index < 100 ? DockWidgetTile.lamps[index].name + "色" : NSImage(systemSymbolName: ShortcutIcon.choices[index - 100], accessibilityDescription: nil)?.accessibilityDescription ?? "图标 \(index - 99)")
            element.setAccessibilitySelected(index < 100 ? index == color : ShortcutIcon.choices[index - 100] == icon)
            let box = rect(index)
            element.setAccessibilityFrameInParentSpace(CGRect(x: box.minX, y: bounds.height - box.maxY, width: box.width, height: box.height))
            element.press = { [weak self] in self?.choose(index) }
            return element
        }
    }
    private final class LookElement: NSAccessibilityElement {
        var press: (@MainActor () -> Void)?
        override func accessibilityPerformPress() -> Bool { let action = press; MainActor.assumeIsolated { action?() }; return true }
    }
}

/// 按钮的选择列表：点一行即设为该按钮；已经设过的可以清除。
@MainActor
final class ShortcutPickerView: NSView {
    private static let rowHeight: CGFloat = 24
    private static let maxRows = 10
    private static let titleHeight: CGFloat = 20
    var onPick: ((String) -> Void)?
    var onClear: (() -> Void)?
    private var clear: GlassOptionButton?
    private let width: CGFloat
    private var names: [String]
    private var loading: Bool
    private let scroll = NSScrollView()
    private let list = ShortcutListView()

    private let look: ShortcutLookView?
    private var top: CGFloat { look == nil ? 0 : ShortcutLookView.height + 8 }

    init(width: CGFloat, names: [String], loading: Bool, current: String?, look: ShortcutLookView? = nil) {
        self.look = look
        self.width = width; self.names = names; self.loading = loading
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 100))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        addSubview(scroll)
        if let look { addSubview(look) }
        list.names = names; list.current = current
        if current != nil {
            let button = GlassOptionButton.make("清除", target: self, action: #selector(clearChosen))
            addSubview(button); clear = button
        }
        list.onPick = { [weak self] name in self?.onPick?(name) }
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    override var isFlipped: Bool { true }
    @objc private func clearChosen() { onClear?() }

    func update(names: [String], loading: Bool) {
        self.names = names; self.loading = loading
        list.names = names
        needsLayout = true; needsDisplay = true
    }

    private var listHeight: CGFloat { names.isEmpty ? 0 : Self.rowHeight * CGFloat(min(names.count, Self.maxRows)) }

    override var fittingSize: NSSize { NSSize(width: width, height: top + Self.titleHeight + (names.isEmpty ? 24 : 4 + listHeight)) }

    override func layout() {
        super.layout()
        if let clear { clear.frame = CGRect(x: bounds.width - clear.fittingWidth, y: top, width: clear.fittingWidth, height: Self.titleHeight) }
        look?.frame = CGRect(x: 0, y: 0, width: bounds.width, height: ShortcutLookView.height)
        scroll.isHidden = names.isEmpty
        scroll.frame = CGRect(x: -6, y: top + Self.titleHeight + 4, width: bounds.width + 12, height: max(0, bounds.height - top - Self.titleHeight - 4))
        list.frame = CGRect(x: 0, y: 0, width: scroll.contentSize.width,
                            height: max(scroll.contentSize.height, Self.rowHeight * CGFloat(names.count)))
    }

    override func draw(_ dirtyRect: NSRect) {
        ((look == nil ? "选择快捷指令" : "换一个快捷指令") as NSString).draw(at: CGPoint(x: 0, y: top + 2), withAttributes: GlassInk.attributes(.systemFont(ofSize: 11), GlassInk.secondary))
        guard names.isEmpty else { return }
        let text = loading ? "正在读取…" : "没有找到快捷指令"
        (text as NSString).draw(at: CGPoint(x: 0, y: top + Self.titleHeight + 3), withAttributes: GlassInk.attributes(.systemFont(ofSize: 13), GlassInk.secondary))
    }
}

@MainActor
private final class ShortcutListView: NSView {
    var names: [String] = [] { didSet { hovered = nil; needsDisplay = true } }
    /// 按钮现在用的那一个，行尾打勾。
    var current: String? { didSet { needsDisplay = true } }
    var onPick: ((String) -> Void)?
    private let rowHeight: CGFloat = 24
    private var hovered: Int?

    override var isFlipped: Bool { true }

    private func row(at point: CGPoint) -> Int? {
        let index = Int(point.y / rowHeight)
        return point.y >= 0 && names.indices.contains(index) ? index : nil
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) {
        let index = row(at: convert(event.locationInWindow, from: nil))
        if index != hovered { hovered = index; needsDisplay = true }
    }
    override func mouseExited(with event: NSEvent) { if hovered != nil { hovered = nil; needsDisplay = true } }
    override func mouseUp(with event: NSEvent) {
        guard let index = row(at: convert(event.locationInWindow, from: nil)) else { return }
        onPick?(names[index])
    }
    override func draw(_ dirtyRect: NSRect) {
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
        for (index, name) in names.enumerated() {
            let rowRect = CGRect(x: 0, y: CGFloat(index) * rowHeight, width: bounds.width, height: rowHeight)
            guard rowRect.intersects(dirtyRect) else { continue }
            if hovered == index { GlassInk.selectRow(rowRect) }
            let marked = name == current
            if marked {
                ("✓" as NSString).draw(at: CGPoint(x: bounds.width - 19, y: rowRect.minY + 3.5), withAttributes: GlassInk.attributes(.systemFont(ofSize: 12, weight: .semibold), onAccent: hovered == index))
            }
            (name as NSString).draw(with: CGRect(x: 6, y: rowRect.minY + 3.5, width: bounds.width - (marked ? 30 : 12), height: 17),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: GlassInk.attributes(.systemFont(ofSize: 13), onAccent: hovered == index, style: style))
        }
    }
}
