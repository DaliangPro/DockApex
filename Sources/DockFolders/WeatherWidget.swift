import AppKit
import CoreLocation

/// 天气图标：云是白或灰，太阳黄、月亮紫、雨蓝。
@MainActor
enum WeatherSymbol {
    static func draw(_ name: String, size: CGFloat, center: CGPoint, onSky: Bool) {
        let cloud = onSky ? NSColor.white : DockWidgetTile.rgb(DockWidgetDrawing.isDark ? 0xC3CBD6 : 0x9AA5B4)
        let sun = DockWidgetTile.rgb(onSky ? 0xFFCC0A : 0xFFB800), moon = DockWidgetTile.rgb(onSky ? 0xF4E7B0 : 0x7D7AFF), rain = DockWidgetTile.rgb(onSky ? 0xBFE3FF : 0x2A9FE8)
        let colors: [NSColor] = switch name {
        case "sun.max.fill": [sun]
        case "moon.stars.fill", "moon.fill": [moon]
        case "cloud.sun.fill": [cloud, sun]
        case "cloud.moon.fill": [cloud, moon]
        case "cloud.bolt.rain.fill": [cloud, sun, rain]
        default: [cloud, rain]
        }
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .medium).applying(.init(paletteColors: colors))) else { return }
        image.draw(in: CGRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2, width: image.size.width, height: image.size.height),
                   from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

/// 取一个地方的天气：选好的城市，或按定位（只要大概位置）。正在看的那个半小时取一次，取不到留着上次的，5 分钟后再试；其余的展开面板时才取。
@MainActor
final class WeatherStore: NSObject {
    enum Problem: Equatable {
        /// 还没选城市，也没问过定位。
        case noPlace
        case denied, offline
    }
    private(set) var report: WeatherReport?
    /// 这份天气是哪里的。
    private(set) var city = ""
    private(set) var problem: Problem?
    private(set) var isLoading = false
    var onChange: (() -> Void)?
    /// nil 是当前位置。
    let place: ShelfPlace?
    /// 栏上正在看它。
    var isActive = false {
        didSet {
            guard isActive != oldValue else { return }
            timer?.invalidate(); timer = nil
            if isActive {
                refresh(olderThan: 600)
                if !isLoading { schedule() }
            }
        }
    }

    /// 检查程序和拍图用假数据，不定位也不联网。
    private let isLive: Bool
    private let manager = CLLocationManager()
    private var timer: Timer?, wakeObserver: NSObjectProtocol?
    private var generation = 0
    private static let interval: TimeInterval = 1800, retry: TimeInterval = 300

    init(place: ShelfPlace?, live: Bool) {
        self.place = place?.isHere == true ? nil : place; isLive = live
        super.init()
        if let place = self.place { city = place.name }
        guard live else { return }
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // 刚醒来网络还没连上，等一会儿。
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { MainActor.assumeIsolated { if let self, self.isActive { self.refresh(olderThan: 600) } } }
        }
    }
    func stop() {
        generation += 1
        timer?.invalidate(); timer = nil
        manager.delegate = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    func refresh(olderThan age: TimeInterval) {
        if let report, Date().timeIntervalSince(report.fetched) < age { return }
        if !isLoading { refresh() }
    }
    func refresh() {
        guard isLive else { return }
        generation += 1
        if let place, let latitude = place.latitude, let longitude = place.longitude {
            fetch(latitude, longitude, token: generation); return
        }
        switch manager.authorizationStatus {
        case .notDetermined: finish(.noPlace)
        case .denied, .restricted: finish(.denied)
        default: isLoading = true; onChange?(); manager.requestLocation()
        }
    }
    static var hasLocation: Bool { ![.notDetermined, .denied, .restricted].contains(CLLocationManager().authorizationStatus) }
    /// 用户点了“用当前位置”才问系统要权限。
    func askLocation() {
        guard isLive else { return }
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() } else { refresh() }
    }

    private func finish(_ problem: Problem?) {
        self.problem = problem; isLoading = false
        onChange?()
        schedule()
    }
    private func schedule() {
        timer?.invalidate(); timer = nil
        // 没有地方可查时不用再试，等用户来选。
        guard isLive, isActive, problem == nil || problem == .offline else { return }
        let timer = Timer(timeInterval: problem == nil ? Self.interval : Self.retry, repeats: false) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        timer.tolerance = 60
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func fetch(_ latitude: Double, _ longitude: Double, token: Int) {
        isLoading = true; onChange?()
        Task { [weak self] in
            let report = try? await Self.load(latitude, longitude)
            guard let self, self.generation == token else { return }
            if let report { self.report = report }
            self.finish(report == nil ? .offline : nil)
        }
    }
    nonisolated private static func load(_ latitude: Double, _ longitude: Double) async throws -> WeatherReport {
        let request = URLRequest(url: WeatherReport.url(latitude: latitude, longitude: longitude), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let (data, _) = try await URLSession.shared.data(for: request)
        return try WeatherReport.parse(data, fetched: Date())
    }

    private func located(_ latitude: Double, _ longitude: Double) {
        guard place == nil, isLoading else { return }
        let token = generation
        fetch(latitude, longitude, token: token)
        Task { [weak self] in
            let name = await Self.cityName(latitude, longitude)
            guard let self, self.generation == token else { return }
            if let name { self.city = name } else if self.city.isEmpty { self.city = "当前位置" }
            self.onChange?()
        }
    }
    nonisolated private static func cityName(_ latitude: Double, _ longitude: Double) async -> String? {
        let mark = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: latitude, longitude: longitude), preferredLocale: Locale(identifier: "zh_CN")).first
        guard let name = mark?.locality ?? mark?.administrativeArea else { return nil }
        return name.count > 2 && name.hasSuffix("市") ? String(name.dropLast()) : name
    }

    /// 检查程序和拍图用：直接放一份数据。
    func fill(_ report: WeatherReport?, city: String, problem: Problem?) {
        self.report = report; self.city = city; self.problem = problem
        onChange?()
    }
}

extension WeatherStore: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in if let self, self.place == nil, self.problem == .noPlace || self.problem == .denied { self.refresh() } }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let point = locations.last?.coordinate else { return }
        let latitude = point.latitude, longitude = point.longitude
        Task { @MainActor [weak self] in self?.located(latitude, longitude) }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in if let self, self.place == nil, self.isLoading { self.finish(.offline) } }
    }
}

/// 天气：栏上是排第一的城市的气温和图标，单击展开看接下来几小时和几天；左右滑动或点顶上的标签看别的城市，标签拖动换次序。
@MainActor
final class WeatherWidget: DockWidget {
    var module: ShelfModule {
        didSet {
            guard module.places != oldValue.places else { return }
            panelView?.pager.finish()
            arrange()
            if let panelView { if lastSeen != seenKey { panelView.switched() } else { panelView.reload() } }
            lastSeen = seenKey
        }
    }
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    /// 栏上那个城市的天气；其余城市的也留着，点过去马上有。
    var store: WeatherStore { stores[Self.key(module.shownPlace)]! }
    /// 面板里点开看的那个，nil 是栏上那个；面板收起就回到栏上那个。
    private var seen: String?, lastSeen: String?
    private var places: [ShelfPlace?] { module.places ?? [nil] }
    var seenIndex: Int { places.firstIndex { Self.key($0) == seen } ?? 0 }
    private var seenKey: String { Self.key(places[seenIndex]) }
    var seenStore: WeatherStore { stores[seenKey]! }
    func store(at index: Int) -> WeatherStore { stores[Self.key(places[index])]! }
    private var stores: [String: WeatherStore] = [:]
    private let isLive: Bool
    private weak var panelView: WeatherPanelView?
    private var drawn: Face?

    init(module: ShelfModule, live: Bool = true) {
        self.module = module; isLive = live
        arrange()
        lastSeen = seenKey
    }
    isolated deinit { stores.values.forEach { $0.stop() } }

    private static func key(_ place: ShelfPlace?) -> String {
        guard let place, let latitude = place.latitude, let longitude = place.longitude else { return "here" }
        return "\(place.name) \(latitude),\(longitude)"
    }
    /// 每个城市各取各的；去掉的停下，只有栏上那个定时更新。
    private func arrange() {
        let places = places, keys = Set(places.map(Self.key)), shown = Self.key(module.shownPlace)
        for (key, store) in stores where !keys.contains(key) { store.stop(); stores[key] = nil }
        for place in places where stores[Self.key(place)] == nil {
            let store = WeatherStore(place: place, live: isLive)
            store.onChange = { [weak self] in self?.changed() }
            stores[Self.key(place)] = store
        }
        for (key, store) in stores where key != shown { store.isActive = false }
        stores[shown]?.isActive = true
    }

    /// 面板顶上的标签：城市名和气温。
    struct Tab: Equatable { var id: String; var name: String; var temperature: Int? }
    var tabs: [Tab] {
        // 还没定下看哪里时没有标签。
        guard module.places != nil || store.report != nil else { return [] }
        return places.map { place in
            let store = stores[Self.key(place)]
            return Tab(id: Self.key(place), name: store.map(\.city).flatMap { $0.isEmpty ? nil : $0 } ?? place?.name ?? ShelfPlace.here.name,
                       temperature: store?.report.map { Int($0.temperature.rounded()) })
        }
    }
    /// 列表里已经有当前位置（只看当前位置时也算，除非定位用不了）。
    var hasHere: Bool { module.places?.contains(where: \.isHere) ?? (store.problem != .noPlace && store.problem != .denied) }

    private func changed() {
        panelView?.reload()
        if drawn != face { onContentChange?() }
    }

    struct Face: Equatable {
        /// 四舍五入的气温；没有数据为 nil。
        var temperature: Int?
        var note: String
        var code = 3
        var isDay = true
        /// 中号写的：城市和天气，今天最高、最低。
        var line: String?
        var high: Int?, low: Int?
    }
    var face: Face {
        guard let report = store.report else {
            let note = switch store.problem { case .noPlace, .denied: "选个城市"; case .offline: "没有网络"; case nil: "正在取" }
            return Face(note: note)
        }
        // 下雨下雪时，比起在哪里，更想知道是什么天。
        let note = WeatherReport.isWet(report.code) || store.city.isEmpty ? WeatherReport.text(report.code) : store.city
        let today = report.coming(at: Date(), count: 1).first ?? report.days.first
        return Face(temperature: Int(report.temperature.rounded()), note: note, code: report.code, isDay: report.isDay,
                    line: [store.city, WeatherReport.text(report.code)].filter { !$0.isEmpty }.joined(separator: " "),
                    high: today.map { Int($0.high.rounded()) }, low: today.map { Int($0.low.rounded()) })
    }
    var summary: String {
        guard let report = store.report else { return "天气：" + face.note }
        return "\(store.city.isEmpty ? "天气" : store.city)：\(WeatherReport.text(report.code)) \(Int(report.temperature.rounded()))°"
    }

    /// 面板里看另一个城市，栏上的不变。
    func show(_ index: Int) {
        guard index != seenIndex, places.indices.contains(index) else { return }
        seen = Self.key(places[index]); lastSeen = seenKey
        panelView?.switched()
    }
    /// 换次序：排第一的显示在栏上。
    func move(from: Int, to: Int) {
        var changed = module; changed.movePlace(from: from, to: to)
        if changed != module { onModuleChange?(changed, "天气的城市已重新排序。") }
    }
    /// 加在最后，面板里马上看它。
    func add(_ place: ShelfPlace) {
        var changed = module
        guard let index = changed.addPlace(place, keepsHere: hasHere) else { return }
        guard changed != module else { show(index); return }
        seen = Self.key(changed.places?[index])
        onModuleChange?(changed, "天气加上了\(place.name)。")
        seenStore.refresh(olderThan: 600)
    }
    func remove(_ index: Int) {
        guard tabs.indices.contains(index) else { return }
        let name = tabs[index].name
        var changed = module; changed.removePlace(index)
        if changed != module { onModuleChange?(changed, "天气去掉了\(name)。") }
    }

    func activate(unit: CGPoint?, span: Int) -> Bool { true }
    var panelWidth: CGFloat? { 300 }
    func panelVisibilityChanged(_ visible: Bool) {
        if visible { stores.values.forEach { $0.refresh(olderThan: 600) } } else { seen = nil; lastSeen = seenKey }
    }
    func makePanelContent(width: CGFloat) -> NSView? {
        let view = WeatherPanelView(width: width)
        view.widget = self
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        panelView = view
        return view
    }
    func menuItems() -> [NSMenuItem] {
        let refresh = ShelfMenuItem("刷新") { [weak self] in self?.store.refresh() }, tabs = tabs
        guard tabs.count > 1 else { return [refresh] }
        return [refresh, .separator()] + tabs.enumerated().map { index, tab in
            let item = ShelfMenuItem(tab.name) { [weak self] in self?.move(from: index, to: 0) }
            item.state = index == 0 ? .on : .off
            return item
        }
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) { drawn = face; Self.draw(face, in: rect, span: span) }

    /// 天空：白天晴蓝、阴雨灰蓝、夜里深蓝。
    static func sky(_ code: Int, isDay: Bool) -> [NSColor] {
        let dull = code >= 3
        let hex: [UInt32] = switch (dull, isDay) {
        case (true, true): [0x4A5E78, 0x7E95AE]
        case (true, false): [0x1F2A3B, 0x3F5168]
        case (false, true): [0x1F4F9E, 0x2F74C8, 0x57B0F2]
        case (false, false): [0x0E1A3C, 0x1F3266, 0x3A5596]
        }
        return hex.map { DockWidgetTile.rgb($0) }
    }

    static func draw(_ face: Face, in rect: CGRect, span: Int) {
        typealias Tile = DockWidgetTile
        let sunny = face.code < 3 && face.isDay
        let fill = !sunny ? sky(face.code, isDay: face.isDay) : DockWidgetDrawing.isDark ? [Tile.rgb(0x1C4C94), Tile.rgb(0x4A93DA)] : [Tile.rgb(0x2C82EC), Tile.rgb(0x86CBFF)]
        Tile.flat(in: rect, fill: fill) { context, box, _ in
            let small = span == 1, center = small ? CGPoint(x: box.midX, y: 25) : CGPoint(x: box.maxX - 12, y: 24.2)
            if sunny { Tile.glow(context, Tile.rgb(0xFFF6D6, 0.5), center: center, radius: small ? 12 : 16) }
            WeatherSymbol.draw(WeatherReport.symbol(face.code, isDay: face.isDay), size: small ? 9.6 : 10.6, center: center, onSky: true)
            let value = face.temperature.map(String.init) ?? "–", unit = face.temperature == nil ? "" : "°"
            if small {
                Tile.text(context, value + unit, 12.4, .bold, .white, x: box.midX + (unit.isEmpty ? 0 : 0.4), y: 7.8, anchor: 0.5, limit: box.width - 5, digits: true)
                return
            }
            let edge = box.minX + 3.9, right = box.maxX - 3.9, range = face.high.flatMap { high in face.low.map { "\(high)° / \($0)°" } } ?? ""
            Tile.text(context, value + unit, 16, .bold, .white, x: edge - 0.3, y: 16.6, digits: true)
            Tile.text(context, range, 5.4, .semibold, .white, x: right, y: 8.2, anchor: 1, digits: true)
            Tile.text(context, face.line ?? face.note, 5.6, .semibold, .white, x: edge, y: 8.2, limit: right - edge - (range.isEmpty ? 0 : Tile.width(range, 5.4, .semibold, digits: true) + 3))
        }
    }
}

@MainActor
final class WeatherPanelView: WidgetPanelView {
    weak var widget: WeatherWidget?
    private(set) var picker: PlacePicker?
    /// 检查程序换成固定的时刻和假的查找。
    var now: () -> Date = { Date() }
    var search: @MainActor (String) async throws -> [ShelfPlace] = { try await PlaceDirectory.weatherPlaces($0) }

    /// 左右滑动换城市。
    private(set) lazy var pager = PanelPager(host: self, source: .init(
        count: { [weak self] in self?.widget?.tabs.count ?? 0 },
        index: { [weak self] in self?.widget?.seenIndex ?? 0 },
        area: { [weak self] in
            guard let self, let widget = self.widget else { return (0, 0) }
            _ = self.fittingSize
            let top = self.pageTop
            return (top, widget.tabs.indices.map { self.composePage(widget.store(at: $0), top: top) - top }.max() ?? 0)
        },
        draw: { [weak self] index in if let self, let widget = self.widget { _ = self.composePage(widget.store(at: index), top: self.pageTop) } },
        show: { [weak self] in self?.widget?.show($0) }))
    /// 标签下面，页面从哪里开始。
    private var pageTop: CGFloat = 0

    override func scrollWheel(with event: NSEvent) {
        guard picker == nil, let widget, widget.tabs.count > 1, pager.scroll(event) else { super.scrollWheel(with: event); return }
    }
    override func mouseDown(with event: NSEvent) { pager.finish(); super.mouseDown(with: event) }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { pager.finish() } }

    func pick() {
        guard picker == nil else { return }
        pager.finish()
        picker = PlacePicker(title: "加一个城市", in: self, delay: 0.35, search: search,
                             onPick: { [weak self] place in self?.closePicker(); self?.widget?.add(place) }, onCancel: { [weak self] in self?.closePicker() })
        reload(); picker?.focus()
    }
    private func closePicker() { picker?.close(); picker = nil; reload() }
    private func locate() {
        closePicker()
        if widget?.module.places != nil { widget?.add(.here) }
        widget?.seenStore.askLocation()
    }

    /// 换了城市：旧的淡出、新的淡入；滑过去的已经在动，不再淡。
    func switched() {
        if window != nil, !pager.isActive {
            let fade = CATransition(); fade.type = .fade; fade.duration = 0.2
            layer?.add(fade, forKey: "city")
        }
        reload()
    }

    override func reorder(from: Int, to: Int) { widget?.move(from: from, to: to) }

    /// 顶上一排城市，放不下换行；点一下看，拖动换次序，指针停在上面时左上角出现减号。返回下面内容从哪里开始。
    private func composeTabs(_ widget: WeatherWidget) -> CGFloat {
        let tabs = arranged(widget.tabs), height: CGFloat = 26
        guard !tabs.isEmpty else { return 0 }
        var x: CGFloat = 0, y: CGFloat = 0
        func place(_ wide: CGFloat) -> CGRect {
            if x > 0, x + wide > width { x = 0; y += height + Self.rowGap }
            defer { x += wide + Self.rowGap }
            return CGRect(x: x, y: y, width: wide, height: height)
        }
        let seen = widget.tabs.indices.contains(widget.seenIndex) ? widget.tabs[widget.seenIndex].id : nil
        let chips = tabs.enumerated().map { index, tab in
            let label = tab.name + (tab.temperature.map { " \($0)°" } ?? "")
            return (index, tab, label, place(min(width, ((label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width + 20).rounded(.up))))
        }
        // 拿着的最后画，盖在别的上面。
        for (index, tab, label, rect) in chips.filter({ !isLifted("city-" + $0.1.id) }) + chips.filter({ isLifted("city-" + $0.1.id) }) {
            let id = "city-" + tab.id, drop = "drop-" + tab.id
            // 栏上那个铺淡蓝，面板里正在看的用强调色。
            button(id, label, rect, isOn: tab.id == seen, rest: index == 0 && tabs.count > 1 ? Self.lit : nil, order: tabs.count > 1 ? index : nil) { [weak widget] in widget?.show(index) }
            if tabs.count > 1, hovered == id || hovered == drop {
                let badge = CGRect(x: rect.minX - 4, y: rect.minY - 4, width: 16, height: 16)
                zone(drop, badge, "去掉\(tab.name)") { [weak widget] in widget?.remove(index) }
                fill(badge, radius: 8, .systemGray)
                symbol("minus", 8.5, .white, at: CGPoint(x: badge.midX, y: badge.midY), weight: .bold)
            }
        }
        if tabs.count < ShelfModule.maxWeatherPlaces { roundButton("add", "plus", label: "加一个城市", place(height)) { [weak self] in self?.pick() } }
        return y + height + Self.blockGap
    }

    override func compose() -> CGFloat {
        guard let widget else { return 40 }
        if let picker {
            let y = picker.compose()
            guard picker.results.isEmpty, picker.message == .none, !widget.hasHere, widget.module.places != nil else { return y }
            button("locate", "用当前位置", CGRect(x: 0, y: y + Self.blockGap, width: width, height: 28)) { [weak self] in self?.locate() }
            return y + Self.blockGap + 28
        }
        pageTop = composeTabs(widget)
        // 正在滑：页面由 pager 的图层显示，这里只画标签。
        return painting && pager.isActive ? pageTop : composePage(widget.seenStore, top: pageTop)
    }

    /// 一个城市的内容，返回底边。
    private func composePage(_ store: WeatherStore, top: CGFloat) -> CGFloat {
        guard let report = store.report else { return composeEmpty(store, top: top) }
        let now = now(), hours = report.upcoming(at: now, count: 6), days = report.coming(at: now, count: 4)
        func degrees(_ value: Double) -> String { "\(Int(value.rounded()))°" }

        let sky = CGRect(x: 0, y: top, width: width, height: 128)
        drawSky(sky, report)
        symbol("location.fill", 10, .white, at: CGPoint(x: 21, y: top + 23))
        text(store.city, 13, .semibold, .white, x: 31, middle: top + 23, limit: 130, plain: true)
        text(degrees(report.temperature), 44, .semibold, .white, x: 15, middle: top + 56, digits: true, plain: true)
        text(WeatherReport.text(report.code), 13, .semibold, .white, x: 16, middle: top + 90, plain: true)
        if let today = days.first { text("最高 \(degrees(today.high))　最低 \(degrees(today.low))", 11, .regular, NSColor(white: 1, alpha: 0.88), x: 16, middle: top + 107, plain: true) }
        weatherSymbol(WeatherReport.symbol(report.code, isDay: report.isDay), 46, at: CGPoint(x: width - 50, y: sky.midY), onSky: true)

        var y = sky.maxY + Self.blockGap
        let stats = CGRect(x: 0, y: y, width: width, height: 50)
        card(stats)
        for (index, item) in [("体感", degrees(report.feels)), ("湿度", "\(report.humidity)%"), ("风", "\(Int(report.wind.rounded())) 公里/时")].enumerated() {
            let x = 11 + (width - 22) * (CGFloat(index) + 0.5) / 3
            text(item.0, 11, .regular, GlassInk.secondary, x: x, middle: y + 16, anchor: 0.5)
            text(item.1, 13, .semibold, x: x, middle: y + 33.5, anchor: 0.5)
        }
        y = stats.maxY + Self.blockGap

        let rainInk = DockWidgetTile.rgb(painting && DockWidgetDrawing.isDark ? 0x62C6FF : 0x0F7FBA)
        if !hours.isEmpty {
            card(CGRect(x: 0, y: y, width: width, height: 92))
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = report.zone
            for (index, hour) in hours.enumerated() {
                let x = 11 + (width - 22) * (CGFloat(index) + 0.5) / 6
                text(index == 0 ? "现在" : "\(calendar.component(.hour, from: hour.start))时", 12, x: x, middle: y + 18, anchor: 0.5)
                weatherSymbol(WeatherReport.symbol(hour.code, isDay: hour.isDay), 14, at: CGPoint(x: x, y: y + 38))
                text(degrees(hour.temperature), 12, .semibold, x: x, middle: y + 58, anchor: 0.5, digits: true)
                if hour.rain >= 10 { text("\(hour.rain)%", 11, .regular, rainInk, x: x, middle: y + 75, anchor: 0.5, digits: true) }
            }
            y += 92 + Self.blockGap
        }
        if !days.isEmpty {
            card(CGRect(x: 0, y: y, width: width, height: CGFloat(days.count) * 24 + 18))
            let low = days.map(\.low).min() ?? 0, span = max(1, (days.map(\.high).max() ?? 1) - low)
            let weekday = DateFormatter(); weekday.locale = Locale(identifier: "zh_CN"); weekday.timeZone = report.zone; weekday.dateFormat = "EEE"
            for (index, day) in days.enumerated() {
                let middle = y + 9 + CGFloat(index) * 24 + 12
                text(index == 0 ? "今天" : weekday.string(from: day.start), 12, x: 11, middle: middle)
                weatherSymbol(WeatherReport.symbol(day.code, isDay: true), 13, at: CGPoint(x: 64, y: middle))
                if day.rain >= 10 { text("\(day.rain)%", 11, .regular, rainInk, x: 80, middle: middle, digits: true) }
                text(degrees(day.low), 12, .regular, GlassInk.secondary, x: 143, middle: middle, anchor: 1, digits: true)
                let groove = CGRect(x: 151, y: middle - 2.5, width: width - 151 - 43, height: 5)
                fill(groove, radius: 2.5, .labelColor.withAlphaComponent(0.12))
                let left = groove.width * (day.low - low) / span, right = groove.width * (day.high - low) / span
                gradientBar(CGRect(x: groove.minX + left, y: groove.minY, width: max(5, right - left), height: 5))
                text(degrees(day.high), 12, .semibold, x: width - 11, middle: middle, anchor: 1, digits: true)
            }
            y += CGFloat(days.count) * 24 + 18 + Self.blockGap
        }
        let time = DateFormatter(); time.dateFormat = "HH:mm"
        let stamp = time.string(from: report.fetched)
        text(store.problem == .offline ? "没有网络，这是 \(stamp) 的" : "Open-Meteo，\(stamp) 更新", 11, .regular, GlassInk.secondary, x: 0, middle: y + 12, digits: true)
        return y + 24
    }

    private func composeEmpty(_ store: WeatherStore, top: CGFloat) -> CGFloat {
        text(store.city.isEmpty ? "天气" : store.city, 13, .semibold, x: 0, middle: top + 9)
        guard let problem = store.problem else { text("正在取天气…", 12, .regular, GlassInk.secondary, x: 0, middle: top + 34); return top + 44 }
        let note = switch problem { case .noPlace: "看哪里的天气？"; case .denied: "没有定位权限，可以自己选城市"; case .offline: "没有取到天气，请看看网络" }
        text(note, 12, .regular, GlassInk.secondary, x: 0, middle: top + 34)
        let half = (width - Self.blockGap) / 2, left = CGRect(x: 0, y: top + 52, width: half, height: 30), right = left.offsetBy(dx: half + Self.blockGap, dy: 0)
        switch problem {
        case .noPlace: button("locate", "用当前位置", left, prominent: true) { [weak self] in self?.locate() }
        case .denied: button("privacy", "打开系统设置", left) { [weak self] in
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") { NSWorkspace.shared.open(url) }
            self?.closeWidgetPanel()
        }
        case .offline: button("retry", "再试一次", left, prominent: true) { [weak store] in store?.refresh() }
        }
        button("pick", "选城市", right, prominent: problem == .denied) { [weak self] in self?.pick() }
        return top + 82
    }

    private func drawSky(_ rect: CGRect, _ report: WeatherReport) {
        guard painting, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.addPath(DockWidgetTile.rounded(rect, 14)); context.clip()
        DockWidgetTile.gradient(context, DockWidgetTile.stops(WeatherWidget.sky(report.code, isDay: report.isDay)), from: rect.minY, to: rect.maxY)
        let sunny = report.code < 3 && report.isDay
        DockWidgetTile.glow(context, sunny ? DockWidgetTile.rgb(0xFFE07A, 0.5) : DockWidgetTile.rgb(0xFFFFFF, 0.12), center: CGPoint(x: rect.maxX - 22, y: rect.minY), radius: 130)
        context.restoreGState()
    }
    private func gradientBar(_ rect: CGRect) {
        guard painting else { return }
        NSGradient(starting: DockWidgetTile.rgb(0x5FD39A), ending: DockWidgetTile.rgb(0xF2CF3A))?.draw(in: NSBezierPath(roundedRect: rect, xRadius: 2.5, yRadius: 2.5), angle: 0)
    }
}
