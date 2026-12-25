import AppKit

/// 快速控制用到的系统开关。没有公开接口的走系统自己的框架，取不到时那一项不出现。
@MainActor
final class SystemSwitches {
    @MainActor struct Backend {
        var isDark: () -> Bool
        var setDark: ((Bool) -> Void)?
        var showsDesktopIcons: () -> Bool
        var setDesktopIcons: (Bool) -> Void
        /// 夜览开着没有；这台 Mac 不支持时为 nil。
        var isNightShift: () -> Bool?
        var setNightShift: (Bool) -> Void
        var lock: (() -> Void)?
        var startScreenSaver: () -> Void
    }

    static let shared = SystemSwitches()
    var backend = Backend.live
    private var watchers: [ObjectIdentifier: () -> Void] = [:]
    private var themeObserver: NSObjectProtocol?
    private var iconsWatcher: PreferenceWatcher?

    func watch(_ owner: AnyObject, _ changed: @escaping () -> Void) {
        watchers[ObjectIdentifier(owner)] = changed
        guard themeObserver == nil else { return }
        // 在系统设置或控制中心里改了，也跟着变。
        themeObserver = DistributedNotificationCenter.default().addObserver(forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.changed() }
        }
        iconsWatcher = PreferenceWatcher(domain: SystemSwitches.windowManager, key: SystemSwitches.hideIcons) { [weak self] in self?.changed() }
    }
    func unwatch(_ id: ObjectIdentifier) {
        watchers.removeValue(forKey: id)
        guard watchers.isEmpty else { return }
        if let themeObserver { DistributedNotificationCenter.default().removeObserver(themeObserver) }
        themeObserver = nil; iconsWatcher = nil
    }
    func changed() { for watcher in Array(watchers.values) { watcher() } }

    /// “桌面与程序坞”设置里“在桌面上显示项目”的那一项，由系统的窗口管理程序监听，改了马上生效。
    fileprivate static let windowManager = "com.apple.WindowManager", hideIcons = "StandardHideDesktopIcons"

    private final class PreferenceWatcher: NSObject {
        private let defaults: UserDefaults?, key: String, changed: @MainActor () -> Void
        init(domain: String, key: String, changed: @escaping @MainActor () -> Void) {
            defaults = UserDefaults(suiteName: domain); self.key = key; self.changed = changed
            super.init()
            defaults?.addObserver(self, forKeyPath: key, options: [], context: nil)
        }
        deinit { defaults?.removeObserver(self, forKeyPath: key) }
        override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
            let changed = changed
            DispatchQueue.main.async { MainActor.assumeIsolated { changed() } }
        }
    }
}

@MainActor extension SystemSwitches.Backend {
    private static func function<T>(_ library: String, _ name: String, as type: T.Type) -> T? {
        guard let handle = dlopen(library, RTLD_NOW | RTLD_LOCAL), let symbol = dlsym(handle, name) else { return nil }
        return unsafeBitCast(symbol, to: type)
    }

    static let live: SystemSwitches.Backend = {
        let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        let readTheme = function(skyLight, "SLSGetAppearanceThemeLegacy", as: (@convention(c) () -> Bool).self)
        let writeTheme = function(skyLight, "SLSSetAppearanceThemeLegacy", as: (@convention(c) (Bool) -> Void).self)
        let lock = function("/System/Library/PrivateFrameworks/login.framework/login", "SACLockScreenImmediate", as: (@convention(c) () -> Void).self)
        let night = NightShift()
        let domain = SystemSwitches.windowManager as CFString, key = SystemSwitches.hideIcons as CFString
        return .init(
            isDark: { readTheme?() ?? DockWidgetDrawing.isDark },
            setDark: writeTheme.map { write in { write($0) } },
            showsDesktopIcons: { (CFPreferencesCopyAppValue(key, domain) as? Bool) != true },
            setDesktopIcons: { CFPreferencesSetAppValue(key, !$0 as CFBoolean, domain); CFPreferencesAppSynchronize(domain) },
            isNightShift: { night?.isOn }, setNightShift: { night?.set($0) },
            lock: lock.map { lock in { lock() } },
            startScreenSaver: { NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app")) })
    }()

    /// 夜览：系统的 CBBlueLightClient。
    @MainActor private final class NightShift {
        private let client: NSObject
        private static let read = NSSelectorFromString("getBlueLightStatus:"), write = NSSelectorFromString("setEnabled:")
        init?() {
            guard dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW | RTLD_LOCAL) != nil,
                  let type = NSClassFromString("CBBlueLightClient") as? NSObject.Type else { return nil }
            let client = type.init()
            guard client.responds(to: Self.read), client.responds(to: Self.write) else { return nil }
            self.client = client
        }
        /// 状态是一个结构：开头依次是“正在变色”“开着”“允许按日落”三个字节，共 40 字节。
        var isOn: Bool? {
            typealias Read = @convention(c) (NSObject, Selector, UnsafeMutableRawPointer) -> Bool
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: 128, alignment: 16)
            defer { buffer.deallocate() }
            buffer.initializeMemory(as: UInt8.self, repeating: 0, count: 128)
            guard unsafeBitCast(client.method(for: Self.read), to: Read.self)(client, Self.read, buffer) else { return nil }
            return buffer.load(fromByteOffset: 1, as: UInt8.self) != 0
        }
        func set(_ on: Bool) {
            typealias Write = @convention(c) (NSObject, Selector, Bool) -> Bool
            _ = unsafeBitCast(client.method(for: Self.write), to: Write.self)(client, Self.write, on)
        }
    }
}

/// 快速控制：栏上四个圆钮，点哪个切哪个；右键展开，另有夜览、屏幕保护和防休眠时长。
@MainActor
final class QuickControlsWidget: DockWidget {
    enum Control: Int, CaseIterable {
        case awake, dark, icons, lock, night, saver
        var name: String { ["防休眠", "深色模式", "桌面图标", "锁屏", "夜览", "屏幕保护"][rawValue] }
        var symbol: String { ["cup.and.saucer.fill", "circle.lefthalf.filled", "menubar.dock.rectangle", "lock.fill", "moon.fill", "play.rectangle.fill"][rawValue] }
        /// 栏上开着时的颜色，一个开关一种。
        @MainActor var colors: [NSColor] {
            switch self {
            case .dark: [DockWidgetTile.rgb(0x7D7AFF), DockWidgetTile.rgb(0x4B45E0)]
            case .icons: [DockWidgetTile.rgb(0x46A6FF), DockWidgetTile.rgb(0x0A74F0)]
            default: [DockWidgetTile.rgb(0xFFAE2E), DockWidgetTile.rgb(0xFF8400)]
            }
        }
        /// 栏上放得下的四个。
        static let onBar: [Control] = [.awake, .dark, .icons, .lock]
    }

    var module: ShelfModule
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?
    private let awake = KeepAwakeCenter.shared, system = SystemSwitches.shared
    private weak var panelView: QuickControlsPanelView?
    /// 上次画在栏上的亮暗；没变就不重画。
    private var drawn: Set<Control>?

    init(module: ShelfModule) {
        self.module = module
        awake.watch(self) { [weak self] in self?.refresh() }
        system.watch(self) { [weak self] in self?.refresh() }
    }
    isolated deinit { awake.unwatch(ObjectIdentifier(self)); system.unwatch(ObjectIdentifier(self)) }

    private func refresh() {
        panelView?.reload()
        if drawn != lit { onContentChange?() }
    }

    var summary: String { "快速控制" }
    var actsOnClick: Bool { true }

    /// 是不是开着；点一下就执行的（锁屏、屏幕保护）没有开关状态，为 nil。
    func isOn(_ control: Control) -> Bool? {
        switch control {
        case .awake: awake.isOn
        case .dark: system.backend.isDark()
        case .icons: system.backend.showsDesktopIcons()
        case .night: system.backend.isNightShift() ?? false
        case .lock, .saver: nil
        }
    }
    private var lit: Set<Control> { Set(Control.onBar.filter { isOn($0) == true }) }

    func isAvailable(_ control: Control) -> Bool {
        switch control {
        case .dark: system.backend.setDark != nil
        case .night: system.backend.isNightShift() != nil
        case .lock: system.backend.lock != nil
        default: true
        }
    }

    func state(_ control: Control) -> String {
        let on = isOn(control) == true
        return switch control {
        case .awake: on ? awake.remaining.map { "还剩 \($0)" } ?? "一直开着" : "关"
        case .dark: on ? "深色" : "浅色"
        case .icons: on ? "显示" : "已隐藏"
        case .night: on ? "开着" : "关"
        case .lock: "点一下锁上"
        case .saver: "点一下开始"
        }
    }

    func perform(_ control: Control) {
        guard isAvailable(control) else { return }
        switch control {
        case .awake: if awake.isOn { awake.stop() } else { awake.start(minutes: module.minutes) }
        case .dark: system.backend.setDark?(!system.backend.isDark())
        case .icons: system.backend.setDesktopIcons(!system.backend.showsDesktopIcons())
        case .night: system.backend.setNightShift(system.backend.isNightShift() != true)
        case .lock: panelView?.closeWidgetPanel(); system.backend.lock?()
        case .saver: panelView?.closeWidgetPanel(); system.backend.startScreenSaver()
        }
        refresh()
    }

    func keepAwake(minutes: Int?) {
        awake.start(minutes: minutes)
        guard module.minutes != minutes else { return }
        var changed = module; changed.minutes = minutes
        onModuleChange?(changed, "防休眠时长已更新。")
    }
    /// 正开着的那一档。
    func isAwake(minutes: Int?) -> Bool { awake.isOn && awake.minutes == minutes }

    /// 单击圆钮直接切换；键盘和旁白打开时没有位置，展开面板来选。
    func activate(unit: CGPoint?, span: Int) -> Bool {
        guard let unit else { return true }
        // 按圆钮排布的范围均分。
        let size = CGSize(width: span > 1 ? 76 : 37, height: 37), box = CGRect(origin: .zero, size: size).insetBy(dx: 5.9, dy: 5.9)
        let point = CGPoint(x: (unit.x * size.width - box.minX) / box.width, y: (unit.y * size.height - box.minY) / box.height)
        perform(Control.onBar[QuickTileGeometry.slot(at: point, wide: span > 1)])
        return false
    }

    var panelWidth: CGFloat? { 300 }
    func panelVisibilityChanged(_ visible: Bool) { if visible { refresh() } }
    func makePanelContent(width: CGFloat) -> NSView? {
        let view = QuickControlsPanelView(width: width)
        view.widget = self
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        panelView = view
        return view
    }
    func menuItems() -> [NSMenuItem] { [ShelfMenuItem("全部开关…") { [weak self] in self?.onOpenRequest?() }] }

    func draw(in rect: CGRect, span: Int, base: CGFloat) {
        drawn = lit
        Self.draw(in: rect, span: span, lit: lit)
    }

    static func draw(in rect: CGRect, span: Int, lit: Set<Control>) {
        typealias Tile = DockWidgetTile
        Tile.flat(in: rect, fill: Tile.paper(dark: DockWidgetDrawing.isDark)) { context, box, dark in
            let size: CGFloat = span > 1 ? 13.6 : 12.2
            for (index, control) in Control.onBar.enumerated() {
                let center = span > 1 ? CGPoint(x: box.midX + (CGFloat(index) - 1.5) * 15.6, y: box.midY)
                                      : CGPoint(x: box.midX + (index % 2 == 0 ? -6.8 : 6.8), y: box.midY + (index < 2 ? 6.8 : -6.8))
                let isLit = lit.contains(control), off = Tile.rgb(dark ? 0x50535C : 0xE2E4EA)
                context.saveGState()
                context.addEllipse(in: CGRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)); context.clip()
                Tile.gradient(context, Tile.stops(isLit ? control.colors : [off, off]), from: center.y + size / 2, to: center.y - size / 2)
                context.restoreGState()
                Tile.glyph(context, control.symbol, size * 0.52, center, isLit ? .white : Tile.rgb(dark ? 0xE4E6EC : 0x4A4E59))
            }
        }
    }
}

@MainActor
final class QuickControlsPanelView: WidgetPanelView {
    weak var widget: QuickControlsWidget?

    override func compose() -> CGFloat {
        guard let widget else { return 40 }
        text("快速控制", 13, .semibold, x: 0, middle: 9)
        var y: CGFloat = 30
        let controls = QuickControlsWidget.Control.allCases.filter(widget.isAvailable)
        let cell = CGSize(width: (width - Self.blockGap) / 2, height: 48)
        for (index, control) in controls.enumerated() {
            let rect = CGRect(x: CGFloat(index % 2) * (cell.width + Self.blockGap), y: y + CGFloat(index / 2) * (cell.height + Self.blockGap), width: cell.width, height: cell.height)
            let on = widget.isOn(control), state = widget.state(control)
            let hot = zone("control-\(control)", rect, control.name, value: state, isOn: on, press: { [weak widget] in widget?.perform(control) })
            // 开着的铺一层淡蓝，图标亮成栏上的颜色。
            if on == true, !hot { fill(rect, radius: 12, Self.lit) } else { card(rect, hovered: hot) }
            let circle = CGRect(x: rect.minX + 9, y: rect.minY + 9, width: 30, height: 30)
            if painting, let context = NSGraphicsContext.current?.cgContext {
                context.saveGState(); context.addEllipse(in: circle); context.clip()
                let off = hot ? NSColor(white: 1, alpha: 0.24) : .labelColor.withAlphaComponent(0.1)
                DockWidgetTile.gradient(context, DockWidgetTile.stops(on == true ? control.colors : [off, off]), from: circle.minY, to: circle.maxY)
                context.restoreGState()
                symbol(control.symbol, 13, on == true || hot ? .white : .labelColor, at: CGPoint(x: circle.midX, y: circle.midY))
            }
            let x = circle.maxX + 9, limit = rect.maxX - 6 - x
            text(control.name, 13, .semibold, hot ? .white : .labelColor, x: x, middle: rect.midY - 8, limit: limit, plain: hot)
            text(state, 11, .regular, hot ? .white : GlassInk.secondary, x: x, middle: rect.midY + 8.5, limit: limit, plain: hot)
        }
        y += CGFloat((controls.count + 1) / 2) * (cell.height + Self.blockGap) + 4
        text("防休眠开多久", 11, .regular, GlassInk.secondary, x: 0, middle: y + 7)
        y += 20
        let lengths: [(String, Int?)] = [("一直", nil), ("30 分钟", 30), ("1 小时", 60), ("2 小时", 120)], each = (width - Self.rowGap * 3) / 4
        for (index, (title, minutes)) in lengths.enumerated() {
            button("awake-\(title)", title, CGRect(x: CGFloat(index) * (each + Self.rowGap), y: y, width: each, height: 24),
                   isOn: widget.isAwake(minutes: minutes), tint: DockWidgetTile.rgb(0xFF9512)) { [weak widget] in widget?.keepAwake(minutes: minutes) }
        }
        return y + 24
    }
}
