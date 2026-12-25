import AppKit

/// 应用栏与分组面板里图标的右键菜单，和原生 Dock 菜单一样带指向图标的箭头。
/// 原生 Dock 的菜单由 DockHelper 用 NSMenu 私有方法 `_popUpMenuRelativeToRect:inView:preferredEdge:` 弹出：
/// 箭头与外框是同一块玻璃，外框圆角 12、高亮内缩 5、圆角 7、行高 24（10-26 实测）。这里用同一方法，
/// 外观、点选、按住拖到项上松开与键盘都交给系统菜单，菜单打开、关闭照常通知菜单的委托。
/// 系统没有这个方法时退回系统弹出框：菜单项仍由 NSMenu 构建（标题、分隔线、勾选、小图、可用状态与动作），
/// 这里负责显示、点选、按住拖到项上松开、键盘与关闭，并同样通知委托。
@MainActor
final class DockMenuPopover: NSObject, NSPopoverDelegate {
    static let shared = DockMenuPopover()

    /// 弹出带箭头的系统菜单，菜单收起后才返回。签名与实测不符时不用，免得按错的参数调用；
    /// macOS 26 以前没实测过这个方法弹出的样子，沿用弹出框。
    private static let systemPopUp: ((NSMenu, CGRect, NSView, NSRectEdge) -> Void)? = {
        guard #available(macOS 26.0, *) else { return nil }
        let selector = NSSelectorFromString("_popUpMenuRelativeToRect:inView:preferredEdge:")
        guard let method = class_getInstanceMethod(NSMenu.self, selector),
              let encoding = method_getTypeEncoding(method),
              String(cString: encoding) == "B64@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16@48Q56" else { return nil }
        typealias PopUp = @convention(c) (NSMenu, Selector, CGRect, NSView, UInt) -> Bool
        let popUp = unsafeBitCast(method_getImplementation(method), to: PopUp.self)
        return { menu, rect, view, edge in _ = popUp(menu, selector, rect, view, UInt(edge.rawValue)) }
    }()

    private var popover: NSPopover?
    private var menu: NSMenu?
    private var list: DockMenuListView?
    private var monitors: [Any] = []
    private var onClose: (() -> Void)?
    /// 由按下（右键或长按）打开、按键还没松开：此时拖到项上松开即选中。
    private var pressActive = false
    /// 打开前在前台的 App；系统不支持补防激活标记、点选让本应用变成活跃时，关闭后交还。
    private var previousApp: NSRunningApplication?
    /// 等运行循环弹出的系统菜单（上下已换算成系统菜单的算法）。
    private var systemRequest: (menu: NSMenu, view: NSView, rect: CGRect, edge: NSRectEdge)?
    /// 系统菜单正在跟踪（弹出调用还没返回）。
    private var systemTracking = false

    var isShown: Bool { menu != nil }

    func show(_ menu: NSMenu, from view: NSView, rect: NSRect, edge: NSRectEdge, byPress: Bool, keyboard: Bool,
              onClose: (() -> Void)? = nil) {
        close()
        self.menu = menu
        self.onClose = onClose
        if Self.systemPopUp != nil {
            systemRequest = (menu, view, rect, Self.systemEdge(edge, in: view))
            scheduleSystemMenu()
            return
        }
        menu.delegate?.menuWillOpen?(menu)
        pressActive = byPress
        previousApp = NSWorkspace.shared.frontmostApplication
        let list = DockMenuListView(menu: menu) { [weak self] index in self?.activate(index) }
        self.list = list
        (menu as? ShelfApplicationMenu)?.onItemsChanged = { [weak self] in self?.reload() }
        let controller = NSViewController()
        controller.view = list
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.contentSize = list.fittingSize
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self
        self.popover = popover
        popover.show(relativeTo: rect, of: view, preferredEdge: edge)
        if let window = list.window {
            // 与系统菜单一样点选时不激活本应用、不抢走当前 App 的键盘焦点。
            if let panel = window as? NSPanel { panel.preventActivation(); panel.becomesKeyOnlyIfNeeded = !keyboard }
            if keyboard { window.makeKey(); window.makeFirstResponder(list); list.highlightFirst() }
        }
        installMonitors()
    }

    func close() {
        DockMotionSurface.closeOpenMenu()
        guard let menu else { return }
        self.menu = nil
        systemRequest = nil
        let closed = onClose
        onClose = nil
        if let popover {
            self.popover = nil
            for monitor in monitors { NSEvent.removeMonitor(monitor) }
            monitors = []
            (menu as? ShelfApplicationMenu)?.onItemsChanged = nil
            popover.close()
            list = nil; pressActive = false
            if NSApp.isActive, let previousApp, previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApp.activate()
            }
            previousApp = nil
            menu.delegate?.menuDidClose?(menu)
        } else if systemTracking {
            // 系统菜单退出跟踪时自己通知委托。
            menu.cancelTracking()
        }
        closed?()
    }

    /// 菜单跟踪是嵌套的运行循环，要由运行循环本身调用：在主队列的任务里跟踪，期间主队列与主线程任务都不执行。
    private func scheduleSystemMenu() {
        RunLoop.main.perform(inModes: [.common]) { [weak self] in MainActor.assumeIsolated { self?.popUpSystemMenu() } }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func popUpSystemMenu() {
        // 上一个系统菜单已取消、还没退出跟踪时先不弹，等它退出，免得新菜单嵌在旧菜单的跟踪里。
        guard !systemTracking, let request = systemRequest, request.menu === menu, let popUp = Self.systemPopUp else { return }
        systemRequest = nil
        systemTracking = true
        let tip = Self.arrowTip(of: request.rect, in: request.view, edge: request.edge)
        let observers = [
            NotificationCenter.default.addObserver(forName: MenuGrowIn.willOpen, object: request.menu, queue: nil) { _ in
                MainActor.assumeIsolated { MenuGrowIn.start(from: tip) }
            },
            NotificationCenter.default.addObserver(forName: MenuGrowIn.willEndTracking, object: request.menu, queue: nil) { _ in
                MainActor.assumeIsolated { MenuGrowIn.menuClosing() }
            }
        ]
        popUp(request.menu, request.rect, request.view, request.edge)
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        systemTracking = false
        // 选中、点外面或 Esc 收起：没被 close() 收过就补上关闭回调。
        if menu === request.menu { close() }
        if systemRequest != nil { scheduleSystemMenu() }
    }

    /// 箭尖的屏幕坐标：锚点矩形朝向菜单那条边的中点（系统菜单的箭头对准锚点中心）。
    private static func arrowTip(of rect: CGRect, in view: NSView, edge: NSRectEdge) -> CGPoint? {
        guard let window = view.window else { return nil }
        let screen = window.convertToScreen(view.convert(rect, to: nil))
        switch edge {
        case .minY: return CGPoint(x: screen.midX, y: screen.maxY)
        case .maxY: return CGPoint(x: screen.midX, y: screen.minY)
        case .minX: return CGPoint(x: screen.minX, y: screen.midY)
        default: return CGPoint(x: screen.maxX, y: screen.midY)
        }
    }

    /// 系统菜单的上下按屏幕自上而下算：minY 在锚点上方、maxY 在下方，与视图是否翻转无关；左右照常（10-26 实测）。
    private static func systemEdge(_ edge: NSRectEdge, in view: NSView) -> NSRectEdge {
        switch edge {
        case .minY, .maxY: return (edge == .maxY) != view.isFlipped ? .minY : .maxY
        default: return edge
        }
    }

    /// 按住拖动时跟随高亮；返回是否由弹出框处理。
    @discardableResult
    func trackPress(at screenPoint: CGPoint) -> Bool {
        guard pressActive, let list else { return false }
        list.highlight(atScreenPoint: screenPoint)
        return true
    }

    /// 按住后松开：落在可用项上就选中，否则保持打开。返回是否由弹出框处理。
    @discardableResult
    func releasePress(at screenPoint: CGPoint) -> Bool {
        guard pressActive, let list else { return false }
        pressActive = false
        if let index = list.index(atScreenPoint: screenPoint) { activate(index) }
        return true
    }

    private func activate(_ index: Int) {
        guard let menu, menu.items.indices.contains(index), menu.items[index].isEnabled, !menu.items[index].isSeparatorItem else { return }
        close()
        menu.performActionForItem(at: index)
    }

    private func reload() {
        guard let list, let popover else { return }
        list.reload()
        popover.contentSize = list.fittingSize
    }

    private func installMonitors() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            Task { @MainActor [weak self] in self?.close() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks.union(.keyDown), handler: { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, let list = self.list else { return false }
                if event.type == .keyDown { return list.handleKey(event) }
                if event.window !== list.window { self.close() }
                return false
            }
            return consumed ? nil : event
        }) { monitors.append(local) }
    }

    func popoverDidClose(_ notification: Notification) {
        if (notification.object as AnyObject?) === popover { close() }
    }
}

/// 带箭头的系统菜单直接以不透明的完整尺寸上屏，没有出场动画（10-26 实测）。照分组面板的曲线让它从箭尖长出：
/// 菜单将要打开时窗口已建好、尚未定尺寸也未上屏，先设为透明；上屏后先缩到箭尖，再逐帧放大整扇窗口。
/// 缩放用窗口服务器的窗口变换（系统弹出框出场也是缩放整扇窗口）。只缩根图层不行：玻璃另外合成，
/// 用户看到先弹出一个框、内容再长出来（10-27）。收起照系统菜单自己的淡出，开始收起就不再改窗口。
@MainActor
final class MenuGrowIn {
    /// 系统菜单通知委托 menuWillOpen 之后、窗口上屏之前发出。
    static let willOpen = Notification.Name("NSMenuWillOpenNotification")
    /// 开始收起时发出，随后系统约 0.23 秒把窗口透明度淡到 0，淡完才发 NSMenuDidCloseNotification（10-27 实测）。
    static let willEndTracking = Notification.Name("NSMenuWillEndTrackingNotification")
    private static weak var current: MenuGrowIn?

    private let window: NSWindow
    private let tip: CGPoint
    private let spring = PopupSurfaceView.openingSpring("transform")
    private let created = ProcessInfo.processInfo.systemUptime
    private var shownAt: TimeInterval?
    private var closing = false
    private var timer: Timer?

    static func start(from tip: CGPoint?) {
        guard let tip, WindowTransform.set != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let window = NSApp.windows.last(where: { !$0.isVisible && String(describing: type(of: $0)) == "NSPopupMenuWindow" })
        else { return }
        window.alphaValue = 0
        let animation = MenuGrowIn(window: window, tip: tip)
        current = animation
        animation.run()
    }

    static func menuClosing() { current?.beginClosing() }

    init(window: NSWindow, tip: CGPoint) { self.window = window; self.tip = tip }

    func beginClosing() {
        // 还没来得及画第一拍就被取消时，也先缩到箭尖，不能让系统从完整外框开始淡出。
        if shownAt == nil, window.isVisible { place(scale: 0) }
        closing = true
    }

    /// 计时器持有自己直到结束；放在 common 模式，菜单跟踪期间照常运行。
    private func run() {
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [self] _ in MainActor.assumeIsolated { step() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func step() {
        let now = ProcessInfo.processInfo.systemUptime
        guard window.isVisible else {
            // 已收起，或没上屏就被取消：窗口复原，免得复用的窗口下次仍是缩小、透明的。
            if shownAt != nil || closing || now - created > 1 { place(scale: 1); window.alphaValue = 1; finish() }
            return
        }
        guard !closing else { return }
        if shownAt == nil { shownAt = now }
        let elapsed = now - (shownAt ?? now)
        guard elapsed < spring.settlingDuration else { place(scale: 1); window.alphaValue = 1; finish(); return }
        let progress = Self.progress(at: elapsed, spring: spring)
        place(scale: progress)
        // 系统收起固定从 alpha=1 开始淡出。展开再做透明度渐变，快速关闭时就会先变亮一下。
        // 第一拍已缩到箭尖，之后保持正常透明度，只做整窗几何展开，与系统淡出平滑衔接。
        window.alphaValue = 1
    }

    /// 弹簧（初速为 0）从 0 到 1 的位移，与 CASpringAnimation 同一公式。
    private static func progress(at t: TimeInterval, spring: CASpringAnimation) -> CGFloat {
        let omega = sqrt(spring.stiffness / spring.mass)
        let zeta = spring.damping / (2 * sqrt(spring.stiffness * spring.mass))
        guard zeta < 1 else { return 1 - exp(-omega * t) * (1 + omega * t) }
        let damped = omega * sqrt(1 - zeta * zeta)
        return 1 - exp(-zeta * omega * t) * (cos(damped * t) + zeta * omega / damped * sin(damped * t))
    }

    /// 按进度把窗口从箭尖 2 点大小缩放到原尺寸（与分组面板起点相同），箭尖不动。
    private func place(scale progress: CGFloat) {
        guard let set = WindowTransform.set, let screenHeight = NSScreen.screens.first?.frame.height else { return }
        let frame = window.frame
        let x = 2 / max(frame.width, 2) + (1 - 2 / max(frame.width, 2)) * progress
        let y = 2 / max(frame.height, 2) + (1 - 2 / max(frame.height, 2)) * progress
        // 窗口服务器用左上角为原点的屏幕坐标；变换把屏幕坐标换算到窗口坐标。
        let origin = CGPoint(x: frame.minX, y: screenHeight - frame.maxY)
        let pivot = CGPoint(x: min(max(tip.x, frame.minX), frame.maxX), y: screenHeight - min(max(tip.y, frame.minY), frame.maxY))
        set(UInt32(window.windowNumber), CGAffineTransform(a: 1 / x, b: 0, c: 0, d: 1 / y,
                                                           tx: pivot.x - origin.x - pivot.x / x, ty: pivot.y - origin.y - pivot.y / y))
    }

    private func finish() { timer?.invalidate(); timer = nil }
}

/// SkyLight 的窗口变换：窗口服务器按它把屏幕坐标（左上角为原点）换算成窗口坐标，读回的窗口外框随之缩放（10-27 实测）。
@MainActor
private enum WindowTransform {
    typealias Connection = @convention(c) () -> Int32
    typealias Setter = @convention(c) (Int32, UInt32, CGAffineTransform) -> Int32
    static let set: ((UInt32, CGAffineTransform) -> Void)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW | RTLD_LOCAL),
              let c = dlsym(handle, "SLSMainConnectionID"), let s = dlsym(handle, "SLSSetWindowTransform") else { return nil }
        let connection = unsafeBitCast(c, to: Connection.self)()
        let setter = unsafeBitCast(s, to: Setter.self)
        guard connection != 0 else { return nil }
        return { window, transform in _ = setter(connection, window, transform) }
    }()
}

/// 菜单项列表：行高、分隔、勾选列与高亮按系统菜单的样子画。
@MainActor
private final class DockMenuListView: NSView {
    private static let rowHeight: CGFloat = 22
    private static let separatorHeight: CGFloat = 11
    private static let padding: CGFloat = 5
    private static let textX: CGFloat = 26
    private static let rightPadding: CGFloat = 18
    private let source: NSMenu
    private let onActivate: (Int) -> Void
    private var rows: [(index: Int, frame: CGRect)] = []
    private var highlighted: Int? { didSet { if highlighted != oldValue { needsDisplay = true } } }
    private var width: CGFloat = 140
    private let font = NSFont.menuFont(ofSize: 0)

    init(menu: NSMenu, onActivate: @escaping (Int) -> Void) {
        self.source = menu
        self.onActivate = onActivate
        super.init(frame: .zero)
        reload()
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档载入菜单") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var fittingSize: NSSize { NSSize(width: width, height: (rows.last?.frame.maxY ?? 0) + Self.padding) }

    func reload() {
        var y = Self.padding, widest: CGFloat = 0
        rows = []
        for (index, item) in source.items.enumerated() where !item.isHidden {
            let height = item.isSeparatorItem ? Self.separatorHeight : Self.rowHeight
            rows.append((index, CGRect(x: 0, y: y, width: 0, height: height)))
            y += height
            if !item.isSeparatorItem { widest = max(widest, (item.title as NSString).size(withAttributes: [.font: font]).width) }
        }
        width = min(420, max(140, ceil(Self.textX + widest + Self.rightPadding)))
        rows = rows.map { ($0.index, CGRect(x: 0, y: $0.frame.minY, width: width, height: $0.frame.height)) }
        setFrameSize(fittingSize)
        if let highlighted, !rows.contains(where: { $0.index == highlighted }) { self.highlighted = nil }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }
    override func mouseMoved(with event: NSEvent) { highlighted = index(at: convert(event.locationInWindow, from: nil)) }
    override func mouseExited(with event: NSEvent) { highlighted = nil }
    override func mouseDown(with event: NSEvent) { highlighted = index(at: convert(event.locationInWindow, from: nil)) }
    override func mouseUp(with event: NSEvent) {
        if let index = index(at: convert(event.locationInWindow, from: nil)) { onActivate(index) }
    }
    override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }

    func highlight(atScreenPoint point: CGPoint) {
        guard let window else { return }
        highlighted = index(at: convert(window.convertPoint(fromScreen: point), from: nil))
    }
    func index(atScreenPoint point: CGPoint) -> Int? {
        guard let window, window.frame.contains(point) else { return nil }
        return index(at: convert(window.convertPoint(fromScreen: point), from: nil))
    }
    func highlightFirst() { highlighted = selectable.first }

    /// 上下移动、回车选中、Esc 关闭；返回是否处理。
    func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 125, 126:
            let options = selectable
            guard !options.isEmpty else { return true }
            let current = highlighted.flatMap { options.firstIndex(of: $0) }
            let next = event.keyCode == 125 ? (current.map { min($0 + 1, options.count - 1) } ?? 0)
                                            : (current.map { max($0 - 1, 0) } ?? options.count - 1)
            highlighted = options[next]
        case 36, 76: if let highlighted { onActivate(highlighted) }
        case 53: DockMenuPopover.shared.close()
        default: return false
        }
        return true
    }

    private var selectable: [Int] {
        rows.map(\.index).filter { source.items[$0].isEnabled && !source.items[$0].isSeparatorItem }
    }

    private func index(at point: CGPoint) -> Int? {
        guard let row = rows.first(where: { $0.frame.contains(point) }) else { return nil }
        let item = source.items[row.index]
        return item.isEnabled && !item.isSeparatorItem ? row.index : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        for row in rows {
            let item = source.items[row.index]
            if item.isSeparatorItem {
                NSColor.separatorColor.setFill()
                CGRect(x: 12, y: row.frame.midY - 0.5, width: width - 24, height: 1).fill()
                continue
            }
            let selected = row.index == highlighted && item.isEnabled
            if selected {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: row.frame.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
            }
            let color: NSColor = !item.isEnabled ? .tertiaryLabelColor : (selected ? .white : .labelColor)
            if let image = item.image {
                let size = image.size
                let rect = CGRect(x: 15 - size.width / 2, y: row.frame.midY - size.height / 2, width: size.width, height: size.height)
                let tinted = image.copy() as? NSImage ?? image
                tinted.isTemplate = true
                color.set()
                tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            } else if item.state == .on, let check = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已选")?
                        .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold)) {
                let size = check.size
                let rect = CGRect(x: 15 - size.width / 2, y: row.frame.midY - size.height / 2, width: size.width, height: size.height)
                let tinted = NSImage(size: size, flipped: false) { bounds in
                    check.draw(in: bounds); color.set(); bounds.fill(using: .sourceAtop); return true
                }
                tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let title = item.title as NSString
            let textHeight = title.size(withAttributes: attributes).height
            let textRect = CGRect(x: Self.textX, y: row.frame.midY - textHeight / 2,
                                  width: width - Self.textX - Self.rightPadding + 4, height: textHeight)
            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingMiddle
            title.draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                       attributes: attributes.merging([.paragraphStyle: style]) { $1 })
        }
    }
}
