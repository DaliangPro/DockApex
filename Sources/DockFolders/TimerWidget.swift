import AppKit

/// 计时器和秒表：栏上点一下开始、再点一下暂停，到点响铃，再点一下停；右键选常用时长马上开始，或打开面板。只在本应用运行时走，退出就没了。
@MainActor
final class TimerWidget: DockWidget {
    enum Mode { case countdown, stopwatch }
    var module: ShelfModule
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    static let defaultLength: TimeInterval = 300

    private(set) var mode = Mode.countdown
    private(set) var countdown: CountdownTimer
    private(set) var stopwatch = Stopwatch()
    /// 检查程序换成假的时钟和铃声。
    var now: () -> Date = { Date() }
    var ring: (Bool) -> Void
    /// 到点响铃时给出定的时长，铃声停了给 nil。
    var onRing: ((TimeInterval?) -> Void)?
    private var ticker: Timer?, ringStop: DispatchWorkItem?
    private weak var panelView: TimerPanelView?
    private var drawn: Face?

    init(module: ShelfModule) {
        self.module = module
        countdown = CountdownTimer(length: module.seconds.map(TimeInterval.init) ?? Self.defaultLength)
        let sound = NSSound(named: "Glass")
        ring = { on in
            sound?.stop()
            if on { sound?.loops = true; sound?.play() }
        }
    }
    isolated deinit {
        ticker?.invalidate(); ringStop?.cancel()
        if countdown.phase == .finished { ring(false) }
    }

    private var isTicking: Bool { countdown.phase == .running || stopwatch.isRunning }

    // MARK: 操作

    func choose(_ mode: Mode) { self.mode = mode; changed() }
    func toggle() {
        let now = now()
        if mode == .countdown {
            if countdown.phase == .finished { silence() }
            countdown.toggle(at: now)
        } else { stopwatch.toggle(at: now) }
        changed()
    }
    /// 换成这个时长，马上开始。
    func start(_ seconds: TimeInterval) { mode = .countdown; setLength(seconds); toggle() }
    func reset() {
        if mode == .countdown { silence(); countdown.reset() } else { stopwatch.reset() }
        changed()
    }
    func lap() { stopwatch.lap(at: now()); changed() }
    func setLength(_ seconds: TimeInterval) {
        silence(); countdown.setLength(seconds)
        changed()
        let kept = Int(countdown.length)
        guard module.seconds != kept else { return }
        var next = module; next.seconds = kept
        onModuleChange?(next, "计时器时长已更新。")
    }

    private func silence() {
        guard ringStop != nil else { return }
        ringStop?.cancel(); ringStop = nil; ring(false); onRing?(nil)
    }
    /// 提示上点了停止：铃声停，回到没开始的样子。
    func stopRinging() {
        silence()
        if countdown.phase == .finished { countdown.reset() }
        changed()
    }
    func tick() {
        if countdown.tick(at: now()) {
            // 看着秒表时倒计时到点，换回来让人看见是谁在响。
            mode = .countdown
            ring(true)
            // 没人在旁边时响一分钟就停，画面仍写着时间到。
            let stop = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.silence() } }
            ringStop = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: stop)
            onRing?(countdown.length)
        }
        changed()
    }
    private func changed() {
        if isTicking, ticker == nil {
            // 一秒走四次：不跳秒，到点也不会晚；画面只在写的字变了时才重画。
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            timer.tolerance = 0.03
            ticker = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !isTicking { ticker?.invalidate(); ticker = nil }
        guard drawn != face else { return }
        drawn = face
        onContentChange?(); panelView?.reload()
    }

    // MARK: 样子

    struct Face: Equatable {
        var mode = Mode.countdown
        var time: String
        /// 蓝底的占比；nil 是没开始，整块都蓝。
        var part: Double?
        var isRunning = false, isFinished = false
        /// 定的时长和秒表的分段数：变了面板要重排。
        var length: TimeInterval = 0
        var laps = 0
    }
    var face: Face {
        let now = now()
        if mode == .stopwatch {
            let elapsed = stopwatch.elapsed(at: now)
            return Face(mode: .stopwatch, time: WidgetClockText.duration(Int(elapsed)), part: elapsed > 0 || stopwatch.isRunning ? 1 : nil, isRunning: stopwatch.isRunning, laps: stopwatch.laps.count)
        }
        let left = countdown.remaining(at: now)
        // 占比按写出来的秒数算：字没变就不用重画。
        return Face(time: WidgetClockText.countdown(left), part: countdown.phase == .ready ? nil : Double(WidgetClockText.wholeSeconds(left)) / countdown.length,
                    isRunning: countdown.phase == .running, isFinished: countdown.phase == .finished, length: countdown.length)
    }
    var summary: String {
        let face = face, name = mode == .countdown ? "计时器" : "秒表"
        return name + "：" + (face.isFinished ? "时间到" : face.time + (face.part != nil && !face.isRunning ? "，已暂停" : ""))
    }

    var actsOnClick: Bool { true }
    func activate(unit: CGPoint?, span: Int) -> Bool { toggle(); return false }
    var panelWidth: CGFloat? { 300 }
    func makePanelContent(width: CGFloat) -> NSView? {
        let view = TimerPanelView(width: width)
        view.widget = self
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        panelView = view
        return view
    }
    func menuItems() -> [NSMenuItem] {
        [5, 10, 25].map { minutes in ShelfMenuItem("\(minutes) 分钟") { [weak self] in self?.start(TimeInterval(minutes * 60)) } }
            + [ShelfMenuItem("打开计时器…") { [weak self] in self?.onOpenRequest?() }]
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) { Self.draw(face, in: rect, span: span) }

    static func draw(_ face: Face, in rect: CGRect, span: Int) {
        typealias Tile = DockWidgetTile
        let ink = Tile.rgb(0x0B1B33), full = [Tile.rgb(0x74B2FF), Tile.rgb(0x3B8BFA)]
        Tile.flat(in: rect, fill: face.part == nil ? full : [Tile.rgb(0xBBD8FF), Tile.rgb(0xA3C9FD)]) { context, box, _ in
            let part = CGFloat(face.part ?? 0), small = span == 1
            if part > 0 {
                context.saveGState()
                context.clip(to: CGRect(x: box.minX, y: box.minY, width: small ? box.width : box.width * part, height: small ? box.height * part : box.height))
                Tile.gradient(context, Tile.stops(full), from: box.maxY, to: box.minY)
                context.restoreGState()
            }
            let action = face.isFinished ? "bell.fill" : face.isRunning ? "pause.fill" : "play.fill", nudge: CGFloat = action == "play.fill" ? 0.6 : 0
            if small {
                Tile.glyph(context, face.isRunning ? (face.mode == .countdown ? "timer" : "stopwatch.fill") : action, 10, CGPoint(x: box.midX + (face.isRunning ? 0 : nudge), y: box.midY + 5.4), ink)
                Tile.text(context, face.isFinished ? "时间到" : face.time, face.isFinished ? 7 : 8.6, .bold, ink, x: box.midX, y: box.minY + 5.2, anchor: 0.5, limit: box.width - 6, digits: true)
                return
            }
            Tile.text(context, face.isFinished ? "时间到" : face.time, face.isFinished ? 12.5 : 15, .bold, ink, x: box.minX + 6.4, y: box.midY - 0.5, limit: 42, digits: true)
            Tile.text(context, "点一下" + (face.isFinished ? "停" : face.isRunning ? "暂停" : face.part == nil ? "开始" : "继续"), 6, .semibold, ink.withAlphaComponent(0.8), x: box.minX + 6.6, y: box.minY + 5.6)
            Tile.glyph(context, action, 9.4, CGPoint(x: box.maxX - 11.5 + nudge, y: box.midY), ink)
        }
    }
}

@MainActor
final class TimerPanelView: WidgetPanelView {
    weak var widget: TimerWidget?

    override func compose() -> CGFloat {
        guard let widget else { return 40 }
        let face = widget.face, isCountdown = widget.mode == .countdown
        // 分段切换
        let bar = CGRect(x: 0, y: 0, width: width, height: 28), half = (width - 4) / 2
        fill(bar, radius: 9, .labelColor.withAlphaComponent(0.08))
        for (index, (title, mode)) in [("计时器", TimerWidget.Mode.countdown), ("秒表", .stopwatch)].enumerated() {
            let rect = CGRect(x: 2 + CGFloat(index) * half, y: 2, width: half, height: 24), chosen = widget.mode == mode
            let hot = zone("mode-\(index)", rect, title, isOn: chosen, press: { [weak widget] in widget?.choose(mode) }) && !chosen
            if chosen { fill(rect, radius: 7, NSColor(white: 1, alpha: painting && DockWidgetDrawing.isDark ? 0.22 : 0.85)) } else if hot { fill(rect, radius: 7, .controlAccentColor) }
            text(title, 13, chosen ? .semibold : .regular, hot ? .white : .labelColor, x: rect.midX, middle: rect.midY, anchor: 0.5, plain: hot || chosen)
        }
        // 和栏上一样的蓝色大块，点哪里都是开始、暂停；右边另有重置或分段。
        let big = CGRect(x: 0, y: bar.maxY + Self.blockGap, width: width, height: 96), ink = DockWidgetTile.rgb(0x0B1B33)
        let verb = face.isFinished ? "停" : face.isRunning ? "暂停" : face.part == nil ? "开始" : "继续"
        let hot = zone("go", big, verb, press: { [weak widget] in widget?.toggle() })
        let full = [DockWidgetTile.rgb(0x74B2FF), DockWidgetTile.rgb(0x3B8BFA)]
        slab(big, fill: face.part == nil ? full : [DockWidgetTile.rgb(0xBBD8FF), DockWidgetTile.rgb(0xA3C9FD)]) {
            guard let part = face.part, part > 0, let context = NSGraphicsContext.current?.cgContext else { return }
            context.saveGState()
            context.clip(to: CGRect(x: big.minX, y: big.minY, width: big.width * CGFloat(part), height: big.height))
            DockWidgetTile.gradient(context, DockWidgetTile.stops(full), from: big.minY, to: big.maxY)
            context.restoreGState()
        }
        // 数字的大小只看位数，开始前后不变。
        let time = face.isFinished ? "时间到" : face.time, room: CGFloat = width - 146, size = min(44, 44 * room / DockWidgetTile.width(time, 44, .bold, digits: true))
        text(time, size, .bold, ink, x: 16, middle: big.minY + 39, digits: true, plain: true)
        text("点一下" + verb, 13, .semibold, ink.withAlphaComponent(0.8), x: 18, middle: big.minY + 74, plain: true)
        let action = face.isFinished ? "bell.fill" : face.isRunning ? "pause.fill" : "play.fill", center = CGPoint(x: width - 46, y: big.midY)
        fill(CGRect(x: center.x - 26, y: center.y - 26, width: 52, height: 52), radius: 26, NSColor(white: 1, alpha: hot ? 0.62 : 0.34))
        symbol(action, 22, ink, at: CGPoint(x: center.x + (action == "play.fill" ? 1.5 : 0), y: center.y))
        if face.part != nil, !face.isFinished {
            let laps = !isCountdown && face.isRunning, rect = CGRect(x: width - 118, y: big.midY - 18, width: 36, height: 36)
            let hot = zone("reset", rect, laps ? "分段" : "重置", press: { [weak widget] in if laps { widget?.lap() } else { widget?.reset() } })
            fill(rect, radius: 18, NSColor(white: 1, alpha: hot ? 0.62 : 0.34))
            symbol(laps ? "flag.fill" : "arrow.counterclockwise", 15, ink, at: CGPoint(x: rect.midX, y: rect.midY))
        }
        var y = big.maxY
        guard isCountdown else {
            // 新的在上，只列最近五段。
            for (order, item) in widget.stopwatch.laps.enumerated().reversed().prefix(5).enumerated() {
                y += order == 0 ? Self.blockGap : Self.rowGap
                let row = CGRect(x: 0, y: y, width: width, height: 32)
                card(row)
                text("第 \(item.offset + 1) 段", 11, .regular, GlassInk.secondary, x: 11, middle: row.midY)
                text(WidgetClockText.duration(Int(item.element)), 13, .semibold, x: width - 11, middle: row.midY, anchor: 1, digits: true)
                y = row.maxY
            }
            return y
        }
        y += Self.blockGap
        let each = (width - Self.rowGap * 3) / 4
        for (index, seconds) in CountdownTimer.presets.enumerated() {
            let rect = CGRect(x: CGFloat(index % 4) * (each + Self.rowGap), y: y + CGFloat(index / 4) * 32, width: each, height: 26)
            button("preset-\(Int(seconds))", seconds == 3600 ? "1 小时" : "\(Int(seconds / 60)) 分钟", rect, isOn: widget.countdown.length == seconds, tint: DockWidgetTile.rgb(0x3B8BFA)) { [weak widget] in widget?.setLength(seconds) }
        }
        y += 58 + Self.blockGap
        let row = CGRect(x: 0, y: y, width: width, height: 40), length = widget.countdown.length
        card(row)
        text("自定义", 12, x: 11, middle: row.midY)
        roundButton("more", "plus", label: "加 30 秒", CGRect(x: width - 33, y: row.midY - 11, width: 22, height: 22)) { [weak widget] in widget?.setLength(length + 30) }
        text(WidgetClockText.duration(Int(length)), 12, .semibold, x: width - 66, middle: row.midY, anchor: 0.5, digits: true)
        roundButton("less", "minus", label: "减 30 秒", CGRect(x: width - 121, y: row.midY - 11, width: 22, height: 22)) { [weak widget] in widget?.setLength(length - 30) }
        return row.maxY
    }
}
