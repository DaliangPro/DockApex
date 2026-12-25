import Foundation

/// 倒计时：没开始、走着、暂停、到点。按钟点算，中途合盖睡过去，醒来已经到点就是到点。
struct CountdownTimer: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case ready, running, paused, finished }
    static let shortest: TimeInterval = 30, longest: TimeInterval = 24 * 3600
    static let presets: [TimeInterval] = [1, 3, 5, 10, 15, 25, 45, 60].map { $0 * 60 }

    private(set) var length: TimeInterval
    private(set) var phase = Phase.ready
    /// 走着时到点的时刻。
    private(set) var end = Date.distantPast
    /// 暂停时还剩多久。
    private var left: TimeInterval = 0

    init(length: TimeInterval) { self.length = Self.clamp(length) }
    private static func clamp(_ value: TimeInterval) -> TimeInterval { min(longest, max(shortest, value.rounded())) }

    func remaining(at now: Date) -> TimeInterval {
        switch phase {
        case .ready: length
        case .running: max(0, min(length, end.timeIntervalSince(now)))
        case .paused: left
        case .finished: 0
        }
    }

    /// 开始、暂停、继续；到点以后按一下停铃，回到没开始。
    mutating func toggle(at now: Date) {
        switch phase {
        case .ready: end = now.addingTimeInterval(length); phase = .running
        case .running: left = remaining(at: now); phase = left > 0 ? .paused : .finished
        case .paused: end = now.addingTimeInterval(left); phase = .running
        case .finished: phase = .ready
        }
    }
    mutating func reset() { phase = .ready }
    /// 换一个时长：从头来过。
    mutating func setLength(_ value: TimeInterval) { length = Self.clamp(value); phase = .ready }
    /// 走一拍；正好到点时返回 true，只返回一次。
    mutating func tick(at now: Date) -> Bool {
        guard phase == .running, end <= now else { return false }
        phase = .finished
        return true
    }
}

/// 秒表，能记分段。
struct Stopwatch: Equatable, Sendable {
    private var started: Date?
    private var kept: TimeInterval = 0
    /// 每一段用了多久，按先后。
    private(set) var laps: [TimeInterval] = []

    var isRunning: Bool { started != nil }
    func elapsed(at now: Date) -> TimeInterval { kept + (started.map { max(0, now.timeIntervalSince($0)) } ?? 0) }
    mutating func toggle(at now: Date) {
        if started != nil { kept = elapsed(at: now); started = nil } else { started = now }
    }
    mutating func lap(at now: Date) { laps.append(max(0, elapsed(at: now) - laps.reduce(0, +))) }
    mutating func reset() { self = Stopwatch() }
}

/// 时、分、秒的写法：不满一小时写“3:42”，满一小时写“1:03:42”。
enum WidgetClockText {
    static func duration(_ seconds: Int) -> String {
        let seconds = max(0, seconds), hours = seconds / 3600, minutes = seconds / 60 % 60, rest = seconds % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }
    /// 倒计时往上取整：刚开始时写满的时长，写 0:00 时正好到点。
    static func countdown(_ left: TimeInterval) -> String { duration(wholeSeconds(left)) }
    /// 往上取整到秒；让出一毫秒，免得算时间的微小误差多进一秒。
    static func wholeSeconds(_ left: TimeInterval) -> Int { max(0, Int((left - 0.001).rounded(.up))) }

    /// 别的城市和这里差多少：“今天，早 13 小时”。早是说那边的钟比这里慢。
    static func difference(zone: TimeZone, home: TimeZone, at now: Date) -> String {
        func day(_ zone: TimeZone) -> Int { Int(((now.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: now))) / 86400).rounded(.down)) }
        let minutes = (zone.secondsFromGMT(for: now) - home.secondsFromGMT(for: now)) / 60, days = day(zone) - day(home)
        let which = days < 0 ? "昨天" : days > 0 ? "明天" : "今天"
        guard minutes != 0 else { return which + "，时间相同" }
        let hours = abs(minutes) / 60, rest = abs(minutes) % 60
        return which + "，" + (minutes < 0 ? "早 " : "晚 ") + (hours > 0 ? "\(hours) 小时" : "") + (hours > 0 && rest > 0 ? " " : "") + (rest > 0 ? "\(rest) 分" : "")
    }

    /// 一天里的位置：时针转过的圈数、分针转过的圈数，和是不是白天（6 点到 18 点）。
    static func dial(zone: TimeZone, at now: Date) -> (hour: Double, minute: Double, isDay: Bool) {
        let day = (now.timeIntervalSince1970 + Double(zone.secondsFromGMT(for: now))).truncatingRemainder(dividingBy: 86400)
        let minutes = (day / 60).rounded(.down), hour = minutes / 60
        return ((hour / 12).truncatingRemainder(dividingBy: 1), (minutes / 60).truncatingRemainder(dividingBy: 1), hour >= 6 && hour < 18)
    }
}

/// 快速控制栏上的四个圆钮：小号两行两列，中号一行。位置都按图标方块的比例算，左下为原点。
enum QuickTileGeometry {
    static func slot(at unit: CGPoint, wide: Bool) -> Int {
        let x = min(0.999, max(0, unit.x)), y = min(0.999, max(0, unit.y))
        return wide ? Int(x * 4) : (x < 0.5 ? 0 : 1) + (y < 0.5 ? 2 : 0)
    }
}

/// 滚动调音量：触控板按点数，滚轮按格数；往上推变响，不管是不是自然滚动。
enum VolumeScroll {
    static func step(deltaY: CGFloat, precise: Bool, inverted: Bool) -> Double {
        Double(inverted ? -deltaY : deltaY) * (precise ? 0.0025 : 0.02)
    }
}
