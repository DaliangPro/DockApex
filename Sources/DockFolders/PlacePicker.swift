import AppKit
import CoreLocation

/// 找城市。时区里的城市和常用的几个在本机就有；天气还要坐标，再问 Open-Meteo 和系统的地名服务（只发输入的城市名）。
@MainActor
enum PlaceDirectory {
    /// 时区表里没有、又常用的城市：中文名、英文名、时区。
    private static let extra: [(String, String, String)] = [
        ("北京", "Beijing", "Asia/Shanghai"), ("广州", "Guangzhou", "Asia/Shanghai"), ("深圳", "Shenzhen", "Asia/Shanghai"), ("杭州", "Hangzhou", "Asia/Shanghai"), ("成都", "Chengdu", "Asia/Shanghai"),
        ("大阪", "Osaka", "Asia/Tokyo"), ("京都", "Kyoto", "Asia/Tokyo"), ("旧金山", "San Francisco", "America/Los_Angeles"), ("西雅图", "Seattle", "America/Los_Angeles"),
        ("拉斯维加斯", "Las Vegas", "America/Los_Angeles"), ("圣迭戈", "San Diego", "America/Los_Angeles"), ("华盛顿", "Washington", "America/New_York"), ("波士顿", "Boston", "America/New_York"),
        ("迈阿密", "Miami", "America/New_York"), ("费城", "Philadelphia", "America/New_York"), ("休斯敦", "Houston", "America/Chicago"), ("达拉斯", "Dallas", "America/Chicago"),
        ("米兰", "Milan", "Europe/Rome"), ("威尼斯", "Venice", "Europe/Rome"), ("巴塞罗那", "Barcelona", "Europe/Madrid"), ("慕尼黑", "Munich", "Europe/Berlin"), ("法兰克福", "Frankfurt", "Europe/Berlin"),
        ("日内瓦", "Geneva", "Europe/Zurich"), ("曼彻斯特", "Manchester", "Europe/London"), ("爱丁堡", "Edinburgh", "Europe/London"), ("河内", "Hanoi", "Asia/Bangkok"), ("新德里", "New Delhi", "Asia/Kolkata"),
        ("孟买", "Mumbai", "Asia/Kolkata"), ("阿布扎比", "Abu Dhabi", "Asia/Dubai"), ("里约热内卢", "Rio de Janeiro", "America/Sao_Paulo"),
    ]
    struct Entry: Sendable { let name, english, zone: String }
    static let entries: [Entry] = {
        let format = DateFormatter(); format.locale = Locale(identifier: "zh_CN"); format.dateFormat = "VVV"
        let now = Date()
        let zones = TimeZone.knownTimeZoneIdentifiers.compactMap { id -> Entry? in
            guard id.contains("/"), !id.hasPrefix("Antarctica"), let zone = TimeZone(identifier: id) else { return nil }
            format.timeZone = zone
            return Entry(name: format.string(from: now), english: id.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? id, zone: id)
        }
        return extra.map { Entry(name: $0.0, english: $0.1, zone: $0.2) } + zones
    }()

    /// 时区所在的城市名：“洛杉矶”。
    static func cityName(_ zone: TimeZone) -> String {
        guard zone.identifier.contains("/") else { return "本机" }
        let format = DateFormatter(); format.locale = Locale(identifier: "zh_CN"); format.dateFormat = "VVV"; format.timeZone = zone
        return format.string(from: Date())
    }

    /// 开头相符的排前面。
    static func local(_ query: String, limit: Int) -> [Entry] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        func rank(_ entry: Entry) -> Int? {
            if entry.name.hasPrefix(query) || entry.english.range(of: query, options: [.caseInsensitive, .anchored]) != nil { return 0 }
            return entry.name.contains(query) || entry.english.range(of: query, options: .caseInsensitive) != nil ? 1 : nil
        }
        var seen = Set<String>()
        let found = entries.compactMap { entry in rank(entry).map { ($0, entry) } }.filter { seen.insert($0.1.name).inserted }
        return Array((found.filter { $0.0 == 0 } + found.filter { $0.0 == 1 }).prefix(limit).map(\.1))
    }

    static func clockPlaces(_ query: String) -> [ShelfPlace] {
        local(query, limit: 6).map { ShelfPlace(name: $0.name, timeZone: $0.zone) }
    }

    // MARK: 天气用的，带坐标

    private struct Reply: Decodable, Sendable {
        struct Place: Decodable, Sendable { let name: String, latitude, longitude: Double, timezone: String?, country, admin1, feature_code: String?, population: Int? }
        let results: [Place]?
    }
    nonisolated private static func ask(_ name: String) async throws -> [Reply.Place] {
        var parts = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        parts.queryItems = [.init(name: "name", value: name), .init(name: "count", value: "10"), .init(name: "language", value: "zh")]
        let (data, _) = try await URLSession.shared.data(for: URLRequest(url: parts.url!, timeoutInterval: 10))
        // 同名的村子太多，只留有人口数的，或各级首府。
        return (try JSONDecoder().decode(Reply.self, from: data).results ?? []).filter { $0.population != nil || $0.feature_code?.hasPrefix("PPLA") == true || $0.feature_code == "PPLC" }
    }

    /// 一个都没找到、又是因为连不上时抛错。
    static func weatherPlaces(_ query: String) async throws -> [ShelfPlace] {
        let known = local(query, limit: 2)
        async let direct = ask(query)
        async let mapped = system(query)
        var found: [ShelfPlace] = [], failure: Error?
        for entry in known {
            do {
                let hits = try await ask(entry.english).filter { $0.timezone == entry.zone }
                if let best = hits.max(by: { ($0.population ?? 0) < ($1.population ?? 0) }) {
                    found.append(ShelfPlace(name: entry.name, region: region(best), latitude: best.latitude, longitude: best.longitude, timeZone: entry.zone))
                }
            } catch { failure = error }
        }
        do {
            for hit in try await direct.sorted(by: { ($0.population ?? 0) > ($1.population ?? 0) }) {
                found.append(ShelfPlace(name: hit.name, region: region(hit), latitude: hit.latitude, longitude: hit.longitude, timeZone: hit.timezone))
            }
        } catch { failure = error }
        found += await mapped
        if found.isEmpty, let failure { throw failure }
        return unique(found, limit: 6)
    }
    private static func region(_ place: Reply.Place) -> String? { place.country == "中国" ? place.admin1 ?? place.country : place.country }

    /// 挨得很近的算同一个，留先找到的。
    static func unique(_ places: [ShelfPlace], limit: Int) -> [ShelfPlace] {
        var kept: [ShelfPlace] = []
        for place in places where !kept.contains(where: { abs(($0.latitude ?? 0) - (place.latitude ?? 99)) < 0.25 && abs(($0.longitude ?? 0) - (place.longitude ?? 999)) < 0.25 }) { kept.append(place) }
        return Array(kept.prefix(limit))
    }

    /// 国内的县和县级市，Open-Meteo 里常没有，由系统的地名服务补上。
    nonisolated private static func system(_ query: String) async -> [ShelfPlace] {
        guard let marks = try? await CLGeocoder().geocodeAddressString(query, in: nil, preferredLocale: Locale(identifier: "zh_CN")) else { return [] }
        return marks.compactMap { mark in
            guard let name = mark.name, let point = mark.location?.coordinate, let last = name.last, "市县区州旗".contains(last),
                  name.hasSuffix(query) || name.dropLast().hasSuffix(query) else { return nil }
            return ShelfPlace(name: query, region: mark.administrativeArea ?? mark.country, latitude: point.latitude, longitude: point.longitude, timeZone: mark.timeZone?.identifier)
        }
    }
}

/// 面板里选城市的一段：输入框和结果，天气、时钟共用。
@MainActor
final class PlacePicker: NSObject, NSTextFieldDelegate {
    enum Message: Equatable { case none, searching, empty, failed }
    private let title: String, field = NSTextField()
    private let search: @MainActor (String) async throws -> [ShelfPlace]
    /// 停多久没再输入才去找；本机就有的不用等。
    private let delay: TimeInterval
    private let onPick: (ShelfPlace) -> Void, onCancel: () -> Void
    private weak var view: WidgetPanelView?
    private var task: Task<Void, Never>?
    private(set) var results: [ShelfPlace] = []
    private(set) var message = Message.none
    /// results 是搜哪个词得到的。
    private var resultsText = ""

    init(title: String, in view: WidgetPanelView, delay: TimeInterval, search: @escaping @MainActor (String) async throws -> [ShelfPlace],
         onPick: @escaping (ShelfPlace) -> Void, onCancel: @escaping () -> Void) {
        self.title = title; self.view = view; self.delay = delay; self.search = search; self.onPick = onPick; self.onCancel = onCancel
        super.init()
        field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.font = .systemFont(ofSize: 13); field.placeholderString = "输入城市名"
        field.cell?.usesSingleLineMode = true; field.cell?.isScrollable = true
        field.setAccessibilityLabel("城市名")
        field.delegate = self; field.target = self; field.action = #selector(pickFirst)
        view.addSubview(field)
    }
    func focus() { field.window?.makeKey(); field.window?.makeFirstResponder(field) }
    func close() {
        task?.cancel()
        if field.currentEditor() != nil { field.window?.makeFirstResponder(nil) }
        field.removeFromSuperview()
    }

    func controlTextDidChange(_ notification: Notification) {
        // 输入法还在选字时先不找。
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
        find(field.stringValue)
    }
    func find(_ text: String) {
        task?.cancel()
        let text = text.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { results = []; message = .none; view?.reload(); return }
        if results.isEmpty { message = .searching; view?.reload() }
        let search = search, delay = delay
        task = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            var found: [ShelfPlace] = [], failed = false
            do { found = try await search(text) } catch { failed = true }
            guard !Task.isCancelled, let self else { return }
            self.results = found; self.resultsText = text
            self.message = !found.isEmpty ? .none : failed ? .failed : .empty
            self.view?.reload()
        }
    }
    @objc private func pickFirst() {
        if (field.currentEditor() as? NSTextView)?.hasMarkedText() != true,
           field.stringValue.trimmingCharacters(in: .whitespaces) == resultsText, let first = results.first { onPick(first) }
    }

    func compose() -> CGFloat {
        guard let view else { return 0 }
        let width = view.width
        view.roundButton("picker-back", "chevron.left", label: "返回", CGRect(x: 0, y: 0, width: 24, height: 24)) { [weak self] in self?.onCancel() }
        view.text(title, 13, .semibold, x: 32, middle: 12)
        let box = CGRect(x: 0, y: 32, width: width, height: 30)
        view.fill(box, radius: 10, .labelColor.withAlphaComponent(0.08))
        view.symbol("magnifyingglass", 12, GlassInk.secondary, at: CGPoint(x: 15, y: box.midY))
        if !view.painting { field.frame = CGRect(x: 26, y: box.minY + 7, width: width - 34, height: 17) }
        var y = box.maxY
        let note: String? = switch message { case .none: nil; case .searching: "正在找…"; case .empty: "没有找到"; case .failed: "没有网络，稍后再试" }
        if let note { view.text(note, 12, .regular, GlassInk.secondary, x: 2, middle: y + 18); y += 28 }
        for (index, place) in results.enumerated() {
            y += index == 0 ? WidgetPanelView.blockGap : WidgetPanelView.rowGap
            let row = CGRect(x: 0, y: y, width: width, height: 32)
            let hot = view.zone("place-\(index)", row, place.name, value: place.region, press: { [weak self] in self?.onPick(place) })
            view.card(row, hovered: hot, radius: 10)
            let used = view.text(place.name, 13, .regular, hot ? .white : .labelColor, x: 11, middle: row.midY, limit: width * 0.6, plain: hot)
            if let region = place.region { view.text(region, 11, .regular, hot ? .white : GlassInk.secondary, x: 11 + used + 7, middle: row.midY + 0.5, limit: width - used - 30, plain: hot) }
            y = row.maxY
        }
        return y
    }
}
