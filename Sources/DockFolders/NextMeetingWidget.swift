import AppKit
import EventKit

/// 今天：下一场会议和到期的待办。读系统日历（EventKit），栏上是日期和接下来的会（见 DayTile），会前 30 分钟起倒数，会前 1 分钟起有会议链接时变绿，点一下直接进会。
/// 小号只有日期，会议名称靠悬停提示。日历权限在用户添加这个小组件时才请求，只读日程，不修改日历。
/// 待办来自系统“提醒事项”，只列今天到期和逾期的；权限在面板里点“显示待办”时才请求，只在用户点圆圈时把那一条标成完成。
@MainActor
final class NextMeetingWidget: DockWidget {
    var module: ShelfModule
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?

    /// 会前多久开始倒数。
    static let nearWindow: TimeInterval = 30 * 60
    /// 会议开始后多久内仍算“下一场”（迟到的人还要进会）。
    static let lateWindow: TimeInterval = 10 * 60

    private var store = EKEventStore()
    private var events: [EKEvent] = []
    private var timer: Timer?
    private var storeObserver: NSObjectProtocol?
    private var shownKey = ""
    /// 日程是哪一天读的：过了零点重新读，不等日历自己变。
    private var loadedDay = ""
    private weak var panelView: NextMeetingPanelView?
    private var todos: [Todo] = []
    /// 面板开着时刚勾掉的：划掉但留在原处，点错了再点一下就恢复；面板收起后才消失。
    private var finished: [Todo] = []
    private var todoGeneration = 0

    struct Todo: Sendable, Equatable {
        var id: String
        var title: String
        var due: Date
        /// 提醒事项里只定了日期、没定钟点的不显示时间。
        var hasTime: Bool
        var color: NSColor
    }

    init(module: ShelfModule) {
        self.module = module
        observeStore()
        switch EKEventStore.authorizationStatus(for: .event) {
        case .notDetermined: requestAccess()
        default: reload()
        }
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    deinit { MainActor.assumeIsolated { timer?.invalidate() } }

    private func observeStore() {
        if let storeObserver { NotificationCenter.default.removeObserver(storeObserver) }
        storeObserver = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    private func requestAccess() {
        store.requestFullAccessToEvents { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                // 授权后换一个新的日历库，旧的那个可能还停在无权限的状态。
                self.store = EKEventStore()
                self.observeStore()
                self.reload()
            }
        }
    }

    static var hasAccess: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    private func reload() {
        loadedDay = Self.dayKey()
        if Self.hasAccess {
            let calendar = Calendar.current
            let now = Date()
            let end = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(172_800)
            let predicate = store.predicateForEvents(withStart: now.addingTimeInterval(-4 * 3600), end: end, calendars: nil)
            events = store.events(matching: predicate)
                .filter { !$0.isAllDay && !Self.declined($0) }
                .sorted { $0.startDate < $1.startDate }
        } else {
            events = []
        }
        shownKey = ""
        tick()
        reloadTodos()
    }

    // MARK: 待办

    static var hasTodoAccess: Bool { EKEventStore.authorizationStatus(for: .reminder) == .fullAccess }

    private func reloadTodos() {
        guard Self.hasTodoAccess else { return }
        todoGeneration += 1
        let token = todoGeneration, calendar = Calendar.current
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: Date())) ?? Date()
        Self.fetchTodos(store, before: end) { [weak self] found in
            Task { @MainActor in
                guard let self, token == self.todoGeneration, found != self.todos else { return }
                self.todos = found; self.shownKey = ""; self.tick()
            }
        }
    }

    /// 回调在提醒事项自己的队列上，不能带主线程隔离。
    nonisolated private static func fetchTodos(_ store: EKEventStore, before end: Date, then: @escaping @Sendable ([Todo]) -> Void) {
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: end.addingTimeInterval(-1), calendars: nil)
        store.fetchReminders(matching: predicate) { reminders in
            then((reminders ?? []).compactMap { reminder -> Todo? in
                guard let parts = reminder.dueDateComponents, let due = Calendar.current.date(from: parts), due < end else { return nil }
                return Todo(id: reminder.calendarItemIdentifier, title: reminder.title ?? "", due: due, hasTime: parts.hour != nil, color: reminder.calendar?.color ?? .systemBlue)
            }.sorted { ($0.due, $0.title) < ($1.due, $1.title) })
        }
    }

    private func requestTodoAccess() {
        store.requestFullAccessToReminders { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.store = EKEventStore(); self.observeStore(); self.reload()
            }
        }
    }

    private func toggle(_ todo: Todo) {
        guard let reminder = store.calendarItem(withIdentifier: todo.id) as? EKReminder else { reloadTodos(); return }
        let done = !finished.contains { $0.id == todo.id }
        reminder.isCompleted = done
        do { try store.save(reminder, commit: true) } catch {
            store.reset(); reloadTodos()
            ShelfAppActions.showError(title: "“\(todo.title)”没有改成", message: error.localizedDescription); return
        }
        if done { finished.append(todo); todos.removeAll { $0.id == todo.id } }
        else { finished.removeAll { $0.id == todo.id }; todos.append(todo); todos.sort { ($0.due, $0.title) < ($1.due, $1.title) } }
        shownKey = ""; tick()
    }

    func panelVisibilityChanged(_ visible: Bool) {
        if visible { reloadTodos() } else if !finished.isEmpty { finished = []; reloadTodos() }
    }

    private static func declined(_ event: EKEvent) -> Bool {
        event.attendees?.first(where: \.isCurrentUser)?.participantStatus == .declined
    }

    /// 栏上显示的内容按分钟变化；只有变了才重画。
    private func tick() {
        if loadedDay != Self.dayKey() { reload(); return }
        let key = stateKey()
        guard key != shownKey else { return }
        shownKey = key
        onContentChange?()
        if let panelView { panelView.update(state: state()); onPanelContentChange?() }
    }

    // MARK: 状态

    enum Phase {
        case noAccess
        case none(tomorrow: EKEvent?)
        case upcoming(EKEvent, seconds: TimeInterval)
        case now(EKEvent, link: URL?)
    }

    struct State {
        var phase: Phase
        var today: [EKEvent]
        var next: EKEvent?
        /// 今天到期和逾期、还没完成的。
        var todos: [Todo] = []
        var finished: [Todo] = []
        /// 还没问过提醒事项的权限：面板里给出“显示待办”。
        var canAskTodos = false
    }

    func state(at now: Date = Date()) -> State {
        var state = meetingState(at: now)
        state.todos = todos; state.finished = finished
        state.canAskTodos = EKEventStore.authorizationStatus(for: .reminder) == .notDetermined
        return state
    }

    private func meetingState(at now: Date) -> State {
        guard Self.hasAccess else { return State(phase: .noAccess, today: [], next: nil) }
        let calendar = Calendar.current
        let active = events.filter { $0.endDate > now }
        let today = active.filter { calendar.isDate($0.startDate, inSameDayAs: now) || $0.startDate < now }
        guard let next = today.first(where: { $0.startDate.addingTimeInterval(Self.lateWindow) > now }) else {
            let tomorrow = events.first { calendar.isDate($0.startDate, inSameDayAs: calendar.date(byAdding: .day, value: 1, to: now) ?? now) }
            return State(phase: .none(tomorrow: tomorrow), today: today, next: nil)
        }
        let seconds = next.startDate.timeIntervalSince(now)
        let phase: Phase = seconds <= 60 ? .now(next, link: Self.meetingLink(next)) : .upcoming(next, seconds: seconds)
        return State(phase: phase, today: today, next: next)
    }

    /// 每 5 分钟重画一次，开完的会从栏上去掉。
    private func stateKey() -> String { meetingKey() + "|\(Int(Date().timeIntervalSinceReferenceDate / 300))" + "|\(todos.count)|\(finished.count)" }

    private func meetingKey() -> String {
        switch meetingState(at: Date()).phase {
        case .noAccess: return "noAccess"
        case .none(let tomorrow): return "none|\(tomorrow?.eventIdentifier ?? "")|\(tomorrow.map { Self.time($0.startDate) } ?? "")|\(Self.dayKey())"
        case .upcoming(let event, let seconds):
            return "up|\(event.eventIdentifier ?? "")|\(event.title ?? "")|\(Self.countdown(seconds).value)|\(Self.countdown(seconds).unit)"
        case .now(let event, let link): return "now|\(event.eventIdentifier ?? "")|\(event.title ?? "")|\(link != nil)"
        }
    }

    private static func dayKey() -> String { String(Calendar.current.ordinality(of: .day, in: .era, for: Date()) ?? 0) }

    /// 剩余时间：一小时内按分钟（向上取整），再久按小时。
    static func countdown(_ seconds: TimeInterval) -> (value: String, unit: String) {
        let minutes = Int((seconds / 60).rounded(.up))
        return minutes < 60 ? ("\(max(1, minutes))", "分钟") : ("\(minutes / 60)", "小时")
    }

    static func time(_ date: Date) -> String {
        let formatter = DateFormatter(); formatter.dateFormat = "H:mm"
        return formatter.string(from: date)
    }

    // MARK: 会议链接

    /// 常见视频会议的网址（只认这些，免得把日程里的文档链接当成会议）和显示名。
    private static let providers: [(host: String, name: String)] = [
        ("meeting.tencent.com", "腾讯会议"), ("voovmeeting.com", "VooV"), ("vc.feishu.cn", "飞书"), ("feishu.cn", "飞书"),
        ("larksuite.com", "Lark"), ("dingtalk.com", "钉钉"), ("zoom.us", "Zoom"), ("zoom.com", "Zoom"),
        ("teams.microsoft.com", "Teams"), ("teams.live.com", "Teams"), ("meet.google.com", "Google Meet"),
        ("webex.com", "Webex"), ("facetime.apple.com", "FaceTime"), ("whereby.com", "Whereby"),
    ]

    static func meetingLink(_ event: EKEvent) -> URL? {
        var candidates: [URL] = []
        if let url = event.url { candidates.append(url) }
        let text = [event.location, event.notes].compactMap { $0 }.joined(separator: "\n")
        if !text.isEmpty, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            candidates += detector.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap(\.url)
        }
        return candidates.first { provider(for: $0) != nil }
    }

    static func provider(for url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        return providers.first { host == $0.host || host.hasSuffix("." + $0.host) }?.name
    }

    // MARK: DockWidget

    var summary: String {
        switch state().phase {
        case .noAccess: return "今天：需要日历权限"
        case .none(let tomorrow): return "今天：没有会议了" + (todos.isEmpty ? tomorrow.map { "，明天 \(Self.time($0.startDate))" } ?? "" : "，\(todos.count) 项待办")
        case .upcoming(let event, let seconds):
            let left = Self.countdown(seconds)
            return "今天：\(event.title ?? "未命名")，\(left.value) \(left.unit)后"
        case .now(let event, let link): return "今天：\(event.title ?? "未命名")，现在" + (link == nil ? "" : "，点按加入")
        }
    }

    var panelWidth: CGFloat? { 270 }

    func activate(unit: CGPoint?, span: Int) -> Bool {
        if case .now(_, let link?) = state().phase, unit != nil {
            NSWorkspace.shared.open(link)
            return false
        }
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined { requestAccess() }
        return true
    }

    func makePanelContent(width: CGFloat) -> NSView? {
        let view = NextMeetingPanelView(width: width, state: state())
        view.onToggle = { [weak self] in self?.toggle($0) }
        view.onAskTodos = { [weak self] in self?.requestTodoAccess() }
        panelView = view
        return view
    }

    func menuItems() -> [NSMenuItem] {
        [ShelfMenuItem("打开日历") { Self.openCalendar() }, ShelfMenuItem("打开提醒事项") { Self.openReminders() }]
    }

    static func openCalendar() { open("com.apple.iCal") }
    static func openReminders() { open("com.apple.reminders") }
    private static func open(_ identifier: String) {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        }
    }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: 栏上的样子

    func draw(in rect: CGRect, span: Int, base: CGFloat) {
        let now = Date()
        DayTile.draw(face(at: now), in: rect, span: span)
    }

    private func face(at now: Date) -> DayTile.Face {
        let state = state(at: now)
        var face = DayTile.Face(weekday: DayTile.weekday(now), day: Calendar.current.component(.day, from: now))
        func event(_ event: EKEvent) -> DayTile.Event { .init(title: event.title ?? "未命名", time: Self.time(event.startDate), color: event.calendar?.color ?? .systemBlue) }
        switch state.phase {
        case .now(let next, let link): face.near = link == nil ? .started : .join; face.events = [event(next)]
        case .upcoming(let next, let seconds) where seconds <= Self.nearWindow: face.near = .soon(minutes: max(1, Int((seconds / 60).rounded(.up)))); face.events = [event(next)]
        case .noAccess: face.empty = "看不到日历"; face.note = "点一下授权"
        case .none(let tomorrow) where state.today.isEmpty:
            face.empty = "没有会了"
            face.note = todos.isEmpty ? tomorrow.map { "明天 \(Self.time($0.startDate))" } : "\(todos.count) 项待办"
        default: face.events = state.today.map(event)
        }
        return face
    }
}

/// “今天”在栏上的样子：小号是星期和几号，中号右边再列接下来的两场。快开会时只留那一场，写着还有几分钟；能加入时变绿。
@MainActor
enum DayTile {
    struct Event { var title: String, time: String, color: NSColor }
    enum Near { case soon(minutes: Int), started, join }
    struct Face {
        var weekday: String, day: Int
        var events: [Event] = []
        var near: Near?
        /// 没有会时写的两行。
        var empty = "", note: String?
    }
    static let sample = Face(weekday: "周四", day: 24, events: [Event(title: "评审会", time: "11:00", color: .systemOrange), Event(title: "选题会", time: "14:30", color: .systemPurple)])

    static func weekday(_ date: Date) -> String { ["周日", "周一", "周二", "周三", "周四", "周五", "周六"][Calendar.current.component(.weekday, from: date) - 1] }

    private static let orange = [DockWidgetTile.rgb(0xFFB340), DockWidgetTile.rgb(0xFF8A0A)], green = [DockWidgetTile.rgb(0x4FD67A), DockWidgetTile.rgb(0x1FA650)]

    static func draw(_ face: Face, in rect: CGRect, span: Int) {
        typealias Tile = DockWidgetTile
        if span == 1, let near = face.near { draw(near, in: rect); return }
        Tile.flat(in: rect, fill: Tile.paper(dark: DockWidgetDrawing.isDark)) { context, box, dark in
            let ink = Tile.ink(dark: dark), faint = Tile.faint(dark: dark), x: CGFloat = span == 1 ? box.midX : 16.4
            Tile.text(context, face.weekday, 5.4, .bold, Tile.rgb(dark ? 0xFF5B52 : 0xF0352B), x: x, y: 24.6, anchor: 0.5)
            Tile.text(context, "\(face.day)", span == 1 ? 18 : 17, .medium, ink, x: x, y: 8.6, anchor: 0.5, digits: true)
            guard span > 1 else { return }
            let bar: CGFloat = 30.8, left: CGFloat = 34.2, right = box.maxX - 3.6
            @MainActor func stripe(_ color: NSColor, _ y: CGFloat, _ height: CGFloat) {
                context.addPath(Tile.rounded(CGRect(x: bar, y: y, width: 1.7, height: height), 0.85)); context.setFillColor(color.cgColor); context.fillPath()
            }
            guard let first = face.events.first else {
                Tile.text(context, face.empty, 6.4, .semibold, ink, x: left - 1.6, y: face.note == nil ? 16.2 : 19.6, limit: right - left + 1.6)
                if let note = face.note { Tile.text(context, note, 5.2, .medium, faint, x: left - 1.6, y: 11.6, limit: right - left + 1.6) }
                return
            }
            if face.near != nil || face.events.count == 1 {
                stripe(first.color, 10.2, 16.6)
                Tile.text(context, first.title, 6.6, .semibold, ink, x: left, y: 20.4, limit: right - left)
                switch face.near {
                case .soon(let minutes): Tile.text(context, "\(minutes) 分钟后", 5.6, .bold, orange[1], x: left, y: 11.8)
                case .started: Tile.text(context, "现在", 5.6, .bold, orange[1], x: left, y: 11.8)
                case .join:
                    let pill = CGRect(x: left, y: 9.4, width: 21, height: 8.6)
                    context.saveGState(); context.addPath(Tile.rounded(pill, 4.3)); context.clip()
                    Tile.gradient(context, Tile.stops(green), from: pill.maxY, to: pill.minY); context.restoreGState()
                    Tile.glyph(context, "video.fill", 4.6, CGPoint(x: pill.minX + 5.6, y: pill.midY), .white)
                    Tile.text(context, "加入", 4.8, .bold, .white, x: pill.minX + 9.4, y: pill.midY - 1.7)
                case nil: Tile.text(context, first.time, 5.4, .medium, faint, x: left, y: 11.8, digits: true)
                }
                return
            }
            for (event, y) in zip(face.events, [CGFloat(19.8), 9]) {
                stripe(event.color, y, 8)
                Tile.text(context, event.time, 4.6, .medium, faint, x: right, y: y + 2.2, anchor: 1, digits: true)
                Tile.text(context, event.title, 5.8, .semibold, ink, x: left, y: y + 2, limit: right - left - Tile.width(event.time, 4.6, .medium, digits: true) - 1.4)
            }
        }
    }

    /// 小号快开会时：整块变色，写还有几分钟；能加入时变绿。
    private static func draw(_ near: Near, in rect: CGRect) {
        typealias Tile = DockWidgetTile
        var colors = orange
        if case .join = near { colors = green }
        Tile.flat(in: rect, fill: colors) { context, box, _ in
            switch near {
            case .soon(let minutes):
                Tile.text(context, "\(minutes)", 15, .bold, .white, x: box.midX, y: 15.4, anchor: 0.5, digits: true)
                Tile.text(context, "分钟后", 5.4, .bold, .white, x: box.midX, y: 8, anchor: 0.5)
            case .started: Tile.text(context, "现在", 9.4, .bold, .white, x: box.midX, y: 15.1, anchor: 0.5)
            case .join:
                Tile.glyph(context, "video.fill", 12, CGPoint(x: box.midX, y: 22.2), .white)
                Tile.text(context, "加入", 6.4, .bold, .white, x: box.midX, y: 8, anchor: 0.5)
            }
        }
    }
}

/// “今天”的展开面板：标题行（今天、日期），下一场和“加入会议”，今天剩下的日程，待办，底部“打开日历”。
/// 没有日历权限时说明原因，按钮直接带到系统设置的日历权限页。自绘、手动排版，高度可算。
@MainActor
final class NextMeetingPanelView: GlassCanvasView {
    private static let titleHeight: CGFloat = 22
    private static let rowHeight: CGFloat = 22
    private static let buttonHeight: CGFloat = 28
    private static let gap: CGFloat = 10
    private static let footerHeight: CGFloat = 22
    private let width: CGFloat
    private var state: NextMeetingWidget.State
    /// closes：点了以后收起面板；勾待办时不收。
    private var buttons: [(rect: CGRect, closes: Bool, action: () -> Void)] = []
    var onToggle: ((NextMeetingWidget.Todo) -> Void)?
    var onAskTodos: (() -> Void)?
    private var hovered: CGRect?

    init(width: CGFloat, state: NextMeetingWidget.State) {
        self.width = width; self.state = state
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 100))
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    override var isFlipped: Bool { true }

    func update(state: NextMeetingWidget.State) { self.state = state; needsDisplay = true }

    private var link: URL? { state.next.flatMap(NextMeetingWidget.meetingLink) }
    private var rest: [EKEvent] { state.today.filter { $0 !== state.next && $0.startDate > (state.next?.startDate ?? Date()) } }

    /// 刚勾掉的留在原来的位置。
    private var shownTodos: ArraySlice<NextMeetingWidget.Todo> { (state.todos + state.finished).sorted { ($0.due, $0.title) < ($1.due, $1.title) }.prefix(8) }
    private func isDone(_ todo: NextMeetingWidget.Todo) -> Bool { state.finished.contains { $0.id == todo.id } }

    override var fittingSize: NSSize {
        var height = Self.titleHeight + 6
        if case .noAccess = state.phase {
            height += 88 + Self.gap + Self.buttonHeight
            return NSSize(width: width, height: height)
        }
        if state.next != nil {
            height += 12 + 20 + 16 + (link != nil ? 8 + Self.buttonHeight : 0) + 12
        } else {
            height += 44
        }
        if !rest.isEmpty { height += 6 + Self.rowHeight * CGFloat(min(rest.count, 6)) }
        if !shownTodos.isEmpty { height += Self.gap + 18 + Self.rowHeight * CGFloat(shownTodos.count) }
        return NSSize(width: width, height: height + Self.gap + Self.footerHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let rect = buttons.first { $0.rect.contains(point) }?.rect
        if rect != hovered { hovered = rect; needsDisplay = true }
    }
    override func mouseExited(with event: NSEvent) { if hovered != nil { hovered = nil; needsDisplay = true } }
    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let button = buttons.first(where: { $0.rect.contains(point) }) else { return }
        button.action()
        if button.closes { closeWidgetPanel() }
    }

    override func draw(_ dirtyRect: NSRect) {
        buttons.removeAll()
        let primary = NSColor.labelColor, secondary = GlassInk.secondary
        let small = NSFont.systemFont(ofSize: 11), body = NSFont.systemFont(ofSize: 13)
        func right(_ text: String, y: CGFloat, font: NSFont, color: NSColor) {
            let attributes = GlassInk.attributes(font, color)
            let size = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(at: CGPoint(x: width - size.width, y: y), withAttributes: attributes)
        }
        func line(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat, font: NSFont, color: NSColor, selected: Bool = false) {
            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
            (text as NSString).draw(with: CGRect(x: x, y: y, width: width, height: font.pointSize * 1.35),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                    attributes: GlassInk.attributes(font, color, onAccent: selected, style: style))
        }
        func button(_ title: String, rect: CGRect, fill: NSColor, text: NSColor, action: @escaping () -> Void) {
            (hovered == rect ? .controlAccentColor : fill).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
            let font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            let size = (title as NSString).size(withAttributes: [.font: font])
            (title as NSString).draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                                     withAttributes: GlassInk.attributes(font, text, onAccent: hovered == rect || text == .white))
            buttons.append((rect, true, action))
        }
        let well = NSColor.labelColor.withAlphaComponent(0.05)

        // 标题行。
        ("今天" as NSString).draw(at: CGPoint(x: 0, y: 2), withAttributes: GlassInk.attributes(.systemFont(ofSize: 13, weight: .semibold)))
        do {
            let date = DateFormatter(); date.locale = Locale(identifier: "zh_CN"); date.dateFormat = "M月d日 EEE"
            right(date.string(from: Date()), y: 4, font: small, color: secondary)
        }
        var y = Self.titleHeight + 6

        if case .noAccess = state.phase {
            let box = CGRect(x: 0, y: y, width: width, height: 88)
            well.setFill(); NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12).fill()
            if let symbol = NSImage(systemSymbolName: "calendar", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 18, weight: .regular)) {
                let tinted = NSImage(size: symbol.size, flipped: false) { bounds in
                    symbol.draw(in: bounds); GlassInk.secondary.set(); bounds.fill(using: .sourceIn); return true
                }
                tinted.draw(in: CGRect(x: box.midX - symbol.size.width / 2, y: y + 12, width: symbol.size.width, height: symbol.size.height),
                            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            let centered = NSMutableParagraphStyle(); centered.alignment = .center
            ("需要访问日历" as NSString).draw(with: CGRect(x: 0, y: y + 40, width: width, height: 18), options: .usesLineFragmentOrigin,
                attributes: GlassInk.attributes(.systemFont(ofSize: 13, weight: .semibold), style: centered))
            ("只读日程，不改日历。" as NSString).draw(with: CGRect(x: 4, y: y + 60, width: width - 8, height: 16), options: .usesLineFragmentOrigin,
                attributes: GlassInk.attributes(small, secondary, style: centered))
            y += 88 + Self.gap
            button("打开系统设置", rect: CGRect(x: 0, y: y, width: width, height: Self.buttonHeight),
                   fill: NSColor.labelColor.withAlphaComponent(0.12), text: primary) { NextMeetingWidget.openPrivacySettings() }
            return
        }

        if let next = state.next {
            let linkURL = link
            let boxHeight = 12 + 20 + 16 + (linkURL != nil ? 8 + Self.buttonHeight : 0) + 12
            let box = CGRect(x: 0, y: y, width: width, height: CGFloat(boxHeight))
            well.setFill(); NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12).fill()
            (next.calendar?.color ?? .controlAccentColor).setFill()
            NSBezierPath(roundedRect: CGRect(x: 10, y: y + 13, width: 3, height: 32), xRadius: 1.5, yRadius: 1.5).fill()
            line(next.title ?? "未命名", x: 20, y: y + 11, width: width - 30, font: NSFont.systemFont(ofSize: 15, weight: .semibold), color: primary)
            // 面板只有 4 格宽：会议软件名放进按钮，这一行只写时间（没有链接时再跟地点）。
            var detail = "\(NextMeetingWidget.time(next.startDate))–\(NextMeetingWidget.time(next.endDate))"
            if linkURL == nil, let location = next.location, !location.isEmpty { detail += " · " + location }
            line(detail, x: 20, y: y + 32, width: width - 30, font: small, color: secondary)
            if let linkURL {
                button("加入" + (NextMeetingWidget.provider(for: linkURL) ?? "会议"), rect: CGRect(x: 10, y: y + 56, width: width - 20, height: Self.buttonHeight),
                       fill: .systemGreen, text: .white) { NSWorkspace.shared.open(linkURL) }
            }
            y += box.height
        } else {
            line("今天没有会议了", x: 0, y: y + 6, width: width, font: body, color: secondary)
            if case .none(let tomorrow?) = state.phase {
                line("明天 \(NextMeetingWidget.time(tomorrow.startDate))  \(tomorrow.title ?? "")", x: 0, y: y + 26, width: width,
                     font: small, color: secondary)
            }
            y += 44
        }

        let upcoming = rest.prefix(6)
        if !upcoming.isEmpty {
            y += 6
            let digits = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            for event in upcoming {
                let row = CGRect(x: -6, y: y, width: width + 12, height: Self.rowHeight)
                let selected = hovered == row
                if selected { GlassInk.selectRow(row) }
                (NextMeetingWidget.time(event.startDate) as NSString).draw(at: CGPoint(x: 0, y: y + 4), withAttributes: GlassInk.attributes(digits, secondary, onAccent: selected))
                (selected ? .white : event.calendar?.color ?? .controlAccentColor).setFill()
                NSBezierPath(roundedRect: CGRect(x: 40, y: y + 4, width: 3, height: 14), xRadius: 1.5, yRadius: 1.5).fill()
                line(event.title ?? "未命名", x: 50, y: y + 2.5, width: width - 50, font: body, color: primary, selected: selected)
                buttons.append((row, true, { NextMeetingWidget.openCalendar() }))
                y += Self.rowHeight
            }
        }

        // 待办：点圆圈勾掉，点文字打开提醒事项。
        let todos = shownTodos
        if !todos.isEmpty {
            y += Self.gap
            ("待办" as NSString).draw(at: CGPoint(x: 0, y: y), withAttributes: GlassInk.attributes(small, secondary))
            if state.todos.count + state.finished.count > todos.count { right("共 \(state.todos.count) 项", y: y, font: small, color: secondary) }
            y += 18
            for todo in todos {
                let row = CGRect(x: -6, y: y, width: width + 12, height: Self.rowHeight)
                // 圆圈的点按范围放宽到行首 28 点。
                let circleHit = CGRect(x: -6, y: y, width: 28, height: Self.rowHeight)
                let done = isDone(todo), selected = hovered == row || hovered == circleHit
                if selected { GlassInk.selectRow(row) }
                let circle = CGRect(x: 0.75, y: row.midY - 6.25, width: 12.5, height: 12.5), ring = NSBezierPath(ovalIn: circle)
                let ink: NSColor = selected ? .white : todo.color
                if done {
                    ink.setFill(); NSBezierPath(ovalIn: circle.insetBy(dx: -0.75, dy: -0.75)).fill()
                    DockWidgetDrawing.symbol("checkmark", pointSize: 7.5, weight: .bold, color: selected ? .controlAccentColor : .white, center: CGPoint(x: circle.midX, y: circle.midY))
                } else {
                    if hovered == circleHit { NSColor.white.withAlphaComponent(0.35).setFill(); ring.fill() }
                    ink.setStroke(); ring.lineWidth = 1.5; ring.stroke()
                }
                let late = Self.dueText(todo)
                var trailing: CGFloat = 0
                if !done, !late.text.isEmpty {
                    let attributes = GlassInk.attributes(small, late.overdue ? primary : secondary, onAccent: selected)
                    trailing = (late.text as NSString).size(withAttributes: attributes).width
                    (late.text as NSString).draw(at: CGPoint(x: width - trailing, y: y + 4), withAttributes: attributes)
                    if late.overdue {
                        // 红字在鲜艳的壁纸和强调色上看不清：日期用正文色，逾期只靠前面带白边的小红点。
                        let dot = CGRect(x: width - trailing - 12, y: row.midY - 3, width: 6, height: 6)
                        NSColor.white.setFill(); NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
                        NSColor.systemRed.setFill(); NSBezierPath(ovalIn: dot).fill()
                        trailing += 13
                    }
                }
                let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
                var attributes = GlassInk.attributes(body, done ? secondary : primary, onAccent: selected, style: style)
                if done { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                (todo.title as NSString).draw(with: CGRect(x: 22, y: y + 2.5, width: width - 22 - (trailing > 0 ? trailing + 8 : 0), height: 17.5),
                                              options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
                buttons.append((circleHit, false, { [weak self] in self?.onToggle?(todo) }))
                buttons.append((row, true, { NextMeetingWidget.openReminders() }))
                y += Self.rowHeight
            }
        }

        // 底部：打开日历。
        y += Self.gap
        let footer = "打开日历"
        let footerWidth = GlassInk.capsuleWidth(footer)
        let footerRect = CGRect(x: width - footerWidth, y: y, width: footerWidth, height: Self.footerHeight)
        GlassInk.capsule(footer, in: footerRect, hovered: hovered == footerRect)
        buttons.append((footerRect, true, { NextMeetingWidget.openCalendar() }))
        if state.canAskTodos {
            let ask = CGRect(x: 0, y: y, width: GlassInk.capsuleWidth("显示待办"), height: Self.footerHeight)
            GlassInk.capsule("显示待办", in: ask, hovered: hovered == ask)
            buttons.append((ask, true, { [weak self] in self?.onAskTodos?() }))
        }
    }

    /// 逾期写哪天，今天的写钟点；钟点已过的也算逾期。
    private static func dueText(_ todo: NextMeetingWidget.Todo) -> (text: String, overdue: Bool) {
        let calendar = Calendar.current, now = Date()
        if calendar.isDate(todo.due, inSameDayAs: now) { return (todo.hasTime ? NextMeetingWidget.time(todo.due) : "", todo.hasTime && todo.due < now) }
        if calendar.isDateInYesterday(todo.due) { return ("昨天", true) }
        let parts = calendar.dateComponents([.month, .day], from: todo.due)
        return ("\(parts.month ?? 0)月\(parts.day ?? 0)日", true)
    }
}
