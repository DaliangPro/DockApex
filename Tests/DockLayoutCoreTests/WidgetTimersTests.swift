import Foundation
import Testing
@testable import DockLayoutCore

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private func after(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

@Test func `倒计时开始暂停继续到点停铃`() {
    var timer = CountdownTimer(length: 300)
    #expect(timer.phase == .ready && timer.remaining(at: start) == 300)
    timer.toggle(at: start)
    #expect(timer.phase == .running && timer.remaining(at: after(60)) == 240)
    timer.toggle(at: after(60))
    #expect(timer.phase == .paused && timer.remaining(at: after(900)) == 240)
    timer.toggle(at: after(900))
    #expect(timer.remaining(at: after(1000)) == 140)
    let early = timer.tick(at: after(1139)), due = timer.tick(at: after(1140)), again = timer.tick(at: after(1141))
    #expect(!early && due && !again)
    #expect(timer.phase == .finished && timer.remaining(at: after(1200)) == 0)
    timer.toggle(at: after(1200))
    #expect(timer.phase == .ready && timer.remaining(at: after(1200)) == 300)
}

@Test func `合盖睡过去醒来已经到点`() {
    var timer = CountdownTimer(length: 60)
    timer.toggle(at: start)
    let due = timer.tick(at: after(7200))
    #expect(due && timer.phase == .finished)
}

@Test func `倒计时换时长从头来并限在三十秒到一天`() {
    var timer = CountdownTimer(length: 300)
    timer.toggle(at: start)
    timer.setLength(600)
    #expect(timer.phase == .ready && timer.length == 600)
    timer.setLength(0)
    #expect(timer.length == 30)
    timer.setLength(1e9)
    #expect(timer.length == 86400)
}

@Test func `秒表暂停不走并按段记时`() {
    var watch = Stopwatch()
    watch.toggle(at: start)
    watch.lap(at: after(10)); watch.lap(at: after(25))
    #expect(watch.laps == [10, 15])
    watch.toggle(at: after(30))
    #expect(!watch.isRunning && watch.elapsed(at: after(500)) == 30)
    watch.toggle(at: after(500))
    #expect(watch.elapsed(at: after(505)) == 35)
    watch.reset()
    #expect(watch == Stopwatch())
}

@Test func `时间写法`() {
    #expect(WidgetClockText.duration(0) == "0:00")
    #expect(WidgetClockText.duration(222) == "3:42")
    #expect(WidgetClockText.duration(3822) == "1:03:42")
    #expect(WidgetClockText.countdown(299.2) == "5:00")
    #expect(WidgetClockText.countdown(222.0000001) == "3:42")
    #expect(WidgetClockText.countdown(0) == "0:00")
}

@Test func `别的城市差几小时和今天明天`() throws {
    let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
    func zone(_ id: String) throws -> TimeZone { try #require(TimeZone(identifier: id)) }
    // 2026-12-23 16:54 北京时间
    let now = Date(timeIntervalSince1970: 1_798_016_040)
    #expect(WidgetClockText.difference(zone: try zone("America/New_York"), home: shanghai, at: now) == "今天，早 13 小时")
    #expect(WidgetClockText.difference(zone: try zone("Asia/Tokyo"), home: shanghai, at: now) == "今天，晚 1 小时")
    #expect(WidgetClockText.difference(zone: try zone("Asia/Kolkata"), home: shanghai, at: now) == "今天，早 2 小时 30 分")
    #expect(WidgetClockText.difference(zone: shanghai, home: shanghai, at: now) == "今天，时间相同")
    #expect(WidgetClockText.difference(zone: try zone("America/New_York"), home: shanghai, at: now.addingTimeInterval(-6 * 3600)) == "昨天，早 13 小时")
    #expect(WidgetClockText.difference(zone: try zone("Pacific/Auckland"), home: shanghai, at: now.addingTimeInterval(3 * 3600)) == "明天，晚 5 小时")
    let dial = WidgetClockText.dial(zone: shanghai, at: now)
    #expect(abs(dial.hour - (4 + 54.0 / 60) / 12) < 1e-9 && abs(dial.minute - 0.9) < 1e-9 && dial.isDay)
    #expect(!WidgetClockText.dial(zone: try zone("America/New_York"), at: now).isDay)
}

@Test func `往上推变响不管自然滚动开没开`() {
    #expect(VolumeScroll.step(deltaY: 1, precise: false, inverted: false) == 0.02)
    #expect(VolumeScroll.step(deltaY: -1, precise: false, inverted: true) == 0.02)
    #expect(VolumeScroll.step(deltaY: -40, precise: true, inverted: true) == 0.1)
    #expect(VolumeScroll.step(deltaY: -40, precise: true, inverted: false) == -0.1)
}

@Test("日月图标按那个城市的当地时间：6 点到 19 点是太阳")
func clockDaylight() throws {
    let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo")), midnight = Date(timeIntervalSince1970: 1_798_124_400) // 东京 12 月 25 日 0:00
    for (hour, isDay) in [(0, false), (5.98, false), (6, true), (12, true), (18.98, true), (19, false), (23.98, false)] {
        #expect(WidgetClockText.dial(zone: tokyo, at: midnight.addingTimeInterval(hour * 3600)).isDay == isDay, "\(hour) 点")
    }
    // 同一刻，洛杉矶晚 17 小时。
    #expect(!WidgetClockText.dial(zone: try #require(TimeZone(identifier: "America/Los_Angeles")), at: midnight.addingTimeInterval(12 * 3600)).isDay)
}
