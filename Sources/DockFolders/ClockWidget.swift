import AppKit

/// 时钟：小号是钟面，中号是时间和日期；单击展开，看其他城市几点。排第一的城市显示在栏上，不是本机的写出城市名。12 还是 24 小时制跟系统设置走。
@MainActor
final class ClockWidget: DockWidget {
    var module: ShelfModule { didSet { if module.places != oldValue.places { panelView?.reload() } } }
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    static let maxPlaces = 6

    /// 检查程序和拍图换成固定的时刻。
    var now: () -> Date = { Date() }
    private var timer: Timer?, observers: [NSObjectProtocol] = []
    private weak var panelView: ClockPanelView?

    init(module: ShelfModule) {
        self.module = module
        schedule()
        // 改了时区、手动调了时间、睡醒以后马上对准。
        for (center, name) in [(NotificationCenter.default, Notification.Name.NSSystemClockDidChange), (NotificationCenter.default, .NSSystemTimeZoneDidChange),
                               (NotificationCenter.default, NSLocale.currentLocaleDidChangeNotification), (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } })
        }
    }
    isolated deinit {
        timer?.invalidate()
        for observer in observers { NotificationCenter.default.removeObserver(observer); NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    private func tick() {
        NSTimeZone.resetSystemTimeZone()
        onContentChange?(); panelView?.reload()
        schedule()
    }
    /// 每次都按下一个整分重新定时，不会越走越偏。
    private func schedule() {
        timer?.invalidate()
        let next = (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 60.02
        let timer = Timer(fire: Date(timeIntervalSince1970: next), interval: 0, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    static func usesTwelveHours(_ locale: Locale = .current) -> Bool { DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: locale)?.contains("a") == true }
    /// “16:54”；12 小时制写“4:54”，half 为真时前面加上午、下午。
    static func time(_ date: Date, zone: TimeZone = .current, twelve: Bool = usesTwelveHours(), half: Bool = false) -> String {
        let format = DateFormatter(); format.locale = Locale(identifier: "zh_CN"); format.timeZone = zone
        format.dateFormat = !twelve ? "HH:mm" : half ? "ah:mm" : "h:mm"
        return format.string(from: date)
    }
    static func day(_ date: Date, zone: TimeZone = .current, full: Bool) -> String {
        let format = DateFormatter(); format.locale = Locale(identifier: "zh_CN"); format.timeZone = zone; format.dateFormat = full ? "M月d日，EEEE" : "M月d日 EEE"
        return format.string(from: date)
    }

    /// 列出的一个地方；name 是城市名，本机的按时区取。
    struct Spot: Equatable { var place: ShelfPlace, name: String, zone: TimeZone; var isHome: Bool { place.timeZone == nil } }
    var spots: [Spot] {
        module.clockPlaces.compactMap { place in
            guard let id = place.timeZone else { return Spot(place: place, name: PlaceDirectory.cityName(.current), zone: .current) }
            return TimeZone(identifier: id).map { Spot(place: place, name: place.name, zone: $0) }
        }
    }
    /// 栏上显示的那个。
    var shown: Spot { spots.first ?? Spot(place: .here, name: PlaceDirectory.cityName(.current), zone: .current) }

    var summary: String { let shown = shown; return (shown.isHome ? "" : shown.name + " ") + Self.day(now(), zone: shown.zone, full: true) + " " + Self.time(now(), zone: shown.zone, half: true) }
    func activate(unit: CGPoint?, span: Int) -> Bool { true }
    var panelWidth: CGFloat? { 300 }
    func makePanelContent(width: CGFloat) -> NSView? {
        let view = ClockPanelView(width: width)
        view.widget = self
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        panelView = view
        return view
    }
    func menuItems() -> [NSMenuItem] {
        let settings = ShelfMenuItem("日期与时间设置") { if let url = URL(string: "x-apple.systempreferences:com.apple.Date-Time-Settings.extension") { NSWorkspace.shared.open(url) } }
        let spots = spots
        guard spots.count > 1 else { return [settings] }
        return [settings, .separator()] + spots.enumerated().map { index, spot in
            let item = ShelfMenuItem(spot.name) { [weak self] in self?.move(from: index, to: 0) }
            item.state = index == 0 ? .on : .off
            return item
        }
    }

    func add(_ place: ShelfPlace) {
        var places = module.places ?? []
        guard canAdd, !places.contains(where: { $0.name == place.name }) else { return }
        places.append(place)
        var changed = module; changed.places = places
        onModuleChange?(changed, "时钟加上了\(place.name)。")
    }
    func remove(_ place: ShelfPlace) {
        var changed = module
        changed.places = module.places?.filter { $0 != place }
        if changed.places?.allSatisfy({ $0.timeZone == nil }) == true { changed.places = nil }
        onModuleChange?(changed, "时钟去掉了\(place.name)。")
    }

    /// 拖动或右键选了一个：排第一的显示在栏上。
    func move(from: Int, to: Int) {
        var changed = module; changed.movePlace(from: from, to: to)
        if changed != module { onModuleChange?(changed, "时钟的城市已重新排序。") }
    }
    /// 本机不算在内。
    var canAdd: Bool { (module.places ?? []).count { $0.timeZone != nil } < Self.maxPlaces }

    func draw(in rect: CGRect, span: Int, base: CGFloat) { let shown = shown; Self.draw(now(), in: rect, span: span, zone: shown.zone, city: shown.isHome ? nil : shown.name) }
    /// 设置里卡片上的样例：12 月 23 日 16:54。
    static var sampleDate: Date { Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 16, minute: 54)) ?? Date() }

    private static func width(_ text: String, _ size: CGFloat) -> CGFloat { (text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: .semibold)]).width.rounded(.up) }
    static func draw(_ date: Date, in rect: CGRect, span: Int, zone: TimeZone = .current, city: String? = nil, twelve: Bool = usesTwelveHours()) {
        typealias Tile = DockWidgetTile
        Tile.shell(in: rect) { context, box, dark in
            guard span > 1 else {
                let turn = WidgetClockText.dial(zone: zone, at: date)
                Tile.dial(context, center: CGPoint(x: box.midX, y: box.midY + (city == nil ? 0 : 4)), radius: city == nil ? 12.4 : 8.8, hour: turn.hour, minute: turn.minute,
                          ink: Tile.rgb(dark ? 0xF2F4F8 : 0x1B2330), plate: Tile.rgb(dark ? 0x4B4E55 : 0xE9EBEF))
                // 名字长的缩小一点，尽量写全。
                if let city { Tile.text(context, city, max(4, min(5.4, 5.4 * (box.width - 4) / width(city, 5.4))), .semibold, Tile.rgb(dark ? 0xF5F6FA : 0x18212E).withAlphaComponent(0.85), x: box.midX, y: box.minY + 2, anchor: 0.5, limit: box.width - 4) }
                return
            }
            let ink = Tile.rgb(dark ? 0xF5F6FA : 0x18212E)
            Tile.text(context, time(date, zone: zone, twelve: twelve), 14.5, .bold, ink, x: box.midX, y: box.midY - 1.6, anchor: 0.5, digits: true)
            // 名字长、写不下时省掉星期。
            let whole = day(date, zone: zone, full: false), named = city.map { $0 + " " + whole } ?? whole, room = box.width - 6
            let line = city != nil && width(named, 5.8) > room ? named.split(separator: " ").dropLast().joined(separator: " ") : named
            Tile.text(context, line, max(4.6, min(5.8, 5.8 * room / width(line, 5.8))), .semibold, ink.withAlphaComponent(0.66), x: box.midX, y: box.minY + 3.4, anchor: 0.5, limit: box.width - 6)
        }
    }
}

@MainActor
final class ClockPanelView: WidgetPanelView {
    weak var widget: ClockWidget?
    private(set) var picker: PlacePicker?

    func pick() {
        guard picker == nil else { return }
        picker = PlacePicker(title: "加一个城市", in: self, delay: 0, search: { PlaceDirectory.clockPlaces($0) },
                             onPick: { [weak self] place in self?.closePicker(); self?.widget?.add(place) }, onCancel: { [weak self] in self?.closePicker() })
        reload(); picker?.focus()
    }
    private func closePicker() { picker?.close(); picker = nil; reload() }

    private func dial(_ center: CGPoint, _ radius: CGFloat, _ zone: TimeZone, _ now: Date, fine: Bool) {
        guard painting, let context = NSGraphicsContext.current?.cgContext else { return }
        let turn = WidgetClockText.dial(zone: zone, at: now)
        DockWidgetTile.dial(context, center: center, radius: radius, hour: turn.hour, minute: turn.minute, ink: .labelColor, plate: .labelColor.withAlphaComponent(0.08), fine: fine, flipped: true)
    }

    override func compose() -> CGFloat {
        guard let widget else { return 40 }
        if let picker { return picker.compose() }
        let now = widget.now(), home = TimeZone.current, spots = arranged(widget.spots)
        guard let shown = spots.first else { return 40 }
        dial(CGPoint(x: width / 2, y: 58), 56, shown.zone, now, fine: true)
        text(ClockWidget.time(now, zone: shown.zone, half: true), 34, .semibold, x: width / 2, middle: 142, anchor: 0.5, digits: true)
        text((shown.isHome ? "" : shown.name + "，") + ClockWidget.day(now, zone: shown.zone, full: true), 12, .regular, GlassInk.secondary, x: width / 2, middle: 170, anchor: 0.5)
        var y: CGFloat = 190
        text("城市", 13, .semibold, x: 0, middle: y + 12)
        if widget.canAdd { roundButton("add", "plus", label: "加一个城市", CGRect(x: width - 24, y: y, width: 24, height: 24)) { [weak self] in self?.pick() } }
        y += 24
        // 只有本机时上面已经写了，不再列。
        guard spots.count > 1 else { return y }
        y += Self.blockGap
        let rows = spots.enumerated().map { ($0, $1, CGRect(x: 0, y: y + CGFloat($0) * (50 + Self.rowGap), width: width, height: 50)) }
        // 拿着的那一行最后画，盖在别的上面。
        for (index, spot, row) in rows.filter({ !isLifted(Self.id($0.1)) }) + rows.filter({ isLifted(Self.id($0.1)) }) { compose(spot, row, index: index, home: home, now: now) }
        return rows.last?.2.maxY ?? y
    }

    private static func id(_ spot: ClockWidget.Spot) -> String { "place-" + (spot.place.timeZone == nil ? "" : spot.place.name) }
    override func reorder(from: Int, to: Int) { widget?.move(from: from, to: to) }

    /// 一个城市一行；显示在栏上的铺淡蓝。
    private func compose(_ spot: ClockWidget.Spot, _ slot: CGRect, index: Int, home: TimeZone, now: Date) {
        let id = Self.id(spot), clock = ClockWidget.time(now, zone: spot.zone, half: true)
        let note = spot.isHome ? "本机" : WidgetClockText.difference(zone: spot.zone, home: home, at: now)
        // 整行用来拖动，也给旁白读；指针停在这一行时，日月换成去掉的按钮。
        zone(id, slot, spot.name, value: clock + "，" + note, isOn: index == 0, order: index)
        let row = glide(id, slot)
        if isLifted(id) { liftedBase(row, radius: 12) }
        if index == 0 { fill(row, radius: 12, Self.lit) } else { card(row) }
        dial(CGPoint(x: 27, y: row.midY), 16, spot.zone, now, fine: false)
        let isOver = !spot.isHome && (hovered == id || hovered == "remove-\(spot.name)"), end = CGRect(x: row.maxX - 31, y: row.midY - 11, width: 22, height: 22)
        if isOver { roundButton("remove-\(spot.name)", "minus", label: "去掉\(spot.name)", end) { [weak widget] in widget?.remove(spot.place) } }
        else { weatherSymbol(WidgetClockText.dial(zone: spot.zone, at: now).isDay ? "sun.max.fill" : "moon.fill", 12, at: CGPoint(x: end.midX, y: end.midY)) }
        let used = text(clock, 15, .semibold, x: end.minX - 6, middle: row.midY, anchor: 1, digits: true), limit = end.minX - 6 - used - 8 - 54
        text(spot.name, 13, .semibold, x: 54, middle: row.midY - 8.5, limit: limit)
        text(note, 11, .regular, GlassInk.secondary, x: 54, middle: row.midY + 8.5, limit: limit)
    }
}
