import AppKit

/// AI 用量：栏上勾几家就画几格，也可以只显示其中用得最多的；一池水的高低就是用了多少。点开看每一家的每个窗口。
/// 可以放几个、各看各的，用量只问一次。颜色跟产品走，只看一家时用到 85% 描一圈红边。
@MainActor
final class AIUsageWidget: DockWidget {
    var module: ShelfModule {
        didSet {
            guard module.display != oldValue.display || module.usageWindows != oldValue.usageWindows else { return }
            drawn = face; panelView?.update(content)
        }
    }
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    /// 点了面板上的齿轮。
    var onSettingsRequest: (() -> Void)?

    private let store: AIUsageStore
    private var drawn: AIUsageTile.Face?
    private weak var panelView: AIUsagePanelView?

    init(module: ShelfModule, store: AIUsageStore = .shared) {
        self.module = module; self.store = store
        store.listen { [weak self] in self?.changed(); return self != nil }
        store.start()
    }

    private func changed() {
        let face = face
        if face != drawn { drawn = face; onContentChange?() }
        if let panelView {
            let height = panelView.fittingSize.height
            panelView.update(content)
            if panelView.fittingSize.height != height { onPanelContentChange?() }
        }
    }

    var choice: AIUsageChoice { AIUsageChoice(module.display) }
    var options: [AIService] { choice.options(store.services) }
    /// 各家选定看的额度；没有的看用得最多的。
    private var picked: [String: String] { module.usageWindows ?? [:] }
    private func leading(_ services: [AIService], at now: Date) -> (service: AIService, window: AIUsageWindow)? {
        AIUsage.leading(store.readings.filter { services.contains($0.key) }, picked: picked, at: now)
    }
    /// 此刻栏上看得到的几家。
    var shown: Set<AIService> {
        switch face {
        case .usage(let service, _, _): [service]
        case .all(let cells): Set(cells.map(\.service))
        case .empty(let service, _): service.map { [$0] } ?? (choice.leadingOnly ? [] : choice.services)
        }
    }
    func choose(_ next: AIUsageChoice?) {
        guard let next, next != choice else { return }
        var changed = module; changed.setUsageChoice(next)
        let names = AIService.allCases.filter(next.services.contains).map(\.name).joined(separator: "、")
        onModuleChange?(changed, "AI 用量改为显示\(names)\(next.leadingOnly ? "里用得最多的" : "")。")
    }
    /// 这一家能选的额度，第一项（id 为 nil）是用得最多的；只有一个额度时没得选。
    func windowOptions(_ service: AIService) -> [(id: String?, title: String, isOn: Bool)] {
        let windows = store.readings[service]?.windows ?? [], current = picked[service.rawValue]
        var options = windows.map { (id: Optional($0.id), title: $0.title, isOn: $0.id == current) }
        // 选着的那个现在没给出也列着，不然看不出选的是谁。
        if let current, !options.contains(where: \.isOn) { options.append((current, AIUsageWindow.title(id: current), true)) }
        return options.count > 1 || current != nil ? [(nil, "用得最多的", current == nil)] + options : []
    }
    /// 选定这一家看哪个额度；nil 为用得最多的。
    func pick(_ window: String?, of service: AIService) {
        var changed = module; changed.setUsageWindow(window, of: service)
        save(changed, "AI 用量里 \(service.name) 改为显示\(window.map { " " + AIUsageWindow.title(id: $0) + "额度" } ?? "用得最多的额度")。")
    }
    /// 点了面板里的一行：栏上就看它；再点一下取消，回到点之前的样子。
    func tap(_ window: String, of service: AIService) {
        var changed = module
        let title = "\(service.name) \(AIUsageWindow.title(id: window))额度"
        if isPicked(window, of: service) {
            changed.unpinUsage(of: service); save(changed, "AI 用量不再固定显示 \(title)。")
        } else {
            changed.pinUsage(window, of: service); save(changed, "AI 用量固定显示 \(title)。")
        }
    }
    private func isPicked(_ window: String, of service: AIService) -> Bool { picked[service.rawValue] == window && choice.services.contains(service) }
    private func save(_ changed: ShelfModule, _ message: String) { if changed != module { onModuleChange?(changed, message) } }
    func toggle(_ service: AIService) { choose(choice.toggled(service, among: options)) }
    func setLeadingOnly(_ on: Bool) { choose(AIUsageChoice(choice.services, leadingOnly: on)) }
    /// 设置里弹出菜单上写的：现在看哪几家。
    var choiceTitle: String {
        let options = options, chosen = options.filter(choice.services.contains), all = chosen.count == options.count
        if chosen.count == 1 { return chosen[0].name + (picked[chosen[0].rawValue].map { " " + AIUsageWindow.title(id: $0) } ?? "") }
        if choice.leadingOnly { return all ? "用得最多的一家" : "\(chosen.count) 家里用得最多的" }
        return all ? "全部 \(chosen.count) 家" : chosen.map(\.name).joined(separator: "、")
    }
    /// 勾着不止一家时才谈得上“用得最多的”。
    var canLeadOnly: Bool { choice.services.intersection(options).count > 1 }

    var face: AIUsageTile.Face {
        let now = Date()
        // 第一轮问完再显示：各家有快有慢，先到的不一定是用得最多的。
        guard store.updatedAt != nil else { return .empty(nil, "读取中") }
        let shown = store.services.filter(choice.services.contains)
        guard !shown.isEmpty else { return .empty(choice.services.count == 1 ? choice.services.first : nil, "问不到") }
        if shown.count > 1, !choice.leadingOnly {
            return .all(shown.map { service in
                let window = leading([service], at: now)?.window
                // 只有两家时才写得下多久恢复。
                return .init(service: service, percent: window?.percent, remaining: shown.count == 2 ? window?.resetsAt.map { AIUsage.remaining(until: $0, from: now) } : nil)
            })
        }
        guard let leading = leading(shown, at: now) else { return .empty(shown.first, shown.count == 1 ? reason(shown[0]) : "问不到") }
        return .usage(leading.service, percent: leading.window.percent,
                      remaining: leading.window.resetsAt.map { AIUsage.remaining(until: $0, from: now) })
    }

    /// 只看一家时没有数字的原因：选定的额度到了恢复时间、新数字还没问来，或者这家不再给出它。
    private func reason(_ service: AIService) -> String {
        guard let window = picked[service.rawValue], let reading = store.readings[service] else { return "问不到" }
        return reading.windows.contains { $0.id == window } ? "已恢复" : "没有这项"
    }

    private var content: AIUsagePanelView.Content {
        let now = Date()
        return .init(sections: store.services.map { service in
            let reading = store.readings[service], windows = reading?.current(at: now) ?? []
            // 数字是一小时以前的才写明时间。
            let age = reading.flatMap { !windows.isEmpty && now.timeIntervalSince($0.date) > 3600 ? AIUsage.age(of: $0.date, at: now) : nil }
            return .init(service: service, plan: reading?.plan, age: age,
                         rows: windows.map { .init(id: $0.id, isPicked: isPicked($0.id, of: service), label: $0.label, remaining: $0.resetsAt.map { AIUsage.shortRemaining(until: $0, from: now) } ?? "", percent: $0.percent) },
                         problem: store.problems[service] ?? "用一次 \(service.name) 后显示")
        }, status: store.isRefreshing ? "正在更新…" : store.updatedAt.map { AIUsage.age(of: $0, at: now) + "更新" } ?? "",
                      empty: store.updatedAt == nil ? "读取中…" : "没找到 Claude、Codex、Grok 或 Antigravity 的命令行")
    }

    var summary: String {
        switch face {
        case .usage(let service, let percent, let remaining): "\(service.name) \(leading([service], at: Date()).map { $0.window.title } ?? "")用了 \(percent)%" + (remaining.map { "，\($0)后恢复" } ?? "")
        case .all(let cells): "AI 用量：" + cells.map { "\($0.service.name) " + ($0.percent.map { "\($0)%" } ?? "问不到") }.joined(separator: "，")
        case .empty: "AI 用量"
        }
    }

    func activate(unit: CGPoint?, span: Int) -> Bool { true }
    var panelWidth: CGFloat? { 336 }
    func panelVisibilityChanged(_ visible: Bool) { if visible { store.refresh(olderThan: 120) } }

    func makePanelContent(width: CGFloat) -> NSView? {
        let view = AIUsagePanelView(width: width)
        view.update(content)
        view.onRefresh = { [weak self] in self?.store.refresh() }
        view.onPick = { [weak self] in self?.tap($1, of: $0) }
        view.onSettings = { [weak self] in self?.onSettingsRequest?() }
        panelView = view
        return view
    }

    /// 几家和“只显示用得最多的”都能连着勾，菜单不收。项数一直不变，免得指针下面的行挪开。
    func menuItems() -> [NSMenuItem] {
        let services = options.map { service in
            ShelfMenuItem.check(service.name, isOn: { [weak self] in self?.choice.services.contains(service) == true }) { [weak self] in self?.toggle(service) }
        }
        let leading = ShelfMenuItem.check("只显示用得最多的", isOn: { [weak self] in self?.choice.leadingOnly == true }, isEnabled: { [weak self] in self?.canLeadOnly == true }) { [weak self] in
            guard let self else { return }
            self.setLeadingOnly(!self.choice.leadingOnly)
        }
        return [ShelfMenuItem("刷新") { [weak self] in self?.store.refresh() }, .separator()] + services + [.separator(), leading]
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) { AIUsageTile.draw(face, in: rect, span: span) }
    static func drawSample(in rect: CGRect, span: Int) { AIUsageTile.draw(.usage(.claude, percent: 63, remaining: "2天4小时"), in: rect, span: span) }
}

/// 栏上的样子。坐标照设计稿，左上为原点，画布 37 点高。
@MainActor
enum AIUsageTile {
    enum Face: Equatable {
        case usage(AIService, percent: Int, remaining: String?)
        /// 几家并排，一家一格水。
        case all([Cell])
        case empty(AIService?, String)
    }

    struct Cell: Equatable { var service: AIService; var percent: Int?; var remaining: String? }

    /// 一套颜色：空处、内边线、水（自上而下）、水上的字、水下的字。
    @MainActor private struct Palette {
        let empty, line: NSColor, water: [NSColor], dry, wet: NSColor
        init(_ empty: UInt32, _ line: UInt32, _ water: [UInt32], _ dry: UInt32, _ wet: UInt32) {
            self.empty = DockWidgetTile.rgb(empty); self.line = DockWidgetTile.rgb(line)
            self.water = water.map { DockWidgetTile.rgb($0) }
            self.dry = DockWidgetTile.rgb(dry); self.wet = DockWidgetTile.rgb(wet)
        }
    }

    /// 取自各家官方图标。
    private static func palette(_ service: AIService?, dark: Bool) -> Palette {
        switch (service, dark) {
        case (.claude, false): Palette(0xFBECE5, 0xF5CDBD, [0xEC8560, 0xE55F38], 0xB8451F, 0xFFFFFF)
        case (.claude, true): Palette(0x3D2D28, 0x754533, [0xE0704A, 0xB5441F], 0xFFDCCF, 0xFFFFFF)
        case (.codex, false): Palette(0xEEEDFD, 0xCFCBF9, [0xA79FF8, 0x7089F7, 0x3B37F4], 0x4B45DB, 0xFFFFFF)
        case (.codex, true): Palette(0x2B2C48, 0x4A4B88, [0x9088EE, 0x5B70E6, 0x2D29D2], 0xDDDBFF, 0xFFFFFF)
        case (.grok, false): Palette(0xECEDEF, 0xD3D5D9, [0x3C3D40, 0x050505], 0x111111, 0xFFFFFF)
        case (.grok, true): Palette(0x26272A, 0x55575C, [0xFFFFFF, 0xC9CBCF], 0xF5F5F7, 0x0A0A0A)
        case (.antigravity, false): Palette(0xE8F1FF, 0xBFD8FF, [0x5BA0FF, 0x3186FF], 0x1C63D8, 0xFFFFFF)
        case (.antigravity, true): Palette(0x243450, 0x355A90, [0x4B93FA, 0x1D5FCB], 0xD6E6FF, 0xFFFFFF)
        case (nil, false): Palette(0xEFF0F2, 0xE1E3E6, [0xE1E3E6], 0x7D8087, 0x7D8087)
        case (nil, true): Palette(0x2B2D31, 0x45484D, [0x45484D], 0x9DA0A7, 0x9DA0A7)
        }
    }

    /// 面板里细条的颜色。
    static func tint(_ service: AIService, dark: Bool) -> NSColor {
        switch service {
        case .claude: DockWidgetTile.rgb(0xE5653F)
        case .codex: DockWidgetTile.rgb(0x6C7CF6)
        case .grok: DockWidgetTile.rgb(dark ? 0xF2F2F2 : 0x111111)
        case .antigravity: DockWidgetTile.rgb(0x3186FF)
        }
    }

    static func draw(_ face: Face, in rect: CGRect, span: Int) {
        let service: AIService?, used: CGFloat?
        switch face {
        case .usage(let which, let percent, _): service = which; used = min(1, CGFloat(percent) / 100)
        case .all: service = nil; used = nil
        case .empty(let which, _): service = which; used = nil
        }
        let dark = DockWidgetDrawing.isDark, colors = palette(service, dark: dark), hot = (used ?? 0) >= AIUsage.hot
        DockWidgetTile.flat(in: rect, fill: [colors.empty, colors.empty.blended(withFraction: 0.5, of: colors.line) ?? colors.empty]) { context, area, _ in
            // 换成左上为原点。
            context.translateBy(x: 0, y: DockWidgetTile.canvas); context.scaleBy(x: 1, y: -1)
            let box = CGRect(x: area.minX, y: DockWidgetTile.canvas - area.maxY, width: area.width, height: area.height)
            if case .all(let cells) = face { tanks(context, cells, box, span: span, dark: dark); return }
            if let used { fillWave(context, wave(box, used: used, sign: -1), [colors.water[0].withAlphaComponent(0.42)]) }
            content(context, face, box, span: span, ink: colors.dry, wet: false, dark: dark)
            // 水盖在字上，再把水下那半截字用另一色画一遍：字由水面切开。
            if let used {
                let front = wave(box, used: used, sign: 1)
                context.saveGState()
                context.addPath(front); context.clip()
                fillWave(context, front, colors.water)
                content(context, face, box, span: span, ink: colors.wet, wet: true, dark: dark)
                context.restoreGState()
            }
            if hot { stroke(context, DockWidgetTile.contour(box.insetBy(dx: 0.7, dy: 0.7), 7.1), DockWidgetTile.rgb(dark ? 0xFF5A4F : 0xFF3B30), 1.4) }
        }
    }

    /// 几格水箱。中号排一行：两家时像单看一家那样写全，三四家时标志在上、数字在下。
    /// 小号两家时左右各一格、有数字；三四家两个一行，只有标志，落单的占满一行。
    private static func tanks(_ context: CGContext, _ cells: [Cell], _ box: CGRect, span: Int, dark: Bool) {
        DockWidgetTile.gradient(context, DockWidgetTile.stops(dark ? [DockWidgetTile.rgb(0x2E3036), DockWidgetTile.rgb(0x24262B)] : [DockWidgetTile.rgb(0xF1F3F6), DockWidgetTile.rgb(0xE6E9EE)]), from: box.minY, to: box.maxY)
        let gap: CGFloat = 1.3, columns = span > 1 ? cells.count : 2, rows = (cells.count + columns - 1) / columns
        let height = (box.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
        for (index, item) in cells.enumerated() {
            let row = index / columns, across = min(columns, cells.count - row * columns), width = (box.width - gap * CGFloat(across - 1)) / CGFloat(across)
            let cell = CGRect(x: box.minX + CGFloat(index % columns) * (width + gap), y: box.minY + CGFloat(row) * (height + gap), width: width, height: height)
            let colors = palette(item.service, dark: dark)
            let value = item.percent.map(String.init) ?? "–"
            func body(_ ink: NSColor, wet: Bool) {
                func mark(_ x: CGFloat, _ y: CGFloat, _ size: CGFloat) { draw(item.service, context, center: CGPoint(x: x, y: y), size: size, ink: wet ? ink : nil, dark: dark) }
                func stacked(_ top: CGFloat, _ side: CGFloat, _ bottom: CGFloat, _ size: CGFloat) {
                    mark(cell.midX, cell.minY + top, side)
                    number(context, value, unit: false, size: size, weight: .bold, ink, x: cell.midX, baseline: cell.maxY - bottom, anchor: 0.5, limit: cell.width - 2)
                }
                switch (span > 1, cells.count) {
                case (true, 2):
                    mark(cell.minX + 9.4, cell.minY + 10.6, 10)
                    number(context, value, unit: false, size: 13, weight: .bold, ink, x: cell.maxX - 4, baseline: cell.minY + 10.6 + 13 * 0.355, anchor: 1, limit: cell.width - 20)
                    text(context, item.remaining ?? item.service.name, 5.2, .semibold, ink.withAlphaComponent(0.9), x: cell.midX, baseline: cell.maxY - 4.6, anchor: 0.5)
                case (true, 3): stacked(9.8, 10, 5, 10.6)
                case (true, _): stacked(9.6, 9, 5.4, 9)
                case (false, 2): stacked(9.4, 9, 5.6, 9.2)
                default: mark(cell.midX, cell.midY, 9)
                }
            }
            context.saveGState()
            context.addPath(rounded(cell, 1.6)); context.clip()
            // 比单看一家时深一点，几格挨着才分得出来。
            context.setFillColor(colors.line.withAlphaComponent(0.55).cgColor); context.fill(cell)
            body(colors.dry, wet: false)
            if let percent = item.percent {
                let used = min(1, CGFloat(percent) / 100)
                fillWave(context, wave(cell, used: used, sign: -1), [colors.water[0].withAlphaComponent(0.42)])
                let front = wave(cell, used: used, sign: 1)
                context.addPath(front); context.clip()
                fillWave(context, front, colors.water)
                body(colors.wet, wet: true)
            }
            context.restoreGState()
        }
    }

    private static func content(_ context: CGContext, _ face: Face, _ box: CGRect, span: Int, ink: NSColor, wet: Bool, dark: Bool) {
        let service: AIService?, value: String?, note: String?, reason: String
        switch face {
        case .usage(let which, let percent, let remaining): service = which; value = "\(percent)"; note = remaining; reason = ""
        case .all: return
        case .empty(let which, let text): service = which; value = nil; note = nil; reason = text
        }
        let monochrome = wet || value == nil
        func mark(_ center: CGPoint, _ size: CGFloat) {
            if let service { draw(service, context, center: center, size: size, ink: monochrome ? ink : nil, dark: dark) }
        }
        // 上面标志，底下大数字；中号标志旁边是名字，右下角是多久后恢复。
        let foot: CGFloat = 29.2, edge = box.minX + 3.7
        guard span > 1 else {
            mark(CGPoint(x: box.midX, y: 9.6), 8)
            number(context, value ?? "–", unit: value != nil, size: 12.4, weight: .bold, ink, x: box.midX, baseline: foot - 0.4, anchor: 0.5, limit: box.width - 4)
            return
        }
        mark(CGPoint(x: edge + 3.7, y: 9.6), 7.4)
        text(context, service?.name ?? "AI 用量", 5.8, .bold, ink, x: service == nil ? edge : edge + 9, baseline: 11.8)
        if let value { number(context, value, unit: true, size: 14.6, weight: .bold, ink, x: edge, baseline: foot, anchor: 0, limit: 36) }
        else { text(context, reason, 7.4, .semibold, ink, x: edge, baseline: foot - 0.8) }
        if let note { text(context, note, 5.4, .semibold, ink, x: box.maxX - 3.7, baseline: foot, anchor: 1) }
    }

    // MARK: 画法

    private static func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath { CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil) }

    private static func stroke(_ context: CGContext, _ path: CGPath, _ color: NSColor, _ width: CGFloat) {
        context.addPath(path); context.setStrokeColor(color.cgColor); context.setLineWidth(width); context.strokePath()
    }

    /// 水面一道波，往下封到底；快空和快满时是平的。
    private static func wave(_ box: CGRect, used: CGFloat, sign: CGFloat) -> CGPath {
        let level = box.maxY - box.height * used, height = used > 0.95 || used < 0.05 ? 0 : box.height * 0.045
        let path = CGMutablePath()
        path.move(to: CGPoint(x: box.minX, y: box.maxY))
        for step in 0...48 {
            let part = CGFloat(step) / 48
            path.addLine(to: CGPoint(x: box.minX + box.width * part, y: level + sign * height * sin(part * 2 * .pi)))
        }
        path.addLine(to: CGPoint(x: box.maxX, y: box.maxY)); path.closeSubpath()
        return path
    }

    private static func fillWave(_ context: CGContext, _ path: CGPath, _ colors: [NSColor]) {
        context.saveGState()
        context.addPath(path); context.clip()
        let bounds = path.boundingBox, last = CGFloat(max(1, colors.count - 1))
        if colors.count == 1 { context.setFillColor(colors[0].cgColor); context.fill(bounds) }
        else { DockWidgetTile.gradient(context, colors.enumerated().map { (CGFloat($0) / last, $1) }, from: bounds.minY, to: bounds.maxY) }
        context.restoreGState()
    }

    private static func line(_ string: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, kern: CGFloat = 0) -> (line: CTLine, width: CGFloat) {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .kern: kern]))
        return (line, CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func show(_ context: CGContext, _ line: CTLine, x: CGFloat, baseline: CGFloat) {
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(line, context)
    }

    private static func text(_ context: CGContext, _ string: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, x: CGFloat, baseline: CGFloat, anchor: CGFloat = 0) {
        let drawn = line(string, size, weight, color)
        show(context, drawn.line, x: x - drawn.width * anchor, baseline: baseline)
    }

    /// 大数字带小百分号；放不下（100%）时整体缩小。
    private static func number(_ context: CGContext, _ value: String, unit: Bool, size: CGFloat, weight: NSFont.Weight, _ color: NSColor,
                               x: CGFloat, baseline: CGFloat, anchor: CGFloat, limit: CGFloat) {
        func parts(_ size: CGFloat) -> (digits: (line: CTLine, width: CGFloat), sign: (line: CTLine, width: CGFloat)?) {
            (line(value, size, weight, color, kern: -0.2), unit ? line("%", size * 0.52, .semibold, color) : nil)
        }
        var drawn = parts(size), total = drawn.digits.width + (drawn.sign?.width ?? 0) + 0.2
        if total > limit { drawn = parts(size * limit / total); total = limit }
        let left = x - total * anchor
        show(context, drawn.digits.line, x: left, baseline: baseline)
        if let sign = drawn.sign { show(context, sign.line, x: left + total - sign.width, baseline: baseline) }
    }

    /// 标志。ink 为空时用官方的颜色：Codex 蓝紫渐变，Antigravity 顶上彩虹、往下收成蓝色。坐标系须是左上为原点。
    static func draw(_ service: AIService, _ context: CGContext, center: CGPoint, size: CGFloat, ink: NSColor?, dark: Bool) {
        context.saveGState()
        context.translateBy(x: center.x - size / 2, y: center.y - size / 2); context.scaleBy(x: size / 24, y: size / 24)
        context.addPath(AIUsageMark.path(service))
        if ink == nil, service == .codex || service == .antigravity {
            context.clip(using: .evenOdd)
            let box = CGRect(x: 0, y: 0, width: 24, height: 24)
            if service == .codex {
                DockWidgetTile.gradient(context, [(0, DockWidgetTile.rgb(0xB2AAF8)), (0.5, DockWidgetTile.rgb(0x7087F7)), (1, DockWidgetTile.rgb(0x3B37F4))], from: 0.7, to: 23.3)
            } else {
                context.setFillColor(DockWidgetTile.rgb(0x3186FF).cgColor); context.fill(box)
                for (x, y, radius, color) in [(4.5, 9, 8, 0x00B95C), (9, 3, 7.5, 0xFBBC04), (16, 5, 7.5, 0xFC413D)] as [(CGFloat, CGFloat, CGFloat, UInt32)] {
                    let color = DockWidgetTile.rgb(color), point = CGPoint(x: x, y: y)
                    guard let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray, locations: [0.25, 1]) else { continue }
                    context.drawRadialGradient(glow, startCenter: point, startRadius: 0, endCenter: point, endRadius: radius, options: .drawsBeforeStartLocation)
                }
            }
        } else {
            context.setFillColor((ink ?? tint(service, dark: dark)).cgColor)
            context.fillPath(using: .evenOdd)
        }
        context.restoreGState()
    }
}

/// 点开的面板：每家一节，每个窗口一行，点哪一行栏上就看哪一行，选定的铺淡蓝。尺寸照 ProNotch 的用量面板。
@MainActor
final class AIUsagePanelView: GlassCanvasView {
    struct Row: Equatable { var id: String; var isPicked: Bool; var label: String; var remaining: String; var percent: Int }
    struct Section: Equatable { var service: AIService; var plan: String?; var age: String?; var rows: [Row]; var problem: String }
    struct Content: Equatable { var sections: [Section] = []; var status = ""; var empty = "" }
    private enum Target: Equatable { case refresh, settings, row(AIService, String) }

    private static let titleHeight: CGFloat = 26, sectionGap: CGFloat = 18, rowHeight: CGFloat = 16, rowGap: CGFloat = 10, cardInset: CGFloat = 10
    private static let footerGap: CGFloat = 10, footerHeight: CGFloat = 26
    var onRefresh: (() -> Void)?
    var onSettings: (() -> Void)?
    var onPick: ((AIService, String) -> Void)?
    private(set) var content = Content()
    private var hovered: Target?
    private let width: CGFloat

    init(width: CGFloat) {
        self.width = width
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 100))
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }
    override var isFlipped: Bool { true }

    func update(_ content: Content) {
        guard content != self.content else { return }
        self.content = content; needsDisplay = true
    }

    private static func cardHeight(_ section: Section) -> CGFloat {
        let rows = CGFloat(max(1, section.rows.count))
        return cardInset * 2 + rows * rowHeight + (rows - 1) * rowGap
    }
    private var sectionsHeight: CGFloat {
        content.sections.isEmpty ? 40 : content.sections.reduce(-Self.sectionGap) { $0 + Self.titleHeight + Self.cardHeight($1) + Self.sectionGap }
    }
    /// 底部一行贴近面板下沿，比四周的留白少 6 点。
    override var fittingSize: NSSize { NSSize(width: width, height: sectionsHeight + Self.footerGap + Self.footerHeight - 6) }

    private func button(_ target: Target) -> CGRect {
        CGRect(x: width - (target == .settings ? 28 : 58), y: sectionsHeight + Self.footerGap, width: 28, height: Self.footerHeight)
    }

    private func card(_ section: Section, top: CGFloat) -> CGRect { CGRect(x: -2, y: top, width: width + 4, height: Self.cardHeight(section)) }
    /// 一行能点的范围，上下相接；四周离卡片边一样宽。
    private static func row(_ index: Int, in card: CGRect) -> CGRect {
        let height = rowHeight + rowGap, edge = cardInset - rowGap / 2
        return CGRect(x: card.minX + edge, y: card.minY + edge + CGFloat(index) * height, width: card.width - edge * 2, height: height)
    }
    /// 各行的范围，自上而下。
    var rows: [(service: AIService, id: String, rect: CGRect)] {
        var y: CGFloat = 0
        return content.sections.flatMap { section in
            let card = card(section, top: y + Self.titleHeight); y = card.maxY + Self.sectionGap
            return section.rows.enumerated().map { (section.service, $1.id, Self.row($0, in: card)) }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    private func target(_ event: NSEvent) -> Target? {
        let point = convert(event.locationInWindow, from: nil)
        return [.refresh, .settings].first { button($0).contains(point) } ?? rows.first { $0.rect.contains(point) }.map { .row($0.service, $0.id) }
    }
    override func mouseMoved(with event: NSEvent) { let now = target(event); if now != hovered { hovered = now; needsDisplay = true } }
    override func mouseExited(with event: NSEvent) { if hovered != nil { hovered = nil; needsDisplay = true } }
    override func mouseUp(with event: NSEvent) {
        switch target(event) {
        case .refresh: onRefresh?()
        case .settings: closeWidgetPanel(); onSettings?()
        case .row(let service, let id): onPick?(service, id)
        case nil: break
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let dark = DockWidgetDrawing.isDark, secondary = GlassInk.secondary
        let small = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        /// 文字竖向居中在 middle；right 为真时 x 是右边。
        @discardableResult func text(_ string: String, _ font: NSFont, _ color: NSColor = .labelColor, x: CGFloat, middle: CGFloat, right: Bool = false, onAccent: Bool = false) -> CGFloat {
            let attributes = GlassInk.attributes(font, color, onAccent: onAccent), size = (string as NSString).size(withAttributes: attributes)
            (string as NSString).draw(at: CGPoint(x: right ? x - size.width : x, y: middle - size.height / 2), withAttributes: attributes)
            return size.width
        }
        var y: CGFloat = 0
        if content.sections.isEmpty {
            text(content.empty, small, secondary, x: 0, middle: 20)
        }
        for section in content.sections {
            AIUsageTile.draw(section.service, context, center: CGPoint(x: 7.5, y: y + 9), size: 15, ink: nil, dark: dark)
            let name = text(section.service.name, .systemFont(ofSize: 15, weight: .semibold), x: 22, middle: y + 9)
            if let plan = section.plan { text(plan, .systemFont(ofSize: 12.5), secondary, x: 22 + name + 7, middle: y + 9.5) }
            if let age = section.age { text(age, small, secondary, x: width, middle: y + 9.5, right: true) }
            y += Self.titleHeight
            let card = card(section, top: y)
            NSColor.labelColor.withAlphaComponent(0.05).setFill()
            NSBezierPath(roundedRect: card, xRadius: 10, yRadius: 10).fill()
            if section.rows.isEmpty { text(section.problem, small, secondary, x: card.minX + 12, middle: card.midY) }
            for (index, row) in section.rows.enumerated() {
                let box = Self.row(index, in: card), middle = box.midY, right = card.maxX - 12, on = hovered == .row(section.service, row.id)
                if on || row.isPicked {
                    (on ? NSColor.controlAccentColor : WidgetPanelView.lit).setFill()
                    NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
                }
                text(row.label, .systemFont(ofSize: 13, weight: row.isPicked ? .semibold : .regular), x: card.minX + 12, middle: middle, onAccent: on)
                let hot = Double(row.percent) >= AIUsage.hot * 100
                text("\(row.percent)%", .monospacedDigitSystemFont(ofSize: 13, weight: .medium), hot ? .systemRed : .labelColor, x: right, middle: middle, right: true, onAccent: on)
                let track = CGRect(x: right - 42 - 8 - 80, y: middle - 2.5, width: 80, height: 5)
                (on ? NSColor.white.withAlphaComponent(0.3) : .labelColor.withAlphaComponent(0.1)).setFill()
                NSBezierPath(roundedRect: track, xRadius: 2.5, yRadius: 2.5).fill()
                let filled = CGRect(x: track.minX, y: track.minY, width: max(5, track.width * min(1, CGFloat(row.percent) / 100)), height: 5)
                (on ? NSColor.white : AIUsageTile.tint(section.service, dark: dark)).setFill()
                NSBezierPath(roundedRect: filled, xRadius: 2.5, yRadius: 2.5).fill()
                text(row.remaining, small, secondary, x: track.minX - 8, middle: middle, right: true, onAccent: on)
            }
            y = card.maxY + Self.sectionGap
        }
        text(content.status, small, secondary, x: 0, middle: button(.refresh).midY)
        for (target, symbol) in [(Target.refresh, "arrow.clockwise"), (.settings, "gearshape")] {
            let box = button(target), on = hovered == target
            if on { GlassInk.selectRow(box) }
            DockWidgetDrawing.symbol(symbol, pointSize: 13, color: on ? .white : secondary, center: CGPoint(x: box.midX, y: box.midY))
        }
    }
}
