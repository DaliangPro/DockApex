import AppKit

/// 日期倒计时：离重要的日子还有几天。中号左边图标、事情和日期，右边大数字；小号图标在上、天数在下。
/// 栏上默认看最近的一个，也可以定住某一个；日子几个小组件共用一份，过了的不再列出。
@MainActor
final class DayWidget: DockWidget {
    var module: ShelfModule { didSet { if module.display != oldValue.display { drawn = face } } }
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    /// 日子变了，由应用控制器存盘，再交给每个日期倒计时。
    var onDaysChange: (([CountdownDay], String) -> Void)?

    var days: [CountdownDay] = [] { didSet { if days != oldValue { changed() } } }
    /// 检查程序和拍图换成固定的时刻。
    var now: () -> Date = { Date() }
    private var observers: [NSObjectProtocol] = []
    private weak var panelView: DayPanelView?
    private var drawn: Face?
    /// 右键选了“添加日子”：展开时直接进填写的那一页。
    private var startsAdding = false

    init(module: ShelfModule) {
        self.module = module
        // 过了零点、改了时间或时区、睡醒以后重新数。
        for (center, name) in [(NotificationCenter.default, Notification.Name.NSCalendarDayChanged), (NotificationCenter.default, .NSSystemClockDidChange),
                               (NotificationCenter.default, .NSSystemTimeZoneDidChange), (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { NSTimeZone.resetSystemTimeZone(); self?.changed() } })
        }
    }
    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer); NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
    func changed() {
        if drawn != face { drawn = face; onContentChange?() }
        panelView?.reload()
    }

    var upcoming: [CountdownDay] { CountdownDay.upcoming(days, at: now()) }
    var shown: CountdownDay? { CountdownDay.shown(days, pinned: module.display, at: now()) }

    /// 存一个；过了的顺手清掉。
    func save(_ day: CountdownDay) {
        var next = upcoming
        if let index = next.firstIndex(where: { $0.id == day.id }) { next[index] = day }
        else { guard next.count < CountdownDay.limit else { return }; next.append(day) }
        onDaysChange?(next, "日期倒计时已保存“\(day.name)”。")
    }
    func remove(_ day: CountdownDay) { onDaysChange?(upcoming.filter { $0.id != day.id }, "日期倒计时去掉了“\(day.name)”。") }
    /// nil 为最近的一个。
    func pin(_ day: CountdownDay?) {
        guard module.display != day?.id.uuidString else { return }
        var changed = module; changed.display = day?.id.uuidString
        onModuleChange?(changed, "日期倒计时改为显示\(day.map { "“\($0.name)”" } ?? "最近的一个")。")
    }

    // MARK: DockWidget

    var summary: String {
        guard let day = shown, let left = day.daysLeft(at: now()) else { return "日期倒计时" }
        return left == 0 ? "\(day.name)：今天" : "\(day.name)：还有 \(left) 天"
    }
    func activate(unit: CGPoint?, span: Int) -> Bool { true }
    var panelWidth: CGFloat? { 300 }
    func makePanelContent(width: CGFloat) -> NSView? {
        let view = DayPanelView(width: width)
        view.widget = self
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        // 一个都没有时直接填第一个。
        if startsAdding || upcoming.isEmpty { view.edit(nil) }
        startsAdding = false
        panelView = view
        return view
    }
    func menuItems() -> [NSMenuItem] {
        let list = upcoming
        var items: [NSMenuItem] = []
        if list.count < CountdownDay.limit { items.append(ShelfMenuItem("添加日子") { [weak self] in self?.startsAdding = true; self?.onOpenRequest?() }) }
        guard list.count > 1 else { return items }
        if !items.isEmpty { items.append(.separator()) }
        let pinned = list.first { $0.id.uuidString == module.display }
        for day in [nil] + list.map(Optional.some) {
            let item = ShelfMenuItem(day?.name ?? "最近的一个") { [weak self] in self?.pin(day) }
            item.state = pinned?.id == day?.id ? .on : .off
            items.append(item)
        }
        return items
    }

    // MARK: 样子

    struct Face: Equatable {
        var icon: CountdownDay.Icon, name: String, date: String, days: Int
        static let sample = Face(icon: .travel, name: "旅行", date: "01/04", days: 12)
    }
    var face: Face? {
        guard let day = shown, let left = day.daysLeft(at: now()) else { return nil }
        return Face(icon: day.icon, name: day.name, date: day.dateText(at: now(), full: false), days: left)
    }

    /// 图标的颜色；栏上整块铺它，上浅下深。
    static func tint(_ icon: CountdownDay.Icon) -> UInt32 {
        switch icon {
        case .travel: 0x8B5CF6
        case .birthday: 0xEC4D8D
        case .show: 0xF59516
        case .love: 0xF2453D
        case .exam: 0x3186F6
        case .work: 0x9A7653
        case .home: 0x14A8A0
        case .goal: 0x2FB457
        }
    }
    static func fill(_ icon: CountdownDay.Icon, dark: Bool) -> [NSColor] {
        let base = DockWidgetTile.rgb(tint(icon))
        func mix(_ other: NSColor, _ part: CGFloat) -> NSColor { base.blended(withFraction: part, of: other) ?? base }
        return dark ? [mix(.black, 0.1), mix(.black, 0.38)] : [mix(.white, 0.24), mix(.black, 0.12)]
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) { Self.draw(face, in: rect, span: span) }

    static func draw(_ face: Face?, in rect: CGRect, span: Int) {
        typealias Tile = DockWidgetTile
        Tile.flat(in: rect, fill: fill(face?.icon ?? .travel, dark: DockWidgetDrawing.isDark)) { context, box, _ in
            let small = span == 1, edge = box.minX + 3.9, right = box.maxX - 3.9
            guard let face else {
                // 还没有日子：点一下就能加。
                Tile.glyph(context, "calendar.badge.plus", small ? 10.4 : 12, small ? CGPoint(x: box.midX, y: 23.6) : CGPoint(x: box.minX + 13.6, y: box.midY), .white)
                if small { Tile.text(context, "添加", 6.8, .bold, .white, x: box.midX, y: 8, anchor: 0.5) }
                else { Tile.text(context, "添加日子", 7.8, .bold, .white, x: box.minX + 24.4, y: box.midY - 2.8, limit: box.width - 28) }
                return
            }
            let isToday = face.days == 0, count = isToday ? "今天" : "\(face.days)"
            if small {
                Tile.glyph(context, face.icon.symbol, 9.6, CGPoint(x: box.midX, y: 25.2), .white)
                if isToday { Tile.text(context, count, 9.6, .bold, .white, x: box.midX, y: 7.9, anchor: 0.5); return }
                // 数字带小“天”，同一条基线，整体居中；位数多时缩一点。
                let size: CGFloat = face.days > 999 ? 8 : face.days > 99 ? 10 : 13, unit = size * 0.45
                let wide = Tile.width(count, size, .bold, digits: true), left = box.midX - (wide + 1 + Tile.width("天", unit, .bold)) / 2
                Tile.text(context, count, size, .bold, .white, x: left, y: 7.6, digits: true)
                Tile.text(context, "天", unit, .bold, .white, x: left + wide + 1, y: 7.6)
                return
            }
            let size: CGFloat = isToday ? 14 : face.days > 999 ? 13 : face.days > 99 ? 16 : 17.6, unit = isToday ? 0 : Tile.width("天", 7, .bold) + 1.2, wide = Tile.width(count, size, .bold, digits: true)
            Tile.text(context, count, size, .bold, .white, x: right - unit, y: 8.4, anchor: 1, digits: true)
            if !isToday { Tile.text(context, "天", 7, .bold, .white, x: right, y: 8.4, anchor: 1) }
            Tile.glyph(context, face.icon.symbol, 11, CGPoint(x: edge + 5.8, y: 24.4), .white)
            // 日期在右上角；名字在左下，放不下就缩小、再用省略号。
            Tile.text(context, face.name, 5.4, .semibold, .white, x: edge, y: 8.4, limit: right - unit - wide - 1.6 - edge)
            Tile.text(context, face.date, 5.2, .semibold, NSColor(white: 1, alpha: 0.85), x: right, y: 25.4, anchor: 1, digits: true)
        }
    }
}

@MainActor
final class DayPanelView: WidgetPanelView {
    weak var widget: DayWidget?
    private(set) var editor: DayEditor?

    /// nil 为新加一个。
    func edit(_ day: CountdownDay?) {
        guard editor == nil, let widget else { return }
        editor = DayEditor(day, now: widget.now(), in: self,
                           onSave: { [weak self] day in self?.close(); self?.widget?.save(day) },
                           onRemove: { [weak self] day in self?.close(); self?.widget?.remove(day) },
                           onCancel: { [weak self] in self?.close() })
        reload()
    }
    private func close() { editor?.close(); editor = nil; reload() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.editor?.focus() } }
    }
    override func scrollWheel(with event: NSEvent) { if let editor { editor.scroll(event) } else { super.scrollWheel(with: event) } }

    override func compose() -> CGFloat {
        guard let widget else { return 40 }
        if let editor { return editor.compose() }
        // 栏上显示的那个放在最上面，样子也一样；其余的一行一个。
        let now = widget.now(), shown = widget.shown, others = widget.upcoming.filter { $0.id != shown?.id }
        func note(_ day: CountdownDay) -> String { day.dateText(at: now, full: true) + (day.yearly ? "，每年" : "") }
        func value(_ left: Int) -> String { left == 0 ? "今天" : "\(left) 天" }
        var y: CGFloat = 0
        if let shown, let left = shown.daysLeft(at: now) {
            let big = CGRect(x: 0, y: 0, width: width, height: 100)
            let hot = zone("day-\(shown.id)", big, shown.name, value: value(left) + "，" + note(shown), press: { [weak self] in self?.edit(shown) })
            slab(big, fill: DayWidget.fill(shown.icon, dark: painting && DockWidgetDrawing.isDark))
            if hot { fill(big, radius: 14, NSColor(white: 0, alpha: 0.12)) }
            symbol(shown.icon.symbol, 25, .white, at: CGPoint(x: 31, y: 29))
            text(note(shown), 12, .semibold, NSColor(white: 1, alpha: 0.88), x: width - 14, middle: 22, anchor: 1, digits: true, plain: true)
            let unit = left == 0 ? 0 : text("天", 20, .bold, .white, x: width - 14, middle: 72, anchor: 1, plain: true) + 5
            let used = text(left == 0 ? "今天" : "\(left)", left == 0 ? 34 : 44, .bold, .white, x: width - 14 - unit, middle: 66, anchor: 1, digits: true, plain: true)
            text(shown.name, 17, .bold, .white, x: 15, middle: 76, limit: width - 14 - unit - used - 10 - 15, plain: true)
            y = big.maxY
        } else {
            text("添加重要的日子", 13, .regular, GlassInk.secondary, x: width / 2, middle: 12, anchor: 0.5)
            y = 24
        }
        for (index, day) in others.enumerated() {
            guard let left = day.daysLeft(at: now) else { continue }
            y += index == 0 ? Self.blockGap : Self.rowGap
            let row = CGRect(x: 0, y: y, width: width, height: 50), color = DockWidgetTile.rgb(DayWidget.tint(day.icon))
            let hot = zone("day-\(day.id)", row, day.name, value: value(left) + "，" + note(day), press: { [weak self] in self?.edit(day) })
            card(row, hovered: hot)
            fill(CGRect(x: 12, y: row.midY - 15, width: 30, height: 30), radius: 15, hot ? NSColor(white: 1, alpha: 0.24) : color)
            symbol(day.icon.symbol, 13, .white, at: CGPoint(x: 27, y: row.midY))
            let used = text(value(left), 17, .semibold, hot ? .white : .labelColor, x: width - 13, middle: row.midY, anchor: 1, digits: true, plain: hot), limit = width - 13 - used - 10 - 54
            text(day.name, 13, .semibold, hot ? .white : .labelColor, x: 54, middle: row.midY - 8.5, limit: limit, plain: hot)
            text(note(day), 11, .regular, hot ? .white : GlassInk.secondary, x: 54, middle: row.midY + 8.5, limit: limit, digits: true, plain: hot)
            y = row.maxY
        }
        guard widget.upcoming.count < CountdownDay.limit else { return y }
        let add = CGRect(x: 0, y: y + (others.isEmpty ? Self.blockGap : Self.rowGap), width: width, height: 32)
        let hot = zone("add", add, "添加日子", press: { [weak self] in self?.edit(nil); self?.editor?.focus() })
        fill(add, radius: 12, hot ? .controlAccentColor : .labelColor.withAlphaComponent(0.09))
        symbol("plus", 13, hot ? .white : .labelColor, at: CGPoint(x: add.midX, y: add.midY))
        return add.maxY
    }
}

/// 面板里填一个日子：名字、图标、日期、要不要每年重复。
@MainActor
final class DayEditor: NSObject, NSTextFieldDelegate {
    private(set) var draft: CountdownDay
    private let isNew: Bool, now: Date, field = NSTextField(), calendar = CountdownDay.calendar
    private weak var view: WidgetPanelView?
    private let onSave: (CountdownDay) -> Void, onRemove: (CountdownDay) -> Void, onCancel: () -> Void
    /// 翻到的那个月。
    private(set) var page: (year: Int, month: Int)
    /// 新加的要先点一天，不然会不知不觉存成今天。
    private var hasDate: Bool
    /// 自己点过“每年”以后，换图标不再替用户改。
    private var choseYearly: Bool
    private var scrolled: CGFloat = 0

    init(_ day: CountdownDay?, now: Date, in view: WidgetPanelView, onSave: @escaping (CountdownDay) -> Void, onRemove: @escaping (CountdownDay) -> Void, onCancel: @escaping () -> Void) {
        let start = day?.next(at: now) ?? now, parts = CountdownDay.calendar.dateComponents([.year, .month, .day], from: start)
        page = (parts.year ?? 2027, parts.month ?? 1)
        draft = day ?? CountdownDay(name: "", year: page.year, month: page.month, day: parts.day ?? 1, iconName: CountdownDay.Icon.travel.rawValue)
        isNew = day == nil; choseYearly = day != nil; hasDate = day != nil
        self.now = now; self.view = view; self.onSave = onSave; self.onRemove = onRemove; self.onCancel = onCancel
        super.init()
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 13); field.stringValue = draft.name; field.placeholderString = draft.icon.title
        field.cell?.usesSingleLineMode = true; field.cell?.isScrollable = true
        field.setAccessibilityLabel("名字")
        field.delegate = self; field.target = self; field.action = #selector(save)
        view.addSubview(field)
    }
    func focus() { field.window?.makeKey(); field.window?.makeFirstResponder(field) }
    func close() {
        if field.currentEditor() != nil { field.window?.makeFirstResponder(nil) }
        field.removeFromSuperview()
    }
    func setName(_ name: String) { field.stringValue = name }
    @objc func save() {
        guard hasDate, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
        let name = String(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(20))
        draft.name = name.isEmpty ? draft.icon.title : name
        onSave(draft)
    }

    private func choose(_ icon: CountdownDay.Icon) {
        draft.icon = icon; field.placeholderString = icon.title
        if !choseYearly { draft.yearly = icon.isYearly }
        view?.reload()
    }
    private func toggleYearly() {
        choseYearly = true
        // 存的可能是往年的日期，不再重复就要换成下一次那天，否则当成已经过了。
        if draft.yearly, let next = draft.next(at: now, calendar) {
            let parts = calendar.dateComponents([.year, .month, .day], from: next)
            draft.year = parts.year ?? draft.year; draft.month = parts.month ?? draft.month; draft.day = parts.day ?? draft.day
        }
        draft.yearly.toggle()
        view?.reload()
    }
    private var today: (year: Int, month: Int, day: Int) {
        let parts = calendar.dateComponents([.year, .month, .day], from: now)
        return (parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
    func turn(_ step: Int) {
        let index = max(today.year * 12 + today.month - 1, page.year * 12 + page.month - 1 + step)
        page = (index / 12, index % 12 + 1)
        view?.reload()
    }
    func scroll(_ event: NSEvent) {
        if event.phase == .began { scrolled = 0 }
        // 触控板划一段翻一个月，滚轮一格翻一个月；松手后的惯性不算。
        guard event.momentumPhase == [] else { return }
        scrolled += event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 40)
        if abs(scrolled) >= 40 { turn(scrolled > 0 ? -1 : 1); scrolled = 0 }
    }

    func compose() -> CGFloat {
        guard let view else { return 0 }
        let width = view.width, tint = DockWidgetTile.rgb(DayWidget.tint(draft.icon))
        view.roundButton("back", "chevron.left", label: "返回", CGRect(x: 0, y: 0, width: 24, height: 24)) { [weak self] in self?.onCancel() }
        view.text(isNew ? "添加日子" : "修改日子", 13, .semibold, x: 32, middle: 12)
        if !isNew { view.roundButton("remove", "trash", label: "删除", CGRect(x: width - 24, y: 0, width: 24, height: 24)) { [weak self] in if let self { self.onRemove(self.draft) } } }

        let box = CGRect(x: 0, y: 32, width: width, height: 30)
        view.fill(box, radius: 10, .labelColor.withAlphaComponent(0.08))
        if !view.painting { field.frame = CGRect(x: 9, y: box.minY + 7, width: width - 18, height: 17) }
        var y = box.maxY + WidgetPanelView.blockGap
        let icons = CountdownDay.Icon.allCases, side: CGFloat = 28, step = (width - side) / CGFloat(icons.count - 1)
        for (index, icon) in icons.enumerated() {
            let rect = CGRect(x: CGFloat(index) * step, y: y, width: side, height: side), on = draft.icon == icon, color = DockWidgetTile.rgb(DayWidget.tint(icon))
            let hot = view.zone("icon-\(icon.rawValue)", rect, icon.title, isOn: on, press: { [weak self] in self?.choose(icon) })
            view.fill(rect, radius: side / 2, on ? color : .labelColor.withAlphaComponent(hot ? 0.16 : 0.08))
            view.symbol(icon.symbol, 12, on ? .white : color, at: CGPoint(x: rect.midX, y: rect.midY))
        }
        y += side + WidgetPanelView.blockGap

        // 日历：过了的日子选不了，滚动或点箭头翻月。
        let height: CGFloat = 24, cell = (width - 16) / 7, first = Calendar.current.firstWeekday, month = CGRect(x: 0, y: y, width: width, height: 34 + 18 + height * 6 + 8)
        view.card(month)
        view.text("\(page.year)年\(page.month)月", 13, .semibold, x: 11, middle: y + 18, digits: true)
        let now = today, start = now.year * 12 + now.month, index = page.year * 12 + page.month
        if index > start { view.roundButton("previous", "chevron.left", label: "上个月", CGRect(x: width - 60, y: y + 7, width: 22, height: 22)) { [weak self] in self?.turn(-1) } }
        view.roundButton("next", "chevron.right", label: "下个月", CGRect(x: width - 32, y: y + 7, width: 22, height: 22)) { [weak self] in self?.turn(1) }
        for column in 0..<7 {
            view.text(["日", "一", "二", "三", "四", "五", "六"][(first - 1 + column) % 7], 10, .regular, GlassInk.secondary, x: 8 + (CGFloat(column) + 0.5) * cell, middle: y + 43, anchor: 0.5)
        }
        let grid = CountdownDay.grid(year: page.year, month: page.month, firstWeekday: first, calendar), chosen = calendar.dateComponents([.year, .month, .day], from: draft.next(at: self.now, calendar) ?? self.now)
        for day in 1...grid.count {
            let place = grid.lead + day - 1, center = CGPoint(x: 8 + (CGFloat(place % 7) + 0.5) * cell, y: y + 52 + (CGFloat(place / 7) + 0.5) * height)
            let past = index == start && day < now.day, on = hasDate && chosen.year == page.year && chosen.month == page.month && chosen.day == day, isToday = index == start && day == now.day
            let rect = CGRect(x: center.x - 11.5, y: center.y - 11.5, width: 23, height: 23), year = page.year, month = page.month
            if past { view.text("\(day)", 12, .regular, .tertiaryLabelColor, x: center.x, middle: center.y, anchor: 0.5, digits: true); continue }
            let hot = view.zone("date-\(day)", rect, "\(month)月\(day)日", isOn: on, press: { [weak self] in
                self?.draft.year = year; self?.draft.month = month; self?.draft.day = day; self?.hasDate = true; self?.view?.reload()
            })
            if on { view.fill(rect, radius: 11.5, tint) } else if hot { view.fill(rect, radius: 11.5, .labelColor.withAlphaComponent(0.12)) }
            view.text("\(day)", 12, on || isToday ? .semibold : .regular, on ? .white : isToday ? .controlAccentColor : .labelColor, x: center.x, middle: center.y, anchor: 0.5, digits: true, plain: on)
        }
        y = month.maxY + WidgetPanelView.rowGap

        let row = CGRect(x: 0, y: y, width: width, height: 36), track = CGRect(x: width - 47, y: row.midY - 10, width: 36, height: 20), yearly = draft.yearly
        view.zone("yearly", row, "每年重复", isOn: yearly, press: { [weak self] in self?.toggleYearly() })
        view.card(row)
        view.text("每年重复", 12, x: 11, middle: row.midY)
        view.fill(track, radius: 10, yearly ? .controlAccentColor : .labelColor.withAlphaComponent(0.18))
        view.fill(CGRect(x: yearly ? track.maxX - 18 : track.minX + 2, y: track.minY + 2, width: 16, height: 16), radius: 8, .white)
        y = row.maxY + WidgetPanelView.blockGap
        let done = CGRect(x: 0, y: y, width: width, height: 34)
        if hasDate { view.button("save", isNew ? "添加" : "完成", done, prominent: true, size: 13) { [weak self] in self?.save() } } else {
            view.fill(done, radius: 12, .labelColor.withAlphaComponent(0.09))
            view.text("添加", 13, .semibold, .tertiaryLabelColor, x: done.midX, middle: done.midY, anchor: 0.5)
        }
        return y + 34
    }
}
