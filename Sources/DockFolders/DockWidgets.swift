import AppKit

/// 应用栏上的一个小组件：画出自己在栏上的样子，单击时决定展开面板还是直接执行，提供右键菜单项与展开面板的内容。
/// 小组件放在应用栏现有的玻璃上，不自带背景层；栏上的样子是一张位图，由 DockMotionIcon 与图标同样显示。
@MainActor
protocol DockWidget: AnyObject {
    var module: ShelfModule { get set }
    /// 栏上的内容变了，需要重画。
    var onContentChange: (() -> Void)? { get set }
    /// 配置变了（例如收纳栏加了文件），需要存盘。
    var onModuleChange: ((ShelfModule, String) -> Void)? { get set }
    /// 展开面板里的内容变了，需要重新拟合面板高度。
    var onPanelContentChange: (() -> Void)? { get set }
    /// 要展开面板（右键菜单里选了要在面板里做的事）。
    var onOpenRequest: (() -> Void)? { get set }
    /// 此刻要不要出现在栏上（外接磁盘没插时不出现）；变了要报 onContentChange。
    var isShown: Bool { get }
    /// 名称提示与辅助功能读出的文字（可带当前数值）。
    var summary: String { get }
    var acceptsFileDrops: Bool { get }
    /// 在 rect 里画出栏上的样子；base 是图标尺寸（点），span 是实际显示的格数。
    func draw(in rect: CGRect, span: Int, base: CGFloat)
    /// 设置里示意 Dock 上的样子：静止的整张图；栏上靠动画图层补齐的内容在这里一并画出来。
    func drawStill(in rect: CGRect, span: Int, base: CGFloat)
    /// 叠在栏上样子之上的动画，坐标与 draw 的 rect 相同，每条应用栏各取一份图层；没有动画返回 nil。同样的参数应返回同一个来源。
    func liveSource(size: CGSize, span: Int, base: CGFloat) -> PondSource?
    /// 单击：返回 true 表示展开面板。unit 是点击在条目内的相对位置（左下为 0,0）；键盘或辅助功能打开时为 nil。
    func activate(unit: CGPoint?, span: Int) -> Bool
    /// 展开面板的内容，宽度已定，高度取内容的 fittingSize。
    func makePanelContent(width: CGFloat) -> NSView?
    /// 展开面板至少多宽；nil 用默认的最小宽度。
    var panelWidth: CGFloat? { get }
    func panelVisibilityChanged(_ visible: Bool)
    /// 右键菜单项。不用子菜单：含子菜单的菜单长不出来，只能单独弹出。
    func menuItems() -> [NSMenuItem]
    func drop(_ urls: [URL])
    /// 单击用来做事、不展开面板的（计时器）：面板从右键菜单里打开。
    var actsOnClick: Bool { get }
    /// 指针停在上面滚动。往上推是正数，1 是从头到尾。
    func scroll(_ step: Double)
}

extension DockWidget {
    var isShown: Bool { true }
    var acceptsFileDrops: Bool { false }
    func drawStill(in rect: CGRect, span: Int, base: CGFloat) { draw(in: rect, span: span, base: base) }
    func liveSource(size: CGSize, span: Int, base: CGFloat) -> PondSource? { nil }
    func makePanelContent(width: CGFloat) -> NSView? { nil }
    var panelWidth: CGFloat? { nil }
    func panelVisibilityChanged(_ visible: Bool) {}
    func drop(_ urls: [URL]) {}
    var actsOnClick: Bool { false }
    func scroll(_ step: Double) {}
}

/// 小组件种类：名称、支持的格数、默认格数与构造方法。
struct DockWidgetKind {
    let kind: String
    let name: String
    let spans: [Int]
    let defaultSpan: Int
    /// 设置里卡片上的一句话：能拿它做什么。
    let purpose: String
    /// 只能放一个（再放一个没有意义）：已添加时卡片上的加号变成减号。
    var single = false
    /// 不一直在栏上的，什么时候才出现。
    var appears: String?
    let make: @MainActor (ShelfModule) -> DockWidget
    /// 设置里卡片上的样子，内容是固定的样例：不读日历、磁盘，也不开始采样。
    let sample: @MainActor (_ rect: CGRect, _ span: Int, _ base: CGFloat) -> Void

    /// 新添加的一个。系统状态要写明看哪一项：没写的是旧布局里的“全部”，读到时会改成全局状态。
    func newModule() -> ShelfModule {
        ShelfModule(kind: kind, span: defaultSpan, display: kind == ShelfModule.systemStatus ? SystemStatusWidget.Display.memory.rawValue : nil)
    }
}

/// 栏上样子的公共画法：与 App 图标同样的圆角卡片和字号，深浅色随系统。
@MainActor
enum DockWidgetDrawing {
    static var isDark: Bool { NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    /// 单色符号，居中画在 center。
    static func symbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .medium, color: NSColor, center: CGPoint) {
        draw(symbol: NSImage(systemSymbolName: name, accessibilityDescription: nil), pointSize: pointSize, weight: weight, color: color, center: center)
    }

    static func draw(symbol image: NSImage?, pointSize: CGFloat, weight: NSFont.Weight = .medium, color: NSColor, center: CGPoint) {
        guard let symbol = image?.withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) else { return }
        let size = symbol.size, appearance = NSAppearance.currentDrawing()
        let tinted = NSImage(size: size, flipped: false) { bounds in
            appearance.performAsCurrentDrawingAppearance { symbol.draw(in: bounds); color.set(); bounds.fill(using: .sourceIn) }
            return true
        }
        tinted.draw(in: CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// 隔空投送的系统图标：公开符号里没有，从系统私有符号取，取不到用相近的电波。
    static let airDropSymbol: NSImage? = {
        let selector = NSSelectorFromString("imageWithPrivateSystemSymbolName:accessibilityDescription:"), type = NSImage.self as AnyObject
        if type.responds(to: selector), let image = type.perform(selector, with: "airdrop", with: nil)?.takeUnretainedValue() as? NSImage { return image }
        return NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: nil)
    }()

    /// 栏上样子的位图：按当前外观画，像素密度 4 倍，悬停放大到 62 点也清楚。
    static func image(size: CGSize, draw: (CGRect) -> Void) -> NSImage {
        let scale: CGFloat = 4
        let image = NSImage(size: size)
        guard size.width > 0, size.height > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((size.width * scale).rounded(.up)),
                                         pixelsHigh: Int((size.height * scale).rounded(.up)), bitsPerSample: 8, samplesPerPixel: 4,
                                         hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return image }
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return image }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance { draw(CGRect(origin: .zero, size: size)) }
        NSGraphicsContext.restoreGraphicsState()
        image.addRepresentation(rep)
        return image
    }
}

/// 小组件里用到的文件与 App 图标：在后台画成位图再用。主线程上直接画系统图标会同步等图标服务回复，
/// 实测展开系统状态面板时卡 80～170 毫秒。
@MainActor
final class DockWidgetIconCache {
    static let shared = DockWidgetIconCache()
    private var images: [String: NSImage] = [:]
    private var waiters: [String: [@MainActor () -> Void]] = [:]

    /// 画好的图标；还没画好时返回 nil，画好后回调一次。
    func icon(forFile path: String, then: @escaping @MainActor () -> Void) -> NSImage? {
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let key = (dark ? "d\n" : "l\n") + path
        if let image = images[key] { return image }
        if waiters[key] != nil { waiters[key]?.append(then); return nil }
        waiters[key] = [then]
        Task.detached(priority: .userInitiated) {
            let image = Self.render(path: path, dark: dark)
            await MainActor.run {
                let cache = DockWidgetIconCache.shared
                // 画不出来也记一张空图，免得每次重画都再请求一遍。
                cache.images[key] = image.map { NSImage(cgImage: $0, size: NSSize(width: 32, height: 32)) } ?? NSImage(size: NSSize(width: 32, height: 32))
                if cache.images.count > 300 { cache.images.removeAll() }
                for waiter in cache.waiters.removeValue(forKey: key) ?? [] { waiter() }
            }
        }
        return nil
    }

    nonisolated private static func render(path: String, dark: Bool) -> CGImage? {
        guard let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: path)
        let pixels = 128
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        graphics.imageInterpolation = .high
        appearance.performAsCurrentDrawingAppearance { icon.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels)) }
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}

/// 管理所有小组件：随配置增删、画栏上的样子、处理单击与右键、承载展开面板。
@MainActor
final class DockWidgetController {
    /// 可添加的小组件，按设置里卡片的顺序，一行四个：时间、状态、随手用、其余。
    static let kinds: [DockWidgetKind] = [
        DockWidgetKind(kind: ShelfModule.nextMeeting, name: "今天", spans: [1, 2], defaultSpan: 1, purpose: "下一场会议和待办", single: true) { NextMeetingWidget(module: $0) }
            sample: { rect, span, _ in DayTile.draw(DayTile.sample, in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.clock, name: "时钟", spans: [1, 2], defaultSpan: 2, purpose: "时间和其他城市") { ClockWidget(module: $0) }
            sample: { rect, span, _ in ClockWidget.draw(ClockWidget.sampleDate, in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.timer, name: "计时器", spans: [1, 2], defaultSpan: 2, purpose: "倒计时和秒表", single: true) { TimerWidget(module: $0) }
            sample: { rect, span, _ in TimerWidget.draw(.init(time: "5:00"), in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.days, name: "日期倒计时", spans: [1, 2], defaultSpan: 2, purpose: "离重要的日子几天") { DayWidget(module: $0) }
            sample: { rect, span, _ in DayWidget.draw(.sample, in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.systemStatus, name: "系统状态", spans: [1, 2], defaultSpan: 1, purpose: "CPU 或内存占用") { SystemStatusWidget(module: $0) }
            sample: { rect, span, _ in SystemStatusWidget.drawStillLevel(in: rect, span: span, SystemStatusWidget.sample) },
        DockWidgetKind(kind: ShelfModule.systemOverview, name: "全局状态", spans: [2, 4], defaultSpan: 2, purpose: "几项占用一起看", single: true) { SystemStatusWidget(module: $0) }
            sample: { rect, span, _ in SystemStatusWidget.drawColumns(in: rect, span: span, cpu: 0.24, memory: 0.62, battery: .init(level: 0.78, isCharging: false)) },
        DockWidgetKind(kind: ShelfModule.aiUsage, name: "AI 用量", spans: [1, 2], defaultSpan: 2, purpose: "各家额度用了多少") { AIUsageWidget(module: $0) }
            sample: { rect, span, _ in AIUsageWidget.drawSample(in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.batteries, name: "设备电量", spans: [1, 2], defaultSpan: 2, purpose: "耳机鼠标还剩多少电", appears: "连上设备") { BatteryWidget(module: $0) }
            sample: { rect, span, _ in BatteryWidget.draw(DeviceBattery.shown(BatteryWidget.sample, hidden: [], span: span), in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.fileShelf, name: "收纳栏", spans: [1, 2], defaultSpan: 1, purpose: "临时放文件，随时拖走", single: true) { FileShelfWidget(module: $0) }
            sample: { rect, _, _ in FileShelfWidget.drawSample(in: rect) },
        DockWidgetKind(kind: ShelfModule.shortcuts, name: "快捷指令", spans: [1, 2, 4], defaultSpan: 2, purpose: "点一下就运行") { ShortcutsWidget(module: $0) }
            sample: { rect, span, _ in ShortcutsWidget.drawSample(in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.quickControls, name: "快速控制", spans: [1, 2], defaultSpan: 2, purpose: "常用开关放在一块面板里", single: true) { QuickControlsWidget(module: $0) }
            sample: { rect, span, _ in QuickControlsWidget.draw(in: rect, span: span, lit: [.awake, .icons]) },
        DockWidgetKind(kind: ShelfModule.sound, name: "声音", spans: [1, 2], defaultSpan: 2, purpose: "滚动调音量，换设备", single: true) { SoundWidget(module: $0) }
            sample: { rect, span, _ in SoundWidget.draw(in: rect, span: span, symbol: "laptopcomputer", name: "本机扬声器", volume: 58) },
        DockWidgetKind(kind: ShelfModule.weather, name: "天气", spans: [1, 2], defaultSpan: 2, purpose: "现在和接下来几天") { WeatherWidget(module: $0) }
            sample: { rect, span, _ in WeatherWidget.draw(.init(temperature: 24, note: "杭州", code: 0, line: "杭州 晴", high: 29, low: 18), in: rect, span: span) },
        DockWidgetKind(kind: ShelfModule.disks, name: "外接磁盘", spans: [1], defaultSpan: 1, purpose: "看剩余空间，一键推出", single: true, appears: "插上磁盘") { DiskWidget(module: $0) }
            sample: { rect, _, _ in DiskWidget.drawIcon(in: rect) },
    ]
    static func kind(_ name: String) -> DockWidgetKind? { kinds.first { $0.kind == name } }
    /// 右键菜单里大小的名称。
    static func sizeName(_ span: Int) -> String { [1: "小号", 2: "中号"][span] ?? "大号" }

    /// 只有图片或提示文字变了：应用栏原地换图，不重排。
    var onRuntimeChange: (([DockDisplayItem]) -> Void)?
    /// 有小组件要出现或消失：应用栏重新排布。
    var onItemsChange: (() -> Void)?
    /// 某个小组件的配置变了（附状态说明），由应用控制器存盘。
    var onModuleChange: ((ShelfModule, String) -> Void)?
    /// 小组件自己做的改动，不是用户操作：同样存盘，不占用撤销。
    var onAutomaticChange: ((ShelfModule, String) -> Void)?
    /// 日期倒计时里的日子变了，由应用控制器存盘。
    var onDaysChange: (([CountdownDay], String) -> Void)?
    private var days: [CountdownDay] = []
    /// 右键菜单里选了要在面板里做的事：由应用控制器像单击一样展开。
    var onOpenRequest: ((String) -> Void)?
    /// 面板里点了设置：打开设置里的小组件页，选中这一个。
    var onSettingsRequest: ((String) -> Void)?
    var onDownloads: ((String, [DownloadedFile]) -> Void)?
    /// 计时器到点响铃（给出定的时长），或铃声停了（nil）。
    var onRing: ((String, TimeInterval?) -> Void)?
    /// 展开面板显示或收起。
    var onPanelVisibility: ((Bool) -> Void)?

    private var widgets: [UUID: DockWidget] = [:]
    private var order: [UUID] = []
    /// 栏上现在没显示的小组件。
    private var hidden: Set<UUID> = []
    private var rendered: [UUID: (image: NSImage, span: Int, base: CGFloat)] = [:]
    private var position = DockPosition.bottom
    private var base: CGFloat = 37
    private let panel = DockWidgetPanel()
    private var themeObserver: NSObjectProtocol?

    init() {
        panel.onVisibility = { [weak self] visible, uuid in
            guard let self else { return }
            if let uuid { self.widgets[uuid]?.panelVisibilityChanged(visible) }
            self.onPanelVisibility?(visible)
        }
        // 深浅色切换：位图是按旧外观画的，全部重画。
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 系统先发通知、稍后才更新 NSApp 的外观，晚一拍再画。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.redrawAll() }
            }
        }
    }

    var isPanelVisible: Bool { panel.isVisible }
    var openedID: String? { panel.currentUUID.map { "module:" + $0.uuidString } }

    func widget(for id: String) -> DockWidget? { uuid(of: id).flatMap { widgets[$0] } }
    private func uuid(of id: String) -> UUID? {
        guard id.hasPrefix("module:") else { return nil }
        return UUID(uuidString: String(id.dropFirst(7)))
    }

    /// 随配置增删小组件；未知种类（以后版本加的）不显示。
    /// days 是日期倒计时共用的那份日子；nil 为不变。
    func sync(_ modules: [ShelfModule], days: [CountdownDay]? = nil) {
        if let days { self.days = days }
        let known = modules.filter { Self.kind($0.kind) != nil }
        let ids = Set(known.map(\.uuid))
        for (uuid, _) in widgets where !ids.contains(uuid) {
            if widgets.removeValue(forKey: uuid) is TimerWidget { onRing?("module:" + uuid.uuidString, nil) }
            rendered.removeValue(forKey: uuid)
            if panel.currentUUID == uuid { panel.hide() }
        }
        for module in known {
            if let existing = widgets[module.uuid] {
                // 只换了位置（after）时内容不变，不重画。
                var content = existing.module
                content.after = module.after
                if content != module { rendered.removeValue(forKey: module.uuid) }
                if existing.module != module { existing.module = module }
                continue
            }
            guard let kind = Self.kind(module.kind) else { continue }
            let widget = kind.make(module)
            let uuid = module.uuid
            widget.onContentChange = { [weak self] in self?.contentChanged(uuid) }
            widget.onModuleChange = { [weak self] module, message in self?.onModuleChange?(module, message) }
            widget.onOpenRequest = { [weak self] in self?.onOpenRequest?(module.id) }
            (widget as? AIUsageWidget)?.onSettingsRequest = { [weak self] in self?.onSettingsRequest?(module.id) }
            (widget as? FileShelfWidget)?.onAutomaticChange = { [weak self] module, message in self?.onAutomaticChange?(module, message) }
            (widget as? FileShelfWidget)?.onDownloads = { [weak self] in self?.onDownloads?(module.id, $0) }
            (widget as? DayWidget)?.onDaysChange = { [weak self] in self?.onDaysChange?($0, $1) }
            (widget as? TimerWidget)?.onRing = { [weak self] in self?.onRing?(module.id, $0) }
            widget.onPanelContentChange = { [weak self] in
                guard let self, self.panel.currentUUID == uuid else { return }
                self.panel.refit()
            }
            widgets[uuid] = widget
        }
        order = known.map(\.uuid)
        for case let widget as DayWidget in widgets.values { widget.days = self.days }
    }

    /// 新加的一个。能选看什么的几种（AI 用量、设备电量、日期倒计时、天气、时钟）已经放了时，新的看还没放上去的，大小照旧的，挨着放；返回要插在哪个后面。
    func newModule(_ kind: DockWidgetKind) -> (module: ShelfModule, beside: UUID?) {
        var module = kind.newModule()
        let placed = order.compactMap { widgets[$0] }.filter { $0.module.kind == kind.kind }
        guard Self.isRepeatable(kind.kind), let last = placed.last else { return (module, nil) }
        module.span = last.module.span; module.after = last.module.after
        if kind.kind == ShelfModule.systemStatus {
            // 看还没放上去的那一项；两项都有了不再给加（见 canAdd）。
            let shown = placed.map { SystemStatusWidget.display(of: $0.module) }
            module = SystemStatusWidget.module(module, showing: shown.contains(.memory) ? .cpu : .memory)
        } else if let usage = last as? AIUsageWidget {
            module.display = AIUsageChoice.another(shown: placed.compactMap { ($0 as? AIUsageWidget)?.shown }, among: usage.options).stored
        } else if let battery = last as? BatteryWidget {
            let seen = Set(placed.compactMap { ($0 as? BatteryWidget)?.visible }.joined().map(\.name))
            if battery.devices.contains(where: { !seen.contains($0.name) }) { module.hiddenDevices = seen.sorted() }
        } else if let day = last as? DayWidget {
            let seen = Set(placed.compactMap { ($0 as? DayWidget)?.shown?.id })
            module.display = day.upcoming.first { !seen.contains($0.id) }?.id.uuidString
        } else if last is WeatherWidget || last is ClockWidget {
            // 城市照抄一份，把还没放上去的那个排到最前。
            module.places = last.module.places
            func places(_ module: ShelfModule) -> [ShelfPlace] { kind.kind == ShelfModule.clock ? module.clockPlaces : module.places ?? [.here] }
            let shown = placed.compactMap { places($0.module).first }
            if let next = places(module).firstIndex(where: { !shown.contains($0) }) { module.movePlace(from: next, to: 0) }
        }
        return (module, last.module.uuid)
    }

    /// 放几个有用的：各看各的。设置里放着时仍有加号。
    static func isRepeatable(_ kind: String) -> Bool {
        [ShelfModule.aiUsage, ShelfModule.batteries, ShelfModule.days, ShelfModule.weather, ShelfModule.clock, ShelfModule.systemStatus, ShelfModule.shortcuts].contains(kind)
    }

    /// 还能不能再放一个：再放会和栏上的一模一样时不给放。
    static func canAdd(_ kind: DockWidgetKind, to modules: [ShelfModule]) -> Bool {
        let placed = modules.filter { $0.kind == kind.kind }
        if kind.kind == ShelfModule.systemStatus { return Set(placed.map(SystemStatusWidget.display(of:))).count < 2 }
        return placed.isEmpty || !kind.single
    }

    /// 应用栏条目。左右两侧一律按 1 格显示（宽小组件的横排内容竖着放不下）。
    func displayItems(position: DockPosition, iconSize: CGFloat) -> [DockDisplayItem] {
        self.position = position; base = iconSize
        hidden = Set(order.filter { widgets[$0]?.isShown == false })
        return order.compactMap { uuid in hidden.contains(uuid) ? nil : widgets[uuid].map { item(uuid, $0) } }
    }

    /// 加进来了但此刻不在栏上的小组件，排序时保留它们原来的位置。
    var hiddenIDs: Set<String> { Set(hidden.map { "module:" + $0.uuidString }) }

    /// 小组件此刻可选的格数；左右两侧一律按 1 格显示，不能选。
    func spans(for id: String, position: DockPosition) -> [Int] {
        guard position == .bottom, let widget = widget(for: id) else { return [1] }
        return Self.kind(widget.module.kind)?.spans ?? [1]
    }

    /// 样例画成的图。
    static func sampleImage(_ kind: DockWidgetKind, span: Int, base: CGFloat) -> NSImage { still(span: span, base: base) { kind.sample($0, span, base) } }
    private static func still(span: Int, base: CGFloat, draw: (CGRect) -> Void) -> NSImage {
        DockWidgetDrawing.image(size: CGSize(width: DockMotionLayout.extent(span: span, base: base, gap: DockMotionMetrics(iconSize: base).gap), height: base), draw: draw)
    }

    /// 设置里某种大小的样子：放着的画它现在的内容，没放的、此刻不在栏上的用样例。
    func preview(_ kind: DockWidgetKind, id: String?, span: Int, base: CGFloat) -> NSImage {
        guard let widget = id.flatMap(widget(for:)), widget.isShown else { return Self.sampleImage(kind, span: span, base: base) }
        return Self.still(span: span, base: base) { widget.drawStill(in: $0, span: span, base: base) }
    }

    /// 设置里示意 Dock 上的样子，按 base 点高画；没插磁盘的外接磁盘用样例。
    func stillImage(for id: String, base: CGFloat) -> (image: NSImage, span: Int)? {
        guard let widget = widget(for: id), let kind = Self.kind(widget.module.kind) else { return nil }
        let span = effectiveSpan(widget)
        return (preview(kind, id: id, span: span, base: base), span)
    }

    /// 存下的格数现在选不了（以前的版本能选更宽的），用不超过它的最大一档。
    private func effectiveSpan(_ widget: DockWidget) -> Int {
        let spans = spans(for: widget.module.id, position: position)
        return spans.filter { $0 <= widget.module.span }.max() ?? spans.min() ?? 1
    }

    private func item(_ uuid: UUID, _ widget: DockWidget) -> DockDisplayItem {
        let span = effectiveSpan(widget)
        let image: NSImage
        if let cached = rendered[uuid], cached.span == span, cached.base == base { image = cached.image }
        else {
            let size = CGSize(width: DockMotionLayout.extent(span: span, base: base, gap: DockMotionMetrics(iconSize: base).gap), height: base)
            let base = self.base
            image = DockWidgetDrawing.image(size: size) { rect in widget.draw(in: rect, span: span, base: base) }
            rendered[uuid] = (image, span, base)
        }
        var item = DockDisplayItem(id: widget.module.id, name: widget.summary, icon: image, isRunning: false, isGroup: false,
                                   section: .files, acceptsFileDrops: widget.acceptsFileDrops)
        item.span = span
        item.liveSource = widget.liveSource(size: image.size, span: span, base: base)
        return item
    }

    private func contentChanged(_ uuid: UUID) {
        guard let widget = widgets[uuid] else { return }
        rendered.removeValue(forKey: uuid)
        guard widget.isShown != hidden.contains(uuid) else {
            if !widget.isShown, panel.currentUUID == uuid { panel.hide() }
            onItemsChange?(); return
        }
        if widget.isShown { onRuntimeChange?([item(uuid, widget)]) }
    }

    /// 深浅色换了：位图是按旧外观画的，全部重画。
    func redrawAll() {
        rendered.removeAll()
        onRuntimeChange?(order.compactMap { uuid in hidden.contains(uuid) ? nil : widgets[uuid].map { item(uuid, $0) } })
    }

    /// 单击小组件；byMenu 是从右键菜单里打开，不管单击做什么，直接展开面板。要展开面板时才调用 anchor 取应用栏上的位置（屏幕坐标）。
    func open(_ id: String, position: DockPosition, byMenu: Bool = false, site: DockGrowthSite? = nil, anchor: () -> CGRect?) {
        guard let uuid = uuid(of: id), let widget = widgets[uuid] else { return }
        let unit = DockMotionIcon.lastActivation.flatMap { $0.id == id ? $0.unit : nil }
        DockMotionIcon.lastActivation = nil
        // 单击用来做事的，面板开着时点栏上照样做事、面板留着；其余的再点一次收起。
        if panel.currentUUID == uuid, panel.isVisible, byMenu || !widget.actsOnClick { panel.hide(); return }
        guard byMenu || widget.activate(unit: unit, span: effectiveSpan(widget)), let rect = anchor() else { return }
        panel.show(widget: widget, uuid: uuid, anchor: rect, position: position, site: site)
    }

    func updateAnchor(_ anchor: CGRect) { panel.updateAnchor(anchor) }

    func hidePanel(animated: Bool = true) { panel.hide(animated: animated) }

    func drop(_ urls: [URL], on id: String) { widget(for: id)?.drop(urls) }
    func actsOnClick(_ id: String) -> Bool { widget(for: id)?.actsOnClick == true }
    func scroll(_ id: String, step: Double) { widget(for: id)?.scroll(step) }

    /// 右键菜单里小组件自己的项和大小。左右两侧一律按 1 格显示，不提供大小。
    func menuItems(for id: String, position: DockPosition) -> [NSMenuItem] {
        guard let widget = widget(for: id) else { return [] }
        var items = widget.menuItems()
        let spans = spans(for: id, position: position)
        guard spans.count > 1 else { return items }
        if !items.isEmpty { items.append(.separator()) }
        for span in spans {
            let choice = ShelfMenuItem(Self.sizeName(span)) { [weak self, weak widget] in
                guard var changed = widget?.module, changed.span != span else { return }
                changed.span = span
                self?.onModuleChange?(changed, "小组件大小已更新。")
            }
            choice.state = widget.module.span == span ? .on : .off
            items.append(choice)
        }
        return items
    }
}

@MainActor final class DockWidgetPanelWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// 面板内容执行完动作（打开文件、切换 App）后请求收起。
    var onRequestClose: (() -> Void)?
    /// 面板里撑开着右键菜单：按键先给它；点没人处理的地方就合拢。
    weak var rowMenus: (any PanelRowMenuContent)?
    override func keyDown(with event: NSEvent) { if rowMenus?.handleMenuKey(event) != true { super.keyDown(with: event) } }
    override func mouseDown(with event: NSEvent) { if rowMenus?.closeRowMenu() != true { super.mouseDown(with: event) } }
}

extension NSView {
    /// 小组件面板里的内容请求收起面板。
    @MainActor func closeWidgetPanel() { (window as? DockWidgetPanelWindow)?.onRequestClose?() }
}

/// 小组件的展开面板：与分组面板、文件堆栈一样从应用栏玻璃里长出；够宽时与小组件同宽。
@MainActor
final class DockWidgetPanel {
    static let padding: CGFloat = 14
    var onVisibility: ((Bool, UUID?) -> Void)?
    private(set) var currentUUID: UUID?
    private weak var widget: DockWidget?
    private var window: DockWidgetPanelWindow?
    private var surface: PopupSurfaceView?
    private var presentation: PopupPresentation?
    private let container = NSView()
    private var content: NSView?
    private var rowMenus: (any PanelRowMenuContent)? { content as? any PanelRowMenuContent }
    private var anchor = CGRect.zero
    private var position = DockPosition.bottom
    private var site: DockGrowthSite?
    private var monitors: [Any] = []
    private var generation = 0
    private(set) var isVisible = false

    func show(widget: DockWidget, uuid: UUID, anchor: CGRect, position: DockPosition, site: DockGrowthSite? = nil) {
        removeMonitors()
        let switching = isVisible && currentUUID != uuid
        if switching, let previous = currentUUID { onVisibility?(false, previous) }
        let announce = !isVisible || switching
        generation += 1
        self.widget = widget; currentUUID = uuid; self.anchor = anchor; self.position = position; self.site = site
        if window == nil { makeWindow() }
        guard let window, let presentation else { return }
        window.title = "DockApex · 小组件"
        let width = DockWidgetPanelGeometry.layout(anchor: anchor, contentHeight: 1, position: position, visible: visibleFrame(), minimumWidth: minimumWidth).frame.width
        content?.removeFromSuperview()
        content = widget.makePanelContent(width: width - Self.padding * 2)
        if let content { container.addSubview(content) }
        window.rowMenus = rowMenus
        rowMenus?.menuRoom = { [weak self] in self?.presentation?.maximumHeight }
        rowMenus?.onMenusChange = { [weak self] in self?.refit() }
        apply(animated: false)
        isVisible = true
        if announce { onVisibility?(true, uuid) }
        presentation.present()
        installMonitors()
    }

    /// 面板内容变化（例如收纳栏删了文件）：按新高度平滑改尺寸。
    func refit() {
        guard isVisible else { return }
        apply(animated: true)
    }

    func updateAnchor(_ anchor: CGRect) {
        guard isVisible, anchor != self.anchor else { return }
        self.anchor = anchor
        apply(animated: true)
    }

    func hide(animated: Bool = true) {
        guard isVisible else { return }
        isVisible = false
        generation += 1
        rowMenus?.menus.freeze()
        removeMonitors()
        let uuid = currentUUID
        onVisibility?(false, uuid)
        presentation?.dismiss(animated: animated) { [weak self] in
            guard let self, !self.isVisible else { return }
            self.content?.removeFromSuperview(); self.content = nil
            self.currentUUID = nil
        }
    }

    private func visibleFrame() -> CGRect {
        let midpoint = CGPoint(x: anchor.midX, y: anchor.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(midpoint) }
            ?? NSScreen.screens.first { $0.frame.intersects(anchor) } ?? NSScreen.main ?? NSScreen.screens.first
        return screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private var minimumWidth: CGFloat { widget?.panelWidth ?? DockWidgetPanelGeometry.minimumWidth }

    private func apply(animated: Bool) {
        guard let presentation, let surface else { return }
        presentation.site = site
        var height = (content?.fittingSize.height ?? 40) + Self.padding * 2
        if let menus = rowMenus?.menus {
            let room = presentation.maximumHeight
            height = menus.panelHeight(base: min(height, room ?? .infinity), limit: room ?? 0)
        }
        presentation.ridesTopOnResize = rowMenus?.menus.isEmpty != false
        let layout = DockWidgetPanelGeometry.layout(anchor: anchor, contentHeight: height, position: position, visible: visibleFrame(), minimumWidth: minimumWidth)
        let showsArrow = layout.showsArrow && !surface.usesDockGlass
        if animated, presentation.showsArrow == showsArrow {
            presentation.resizeVisible(to: layout.frame, anchor: anchor, position: position)
        } else {
            presentation.showsArrow = showsArrow
            presentation.setLayout(frame: layout.frame, anchor: anchor, position: position)
        }
        layoutContent()
    }

    private func layoutContent() {
        var area = container.bounds.insetBy(dx: Self.padding, dy: Self.padding)
        // 右键菜单撑开、合拢途中跟着玻璃上沿走。
        if let menus = rowMenus?.menus, !menus.isEmpty { area.size.height = menus.height - Self.padding * 2 }
        if let canvas = content as? GlassCanvasView { canvas.place(in: area) } else { content?.frame = area }
    }

    private func advanceMenus(delta: TimeInterval, reduceMotion: Bool) -> Bool {
        guard let rowMenus, !rowMenus.menus.isEmpty, !rowMenus.menus.isFrozen else { return false }
        let moving = rowMenus.menus.step(delta, reduceMotion: reduceMotion)
        layoutContent()
        rowMenus.placeMenus()
        return moving
    }

    private func makeWindow() {
        let window = DockWidgetPanelWindow(contentRect: CGRect(x: 0, y: 0, width: 160, height: 120),
                                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = true
        // 与文件堆栈一致：高于应用栏，内容不被遮住。
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 3)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        let surface = PopupSurfaceView(content: container, radius: DockGlassGrownShape.topRadius, dockGlass: true)
        window.contentView = surface
        window.onRequestClose = { [weak self] in self?.hide() }
        self.window = window; self.surface = surface
        let presentation = PopupPresentation(panel: window, surface: surface, onLayout: { [weak self] in self?.layoutContent() })
        presentation.onGrowthFrame = { [weak self] delta, reduceMotion in self?.advanceMenus(delta: delta, reduceMotion: reduceMotion) ?? false }
        presentation.onEvicted = { [weak self] in self?.hide(animated: false) }
        self.presentation = presentation
    }

    /// 点面板外、按 Esc 收起；点应用栏上的同一个小组件由应用栏的单击处理（切换收起）。
    private func installMonitors() {
        let token = generation
        let openedAt = ProcessInfo.processInfo.systemUptime
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.generation == token else { return false }
                if event.type != .keyDown, event.timestamp > 0, event.timestamp < openedAt { return false }
                if event.type != .keyDown, self.presentation?.canvasClickOutsideContent(event) != nil {
                    self.hide()
                    return true
                }
                if event.window === self.window { self.presentation?.finishOpeningForInteraction() }
                // 输入法正在选字时，Esc 是取消选字。
                if event.type == .keyDown, (self.window?.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
                if event.type == .keyDown, event.keyCode == 53 { if self.rowMenus?.closeRowMenu() != true { self.hide() }; return true }
                // 点外面先合拢菜单，再点一次才收起。
                if event.type != .keyDown, event.window !== self.window, NSApp.modalWindow == nil, self.rowMenus?.closeRowMenu() == true { return false }
                if event.type != .keyDown, event.window !== self.window,
                   event.window?.title.hasPrefix("DockApex · 应用栏") != true, event.window?.title.hasPrefix("DockApex · 菜单") != true {
                    self.hide()
                }
                return false
            }
            return consumed ? nil : event
        }) { monitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] event in
            let timestamp = event.timestamp
            Task { @MainActor [weak self] in
                guard let self, self.generation == token, timestamp == 0 || timestamp >= openedAt else { return }
                if self.rowMenus?.closeRowMenu() == true { return }
                self.hide()
            }
        }) { monitors.append(global) }
    }

    private func removeMonitors() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
    }
}
