import Foundation

/// 小组件里用户选的一个地方：天气的城市，或时钟里的其他城市。
struct ShelfPlace: Codable, Equatable, Sendable {
    var name: String
    /// 重名时用来分辨的上一级：“日本”“浙江”。
    var region: String?
    var latitude: Double?
    var longitude: Double?
    var timeZone: String?

    /// 天气里代表“当前位置”的那一项，没有坐标。
    static let here = ShelfPlace(name: "当前位置")
    var isHere: Bool { latitude == nil || longitude == nil }
}

/// 天气和时钟存下的几个城市：排第一的就是栏上显示的。
extension ShelfModule {
    static let maxWeatherPlaces = 6

    var shownPlace: ShelfPlace? { places?.first }

    /// 天气加一个，排在最后，返回它在第几个；已经有了就返回那个，存满了返回 nil。原来只看当前位置的（keepsHere），把当前位置也留在列表里。
    mutating func addPlace(_ place: ShelfPlace, keepsHere: Bool = false) -> Int? {
        var list = places ?? (keepsHere && !place.isHere ? [.here] : [])
        func same(_ other: ShelfPlace) -> Bool { place.isHere ? other.isHere : !other.isHere && other.name == place.name && other.region == place.region }
        if let index = list.firstIndex(where: same) { return index }
        guard list.count < Self.maxWeatherPlaces else { return nil }
        list.append(place); places = list
        return list.count - 1
    }

    /// 天气去掉一个，至少留一个。
    mutating func removePlace(_ index: Int) {
        guard let list = places, list.count > 1, list.indices.contains(index) else { return }
        places?.remove(at: index)
    }

    /// 拖动换位置。时钟的列表里没写本机的，先把本机补在最前。
    mutating func movePlace(from: Int, to: Int) {
        var list = kind == Self.clock ? clockPlaces : places ?? []
        guard from != to, list.indices.contains(from), list.indices.contains(to) else { return }
        list.insert(list.remove(at: from), at: to); places = list
    }

    /// 时钟列出的地方：没有时区的一项是本机；以前只存其他城市，本机当作排在最前。
    var clockPlaces: [ShelfPlace] {
        let list = places ?? []
        return list.contains { $0.timeZone == nil } ? list : [.here] + list
    }

    /// 1.37 以前天气另记着在看第几个，读到时把那个挪到最前。
    mutating func settlePlaces() {
        if let index = placeIndex, index > 0, let list = places, list.indices.contains(index) { places?.remove(at: index); places?.insert(list[index], at: 0) }
        placeIndex = nil
    }
}

/// 一次天气，从 Open-Meteo 的回复里取。
struct WeatherReport: Equatable, Sendable {
    struct Hour: Equatable, Sendable { var start: Date; var temperature: Double; var code: Int; var isDay: Bool; var rain: Int }
    struct Day: Equatable, Sendable { var start: Date; var code: Int; var high: Double; var low: Double; var rain: Int }

    var temperature: Double, feels: Double, humidity: Int, wind: Double, code: Int, isDay: Bool
    var hours: [Hour], days: [Day]
    var zone: TimeZone
    var fetched: Date

    /// 只带坐标，精确到 0.1 度（约 10 公里），够用又不暴露住处。
    static func url(latitude: Double, longitude: Double) -> URL {
        var parts = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        parts.queryItems = [
            .init(name: "latitude", value: String(format: "%.1f", latitude)), .init(name: "longitude", value: String(format: "%.1f", longitude)),
            .init(name: "current", value: "temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,is_day"),
            .init(name: "hourly", value: "temperature_2m,weather_code,precipitation_probability,is_day"),
            .init(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            .init(name: "timezone", value: "auto"), .init(name: "timeformat", value: "unixtime"), .init(name: "forecast_days", value: "5"),
        ]
        return parts.url!
    }

    private struct Reply: Decodable {
        struct Current: Decodable {
            let temperature_2m, apparent_temperature, relative_humidity_2m, wind_speed_10m: Double, weather_code, is_day: Int
        }
        struct Hourly: Decodable { let time: [Double], temperature_2m: [Double?], weather_code, precipitation_probability, is_day: [Int?] }
        struct Daily: Decodable { let time: [Double], weather_code: [Int?], temperature_2m_max, temperature_2m_min: [Double?], precipitation_probability_max: [Int?] }
        let utc_offset_seconds: Int, timezone: String, current: Current, hourly: Hourly, daily: Daily
    }

    /// 缺了气温或天气的钟点整条略过；各列长短不一也不会越界。
    static func parse(_ data: Data, fetched: Date) throws -> WeatherReport {
        let reply = try JSONDecoder().decode(Reply.self, from: data), now = reply.current
        func at<T>(_ list: [T?], _ index: Int) -> T? { list.indices.contains(index) ? list[index] : nil }
        let hours = reply.hourly.time.indices.compactMap { index -> Hour? in
            guard let temperature = at(reply.hourly.temperature_2m, index), let code = at(reply.hourly.weather_code, index) else { return nil }
            return Hour(start: Date(timeIntervalSince1970: reply.hourly.time[index]), temperature: temperature, code: code,
                        isDay: at(reply.hourly.is_day, index) != 0, rain: at(reply.hourly.precipitation_probability, index) ?? 0)
        }
        let days = reply.daily.time.indices.compactMap { index -> Day? in
            guard let code = at(reply.daily.weather_code, index), let high = at(reply.daily.temperature_2m_max, index),
                  let low = at(reply.daily.temperature_2m_min, index) else { return nil }
            return Day(start: Date(timeIntervalSince1970: reply.daily.time[index]), code: code, high: high, low: low,
                       rain: at(reply.daily.precipitation_probability_max, index) ?? 0)
        }
        return WeatherReport(temperature: now.temperature_2m, feels: now.apparent_temperature, humidity: Int(now.relative_humidity_2m.rounded()),
                             wind: now.wind_speed_10m, code: now.weather_code, isDay: now.is_day != 0, hours: hours, days: days,
                             zone: TimeZone(identifier: reply.timezone) ?? TimeZone(secondsFromGMT: reply.utc_offset_seconds) ?? .current, fetched: fetched)
    }

    /// 从这个钟点起的几个小时；断网时旧数据也随时间往前走，不会把过去的写成现在。
    func upcoming(at now: Date, count: Int) -> [Hour] { Array(hours.filter { $0.start.addingTimeInterval(3600) > now }.prefix(count)) }
    /// 今天起的几天。
    func coming(at now: Date, count: Int) -> [Day] {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        return Array(days.filter { calendar.startOfDay(for: $0.start) >= today }.prefix(count))
    }

    /// 天气代码按世界气象组织的编号。
    static func text(_ code: Int) -> String {
        switch code {
        case 0: "晴"
        case 1, 2: "多云"
        case 3: "阴"
        case 45, 48: "雾"
        case 51...55: "毛毛雨"
        case 56, 57, 66, 67: "冻雨"
        case 61, 80: "小雨"
        case 63, 81: "中雨"
        case 65, 82: "大雨"
        case 71, 77, 85: "小雪"
        case 73: "中雪"
        case 75, 86: "大雪"
        case 95...99: "雷雨"
        default: "多云"
        }
    }
    static func symbol(_ code: Int, isDay: Bool) -> String {
        switch code {
        case 0: isDay ? "sun.max.fill" : "moon.stars.fill"
        case 1, 2: isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51...55: "cloud.drizzle.fill"
        case 56, 57, 66, 67: "cloud.sleet.fill"
        case 61...63, 80, 81: "cloud.rain.fill"
        case 65, 82: "cloud.heavyrain.fill"
        case 71...77, 85, 86: "cloud.snow.fill"
        case 95...99: "cloud.bolt.rain.fill"
        default: "cloud.fill"
        }
    }
    /// 正在下雨下雪：栏上底色变灰，把城市换成天气。
    static func isWet(_ code: Int) -> Bool { code >= 51 }
}
