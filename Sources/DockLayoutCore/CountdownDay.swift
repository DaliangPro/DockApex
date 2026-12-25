import Foundation

/// 一个重要的日子。存年月日，不存时刻：换了时区还是那一天。
struct CountdownDay: Codable, Equatable, Identifiable, Sendable {
    /// 图标和颜色是一套，选了图标就定了颜色。
    enum Icon: String, CaseIterable, Sendable {
        case travel, birthday, show, love, exam, work, home, goal
        var symbol: String {
            switch self {
            case .travel: "airplane"
            case .birthday: "birthday.cake.fill"
            case .show: "music.note"
            case .love: "heart.fill"
            case .exam: "graduationcap.fill"
            case .work: "briefcase.fill"
            case .home: "house.fill"
            case .goal: "flag.fill"
            }
        }
        /// 没填名字时就用它。
        var title: String {
            switch self {
            case .travel: "旅行"
            case .birthday: "生日"
            case .show: "演出"
            case .love: "纪念日"
            case .exam: "考试"
            case .work: "工作"
            case .home: "搬家"
            case .goal: "目标"
            }
        }
        /// 多半每年都有。
        var isYearly: Bool { self == .birthday || self == .love }
    }

    var id = UUID()
    var name: String
    var year: Int, month: Int, day: Int
    var yearly = false
    /// 读到以后版本才有的图标时照旗子画。
    var iconName: String = Icon.goal.rawValue
    var icon: Icon { get { Icon(rawValue: iconName) ?? .goal } set { iconName = newValue.rawValue } }

    static let limit = 10
    static var calendar: Calendar { var calendar = Calendar(identifier: .gregorian); calendar.timeZone = .current; return calendar }

    /// 下一次是哪天的零点；过了的返回 nil。每年的 2 月 29 日，平年算 2 月 28 日。
    func next(at now: Date, _ calendar: Calendar = calendar) -> Date? {
        let today = calendar.startOfDay(for: now)
        func date(_ year: Int) -> Date? {
            guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)), let days = calendar.range(of: .day, in: .month, for: first) else { return nil }
            return calendar.date(from: DateComponents(year: year, month: month, day: min(day, days.count))).map(calendar.startOfDay)
        }
        guard let own = date(year) else { return nil }
        if own >= today { return own }
        guard yearly else { return nil }
        let this = calendar.component(.year, from: now)
        return [this, this + 1].lazy.compactMap(date).first { $0 >= today }
    }
    func daysLeft(at now: Date, _ calendar: Calendar = calendar) -> Int? {
        next(at: now, calendar).flatMap { calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: $0).day }
    }

    /// 还没过的，近的在前。
    static func upcoming(_ days: [CountdownDay], at now: Date, _ calendar: Calendar = calendar) -> [CountdownDay] {
        days.enumerated().compactMap { index, day in day.daysLeft(at: now, calendar).map { (left: $0, index: index, day: day) } }
            .sorted { ($0.left, $0.index) < ($1.left, $1.index) }.map(\.day)
    }
    /// 栏上显示哪个：定了的那个，没定或已经过了就是最近的。
    static func shown(_ days: [CountdownDay], pinned: String?, at now: Date, _ calendar: Calendar = calendar) -> CountdownDay? {
        let list = upcoming(days, at: now, calendar)
        return list.first { $0.id.uuidString == pinned } ?? list.first
    }

    /// “2027/01/04”，栏上只写“01/04”。
    func dateText(at now: Date, full: Bool, _ calendar: Calendar = calendar) -> String {
        guard let next = next(at: now, calendar) else { return "" }
        let parts = calendar.dateComponents([.year, .month, .day], from: next)
        let short = String(format: "%02d/%02d", parts.month ?? 0, parts.day ?? 0)
        return full ? "\(parts.year ?? 0)/" + short : short
    }

    /// 选日期用的一页：这个月的 1 号落在第几格（每行七格），共几天。
    static func grid(year: Int, month: Int, firstWeekday: Int, _ calendar: Calendar = calendar) -> (lead: Int, count: Int) {
        guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)), let days = calendar.range(of: .day, in: .month, for: first) else { return (0, 30) }
        return ((calendar.component(.weekday, from: first) - firstWeekday + 7) % 7, days.count)
    }
}
