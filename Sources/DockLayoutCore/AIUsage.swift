import Foundation

/// 能看用量的四家。
enum AIService: String, CaseIterable, Sendable {
    case claude, codex, grok, antigravity

    var name: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .grok: "Grok"
        case .antigravity: "Antigravity"
        }
    }
}

/// 一个限额窗口用了多少。
struct AIUsageWindow: Equatable, Sendable {
    /// 只管一部分模型时的名称（Gemini、Claude、Sonnet）；nil 为管全部用量。
    var scope: String?
    var minutes: Int
    /// 已经用了的比例，0 到 1。
    var used: Double
    var resetsAt: Date?

    /// “5h”“7d”“Gemini · 5h”。
    var label: String {
        let length = minutes >= 1440 ? "\(minutes / 1440)d" : minutes >= 60 ? "\(minutes / 60)h" : "\(minutes)m"
        return scope.map { "\($0) · \(length)" } ?? length
    }
    /// 选定看这个额度时存的写法：“300”“Gemini:300”。
    var id: String { (scope.map { $0 + ":" } ?? "") + "\(minutes)" }
    /// “5 小时”“Gemini 7 天”。
    var title: String {
        let length = minutes >= 1440 ? "\(minutes / 1440) 天" : minutes >= 60 ? "\(minutes / 60) 小时" : "\(minutes) 分钟"
        return scope.map { "\($0) \(length)" } ?? length
    }
    /// 选定的额度这家现在没给出时，照存下的写法说出是哪个。
    static func title(id: String) -> String {
        let parts = id.split(separator: ":"), minutes = parts.last.flatMap { Int($0) } ?? 0
        return AIUsageWindow(scope: parts.count > 1 ? parts.dropLast().joined(separator: ":") : nil, minutes: minutes, used: 0).title
    }
    var percent: Int { Int((used * 100).rounded()) }
}

/// 一家的用量。
struct AIUsageReading: Equatable, Sendable {
    var plan: String?
    var windows: [AIUsageWindow]
    /// 这些数字是什么时候的。
    var date: Date

    /// 还没恢复的窗口：过了恢复时间，旧数字就不作数了。
    func current(at now: Date) -> [AIUsageWindow] { windows.filter { $0.resetsAt.map { $0 > now } ?? true } }
}

/// 栏上看谁：四家随意勾选，至少一家；也可以只显示勾选的里面用得最多的那家。
/// 存成一个词：nil 是“四家里用得最多的”，"all" 是四家都看，"claude,codex" 是勾了这两家，前面加 "top:" 是只显示其中用得最多的。读不懂的按 nil 算。
struct AIUsageChoice: Equatable, Sendable {
    private(set) var services: Set<AIService>
    var leadingOnly: Bool

    init(_ services: Set<AIService> = Set(AIService.allCases), leadingOnly: Bool = false) {
        self.services = services; self.leadingOnly = leadingOnly && services.count > 1
    }
    init(_ stored: String?) {
        let top = stored?.hasPrefix("top:") == true, names = (stored ?? "").dropFirst(top ? 4 : 0)
        let named = Set(names.split(separator: ",").compactMap { AIService(rawValue: String($0)) })
        self = names == "all" ? Self(leadingOnly: top) : named.isEmpty ? Self(leadingOnly: true) : Self(named, leadingOnly: top)
    }
    var stored: String? {
        let all = services.count == AIService.allCases.count
        if all { return leadingOnly ? nil : "all" }
        return (leadingOnly ? "top:" : "") + AIService.allCases.filter(services.contains).map(\.rawValue).joined(separator: ",")
    }

    /// 可以勾的几家：装了的；勾着的都没装时把它们也列出来，看得出选的是谁。还没问完时四家都列。
    func options(_ installed: [AIService]) -> [AIService] {
        guard !installed.isEmpty else { return AIService.allCases }
        return services.isDisjoint(with: installed) ? AIService.allCases.filter { installed.contains($0) || services.contains($0) } : installed
    }
    /// 勾上或去掉一家；只剩这一家时去不掉，返回 nil。列出来的都勾上就是“全部”，以后新装的也算在内。
    func toggled(_ service: AIService, among options: [AIService]) -> AIUsageChoice? {
        var next = services.intersection(options)
        if next.remove(service) == nil { next.insert(service) }
        guard !next.isEmpty else { return nil }
        return AIUsageChoice(next.count > 1 && next.count == options.count ? Set(AIService.allCases) : next, leadingOnly: leadingOnly)
    }
    /// 在面板里点了这一家的某个额度：几家并排时加上它、别家不动，只看一家或只显示最多的时就换成只看它。
    func showing(_ service: AIService) -> AIUsageChoice {
        leadingOnly || services.count == 1 ? AIUsageChoice([service]) : AIUsageChoice(services.union([service]))
    }
    /// 再放一个时看谁：先挑栏上还没有的那家，再挑没有单独放的，都有了就从第一家开始。
    static func another(shown: [Set<AIService>], among options: [AIService]) -> AIUsageChoice {
        let service = options.first { one in !shown.contains { $0.contains(one) } } ?? options.first { !shown.contains([$0]) } ?? options.first ?? .claude
        return AIUsageChoice([service])
    }
}

/// 在面板里点一行之前，栏上看哪几家、各家选定看哪个额度（同 ShelfModule 的 display、usageWindows）。
struct AIUsageBefore: Codable, Equatable, Sendable {
    var display: String?
    var windows: [String: String]?
}

extension ShelfModule {
    /// 选定一家看哪个额度，nil 为用得最多的；不改看哪几家。
    mutating func setUsageWindow(_ window: String?, of service: AIService) {
        func set(_ windows: inout [String: String]?) {
            var next = windows ?? [:]; next[service.rawValue] = window
            windows = next.isEmpty ? nil : next
        }
        set(&usageWindows)
        // 取消固定时还原的是点之前的样子，这次选的也要算进去。
        if usageBefore != nil { set(&usageBefore!.windows) }
    }
    /// 勾选看哪几家；这是明确选的，以前点行换过的不再还原。
    mutating func setUsageChoice(_ choice: AIUsageChoice) { display = choice.stored; usageBefore = nil }

    /// 在面板里点了一行：栏上就看它。连着点几行，记着的仍是第一次点之前的样子。
    mutating func pinUsage(_ window: String, of service: AIService) {
        let now = AIUsageChoice(display), next = now.showing(service)
        if next != now {
            if usageBefore == nil { usageBefore = AIUsageBefore(display: display, windows: usageWindows) }
            display = next.stored
            if next == AIUsageChoice(usageBefore?.display) { usageBefore = nil }
        }
        var windows = usageWindows ?? [:]; windows[service.rawValue] = window
        usageWindows = windows
    }
    /// 再点一下取消：这一家不再固定，看哪几家回到点之前。
    mutating func unpinUsage(of service: AIService) {
        setUsageWindow(nil, of: service)
        guard let before = usageBefore else { return }
        let original = AIUsageChoice(before.display)
        if original.leadingOnly || original.services.count == 1 {
            // 点的时候是整个换成只看它的，整个换回来。
            display = before.display; usageWindows = before.windows; usageBefore = nil
        } else if !original.services.contains(service) {
            // 几家并排时是把它加进来的，只去掉它，别家不动。
            let rest = AIUsageChoice(AIUsageChoice(display).services.subtracting([service]))
            display = rest.stored
            if rest == original { usageBefore = nil }
        }
    }
}

enum AIUsage {
    /// 用到多少算快用完。
    static let hot = 0.85

    /// 栏上显示哪一家：用得最多的那个窗口；一样多时取管得更久的。picked 是各家选定的额度（见 ShelfModule.usageWindows），选了的只看那一个。
    static func leading(_ readings: [AIService: AIUsageReading], picked: [String: String] = [:], at now: Date) -> (service: AIService, window: AIUsageWindow)? {
        AIService.allCases.flatMap { service in (readings[service]?.current(at: now) ?? []).map { (service: service, window: $0) } }
            .filter { picked[$0.service.rawValue].map { [id = $0.window.id] in $0 == id } ?? true }
            .reduce(nil) { best, next in
                guard let best else { return next }
                return (next.window.used, next.window.minutes) > (best.window.used, best.window.minutes) ? next : best
            }
    }

    private static func parts(until date: Date, from now: Date) -> (days: Int, hours: Int, minutes: Int) {
        let minutes = max(1, Int((date.timeIntervalSince(now) / 60).rounded(.up)))
        return (minutes / 1440, minutes % 1440 / 60, minutes % 60)
    }

    /// 栏上的恢复时间：“2天4小时”“3小时20分”“12分钟”。
    static func remaining(until date: Date, from now: Date) -> String {
        let left = parts(until: date, from: now)
        if left.days > 0 { return left.hours > 0 ? "\(left.days)天\(left.hours)小时" : "\(left.days)天" }
        if left.hours > 0 { return left.minutes > 0 ? "\(left.hours)小时\(left.minutes)分" : "\(left.hours)小时" }
        return "\(left.minutes)分钟"
    }

    /// 面板里的恢复时间：“3d 4h”“2h 41m”“12m”。
    static func shortRemaining(until date: Date, from now: Date) -> String {
        let left = parts(until: date, from: now)
        if left.days > 0 { return left.hours > 0 ? "\(left.days)d \(left.hours)h" : "\(left.days)d" }
        if left.hours > 0 { return left.minutes > 0 ? "\(left.hours)h \(left.minutes)m" : "\(left.hours)h" }
        return "\(left.minutes)m"
    }

    /// “刚刚”“12 分钟前”“3 小时前”“2 天前”。
    static func age(of date: Date, at now: Date) -> String {
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "刚刚" }
        return minutes < 60 ? "\(minutes) 分钟前" : minutes < 1440 ? "\(minutes / 60) 小时前" : "\(minutes / 1440) 天前"
    }
}

/// 读懂各家官方命令行给出的用量。只认得出的才用，格式变了就当作没读到，不猜。
enum AIUsageParser {
    /// Claude：`claude -p /usage` 的文字，“Current week (all models): 23% used · resets Dec 26, 5pm (Asia/Shanghai)”。
    static func claude(_ text: String, now: Date) -> AIUsageReading? {
        let windows = text.split(whereSeparator: \.isNewline).compactMap { line -> AIUsageWindow? in
            guard let match = line.firstMatch(of: /^\s*Current (session|week)(?: \(([^)]+)\))?: (\d+)% used(?: · resets (.+))?$/),
                  let used = Double(match.3) else { return nil }
            let isWeek = match.1 == "week"
            let scope = match.2.flatMap { $0 == "all models" ? nil : $0.replacing(" only", with: "") }
            return AIUsageWindow(scope: scope.map { String($0) }, minutes: isWeek ? 10080 : 300, used: used / 100,
                                 resetsAt: match.4.flatMap { claudeDate(String($0), now: now) })
        }
        return windows.isEmpty ? nil : AIUsageReading(plan: nil, windows: windows, date: now)
    }

    /// `claude auth status` 里的套餐名，只取这一项。
    static func claudePlan(_ data: Data) -> String? {
        struct Status: Decodable { var subscriptionType: String? }
        guard let name = (try? JSONDecoder().decode(Status.self, from: data))?.subscriptionType, !name.isEmpty else { return nil }
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    /// “Dec 26, 5:29pm (Asia/Shanghai)”“3pm (Asia/Shanghai)”“Jan 2, 2027, 9am (UTC)”。没写年份或日期的取往后最近的那一次。
    static func claudeDate(_ text: String, now: Date) -> Date? {
        guard let match = text.firstMatch(of: /^(.+?)(?: \(([^)]+)\))?$/) else { return nil }
        let zone = match.2.flatMap { TimeZone(identifier: String($0)) } ?? .current
        let body = String(match.1).replacing(" at ", with: ", ")
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = calendar; formatter.timeZone = zone
        for format in ["MMM d, yyyy, h:mma", "MMM d, yyyy, ha", "MMM d, h:mma", "MMM d, ha", "h:mma", "ha"] {
            formatter.dateFormat = format
            guard let parsed = formatter.date(from: body) else { continue }
            if format.contains("yyyy") { return parsed }
            let wanted = calendar.dateComponents(format.contains("MMM") ? [.month, .day, .hour, .minute] : [.hour, .minute], from: parsed)
            // 恢复时间刚过一会儿也算这一次，不推到下一年或下一天。
            return calendar.nextDate(after: now.addingTimeInterval(-3600), matching: wanted, matchingPolicy: .nextTime)
        }
        return nil
    }

    /// Codex：`codex app-server` 对 account/rateLimits/read 的回答，一行一条 JSON。
    static func codex(_ text: String, now: Date) -> AIUsageReading? {
        struct Answer: Decodable {
            struct Window: Decodable { var usedPercent: Double; var windowDurationMins: Int?; var resetsAt: Double? }
            struct Limits: Decodable { var primary: Window?; var secondary: Window?; var planType: String? }
            struct Result: Decodable { var rateLimits: Limits }
            var id: Int?; var result: Result
        }
        guard let limits = text.split(whereSeparator: \.isNewline).lazy
            .compactMap({ try? JSONDecoder().decode(Answer.self, from: Data($0.utf8)) }).first?.result.rateLimits else { return nil }
        let windows = [limits.primary, limits.secondary].compactMap { window -> AIUsageWindow? in
            guard let window, let minutes = window.windowDurationMins else { return nil }
            return AIUsageWindow(minutes: minutes, used: window.usedPercent / 100, resetsAt: window.resetsAt.map(Date.init(timeIntervalSince1970:)))
        }.sorted { $0.minutes < $1.minutes }
        return windows.isEmpty ? nil : AIUsageReading(plan: limits.planType?.capitalized, windows: windows, date: now)
    }

    /// Antigravity：`agy usage --json`。给的是剩下多少，按模型分组。
    static func antigravity(_ data: Data, now: Date) -> AIUsageReading? {
        struct Answer: Decodable {
            struct Bucket: Decodable { var window: String; var remaining_fraction: Double?; var reset_time: String? }
            struct Group: Decodable { var name: String; var buckets: [Bucket] }
            struct Usage: Decodable { var groups: [Group] }
            struct Command: Decodable { var data: Usage }
            var command: Command
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return nil }
        let windows = answer.command.data.groups.flatMap { group in
            group.buckets.compactMap { bucket -> AIUsageWindow? in
                guard let left = bucket.remaining_fraction, let minutes = minutes(bucket.window) else { return nil }
                return AIUsageWindow(scope: group.name.split(separator: " ").first.map(String.init), minutes: minutes,
                                     used: min(1, max(0, 1 - left)), resetsAt: bucket.reset_time.flatMap(isoDate))
            }.sorted { $0.minutes < $1.minutes }
        }
        return windows.isEmpty ? nil : AIUsageReading(plan: nil, windows: windows, date: now)
    }

    private static func minutes(_ window: String) -> Int? {
        if window == "weekly" { return 10080 }
        guard let match = window.wholeMatch(of: /(\d+)([hd])/), let count = Int(match.1) else { return nil }
        return count * (match.2 == "h" ? 60 : 1440)
    }

    /// Grok：命令行自己的运行日志里最近一次记下的额度，用 Grok 时才会更新。新的一周还没怎么用时没有百分比，按 0 算。
    static func grok(_ log: String) -> AIUsageReading? {
        struct Line: Decodable {
            struct Config: Decodable { var creditUsagePercent: Double?; var billingPeriodStart: String?; var billingPeriodEnd: String }
            struct Context: Decodable { var config: Config; var subscriptionTier: String? }
            var ts: String; var ctx: Context
        }
        for line in log.split(whereSeparator: \.isNewline).reversed() where line.contains("billingPeriodEnd") {
            guard let entry = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)),
                  let date = isoDate(entry.ts), let end = isoDate(entry.ctx.config.billingPeriodEnd) else { continue }
            let start = entry.ctx.config.billingPeriodStart.flatMap(isoDate)
            let minutes = start.map { Int((end.timeIntervalSince($0) / 60).rounded()) } ?? 10080
            return AIUsageReading(plan: entry.ctx.subscriptionTier, windows: [
                AIUsageWindow(minutes: minutes, used: (entry.ctx.config.creditUsagePercent ?? 0) / 100, resetsAt: end)], date: date)
        }
        return nil
    }

    static func isoDate(_ text: String) -> Date? {
        // 系统的解析只认三位小数，日志里有六位的：小数直接去掉。
        try? Date(text.replacing(/\.\d+/, with: ""), strategy: .iso8601)
    }
}
