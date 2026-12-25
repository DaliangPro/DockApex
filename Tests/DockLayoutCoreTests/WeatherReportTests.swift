import Foundation
import Testing
@testable import DockLayoutCore

/// 2026-12-23 08:00 UTC，上海 16:00。
private let hour: Double = 1_798_012_800
private let fetched = Date(timeIntervalSince1970: hour + 1800)

private func reply(temperatures: String = "[20,19,null,17]") -> Data {
    Data("""
    {"utc_offset_seconds":28800,"timezone":"Asia/Shanghai",
     "current":{"time":\(hour),"temperature_2m":23.6,"apparent_temperature":25.1,"relative_humidity_2m":38,"weather_code":0,"wind_speed_10m":12.2,"is_day":1},
     "hourly":{"time":[\(hour - 3600),\(hour),\(hour + 3600),\(hour + 7200)],"temperature_2m":\(temperatures),"weather_code":[0,2,3,61],"precipitation_probability":[0,null,10,60],"is_day":[1,1,1,0]},
     "daily":{"time":[\(hour - 57600),\(hour + 28800)],"weather_code":[0,61],"temperature_2m_max":[24,18.4],"temperature_2m_min":[13,12],"precipitation_probability_max":[null,60]}}
    """.utf8)
}

@Test func `天气回复按钟点和日子读出来`() throws {
    let report = try WeatherReport.parse(reply(), fetched: fetched)
    #expect(report.temperature == 23.6 && report.humidity == 38 && report.isDay && report.zone.identifier == "Asia/Shanghai")
    // 缺气温的那个钟点略过，缺降雨概率的当 0。
    #expect(report.hours.map(\.temperature) == [20, 19, 17])
    #expect(report.hours.map(\.rain) == [0, 0, 60])
    #expect(report.days.map(\.high) == [24, 18.4] && report.days.map(\.rain) == [0, 60])
}

@Test func `各列长短不一不会越界`() throws {
    let report = try WeatherReport.parse(reply(temperatures: "[20]"), fetched: fetched)
    #expect(report.hours.count == 1)
    #expect(throws: (any Error).self) { try WeatherReport.parse(Data("{}".utf8), fetched: fetched) }
}

@Test func `断网时旧数据随时间往前走`() throws {
    let report = try WeatherReport.parse(reply(), fetched: fetched)
    #expect(report.upcoming(at: fetched, count: 6).map(\.temperature) == [19, 17])
    #expect(report.upcoming(at: fetched.addingTimeInterval(7200), count: 6).map(\.temperature) == [17])
    #expect(report.coming(at: fetched, count: 4).count == 2)
    #expect(report.coming(at: fetched.addingTimeInterval(86400), count: 4).map(\.high) == [18.4])
}

@Test func `只把大概位置发出去`() {
    let url = WeatherReport.url(latitude: 30.246566, longitude: 120.210792).absoluteString
    #expect(url.contains("latitude=30.2&") && url.contains("longitude=120.2&"))
    #expect(!url.contains("30.24") && !url.contains("120.21"))
}

@Test func `天气代码对应的图标和文字`() {
    #expect(WeatherReport.symbol(0, isDay: true) == "sun.max.fill" && WeatherReport.symbol(0, isDay: false) == "moon.stars.fill")
    #expect(WeatherReport.text(61) == "小雨" && WeatherReport.text(95) == "雷雨" && WeatherReport.text(3) == "阴")
    #expect(!WeatherReport.isWet(45) && WeatherReport.isWet(61) && WeatherReport.isWet(75))
}

@Test func `城市和时长随小组件一起存`() throws {
    var module = ShelfModule(kind: ShelfModule.weather, span: 2)
    module.places = [ShelfPlace(name: "杭州", region: "浙江", latitude: 30.2, longitude: 120.2, timeZone: "Asia/Shanghai")]
    module.seconds = 90
    let decoded = try JSONDecoder().decode(ShelfModule.self, from: JSONEncoder().encode(module))
    #expect(decoded == module)
}

@Test func `天气存几个城市，增删后还看着原来那个`() throws {
    func city(_ name: String) -> ShelfPlace { ShelfPlace(name: name, latitude: 1, longitude: 1) }
    var module = ShelfModule(kind: ShelfModule.weather, span: 2)
    #expect(module.shownPlace == nil)
    #expect(module.addPlace(city("甲")) == 0 && module.addPlace(city("乙")) == 1 && module.addPlace(city("丙")) == 2)
    #expect(module.shownPlace?.name == "甲", "加在最后，栏上的不变")
    #expect(module.addPlace(city("乙")) == 1 && module.places?.count == 3)
    module.movePlace(from: 2, to: 0); #expect(module.places?.map(\.name) == ["丙", "甲", "乙"])
    module.movePlace(from: 0, to: 2); #expect(module.places?.map(\.name) == ["甲", "乙", "丙"])
    module.movePlace(from: 0, to: 9); module.movePlace(from: 1, to: 1); #expect(module.places?.map(\.name) == ["甲", "乙", "丙"])
    module.removePlace(0); #expect(module.shownPlace?.name == "乙")
    module.removePlace(1); module.removePlace(0); #expect(module.places?.map(\.name) == ["乙"], "至少留一个")
    #expect(module.addPlace(.here) == 1 && module.addPlace(.here) == 1)
    var first = ShelfModule(kind: ShelfModule.weather, span: 2); #expect(first.addPlace(city("甲"), keepsHere: true) == 1 && first.shownPlace?.isHere == true)
    for index in 0..<9 { _ = first.addPlace(city("\(index)")) }
    #expect(first.places?.count == ShelfModule.maxWeatherPlaces)
}

@Test func 旧布局里正在看的城市排到最前() {
    var module = ShelfModule(kind: ShelfModule.weather, span: 1)
    module.places = ["洛杉矶", "东京"].map { ShelfPlace(name: $0, latitude: 1, longitude: 2) }; module.placeIndex = 1
    var configuration = ShelfConfiguration(); configuration.modules = [module]
    configuration.normalize()
    #expect(configuration.modules?.first?.places?.map(\.name) == ["东京", "洛杉矶"] && configuration.modules?.first?.placeIndex == nil)
    configuration.normalize(); #expect(configuration.modules?.first?.shownPlace?.name == "东京")
}

@Test func 时钟的本机也能排序() {
    var clock = ShelfModule(kind: ShelfModule.clock, span: 2)
    #expect(clock.clockPlaces == [.here])
    clock.places = [ShelfPlace(name: "东京", timeZone: "Asia/Tokyo")]
    #expect(clock.clockPlaces.map(\.timeZone) == [nil, "Asia/Tokyo"], "以前只存其他城市，本机在最前")
    clock.movePlace(from: 1, to: 0); #expect(clock.places?.map(\.timeZone) == ["Asia/Tokyo", nil])
    clock.movePlace(from: 1, to: 0); #expect(clock.clockPlaces.map(\.timeZone) == [nil, "Asia/Tokyo"])
}
