import AppKit
import IOKit.ps
import notify

/// 各配件的电量，几个小组件共用一份。读的是系统自己的“配件电池”列表（系统菜单栏里的电池也看它），不用蓝牙权限。
@MainActor
final class DeviceBatteryStore {
    static var shared: DeviceBatteryStore {
        if let current { return current }
        let store = DeviceBatteryStore(); current = store; return store
    }
    private static weak var current: DeviceBatteryStore?

    private(set) var devices: [DeviceBattery] = []
    private let read: @Sendable () -> [DeviceBattery]
    private var listeners: [Int: () -> Bool] = [:]
    private var nextListener = 0, generation = 0
    private var tokens: [Int32] = [], timer: Timer?

    /// 检查程序换成假的读法。
    init(read: @escaping @Sendable () -> [DeviceBattery] = DeviceBatteryStore.system) { self.read = read }
    isolated deinit { timer?.invalidate(); for token in tokens { notify_cancel(token) } }

    /// 有变化时通知；返回 false 的已经不在了，去掉。
    func listen(_ listener: @escaping () -> Bool) { listeners[nextListener] = listener; nextListener += 1 }

    func start() {
        guard timer == nil else { return }
        // 连上、断开和电量变化系统会通知；每分钟再核对一次，漏了通知也不会一直停在旧数字上。
        for name in ["com.apple.system.accpowersources.attach", "com.apple.system.accpowersources.source", "com.apple.system.accpowersources.timeremaining"] {
            var token: Int32 = 0
            if notify_register_dispatch(name, &token, .main, { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }) == UInt32(NOTIFY_STATUS_OK) { tokens.append(token) }
        }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        timer.tolerance = 10
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        refresh()
    }
    func refresh() {
        generation += 1
        let token = generation, read = read
        Task { [weak self] in
            let found = await Task.detached(priority: .utility) { read() }.value
            guard let self, token == self.generation else { return }
            self.receive(found)
        }
    }
    func receive(_ found: [DeviceBattery]) {
        guard found != devices else { return }
        devices = found
        for (key, listener) in listeners where !listener() { listeners[key] = nil }
    }

    /// 头文件里没有这个函数，取不到就当没有配件。4 是配件。
    nonisolated static func system() -> [DeviceBattery] {
        typealias Copy = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "IOPSCopyPowerSourcesByType") else { return [] }
        guard let info = unsafeBitCast(symbol, to: Copy.self)(4)?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as [CFTypeRef]? else { return [] }
        return DeviceBattery.list(sources.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] })
    }
}

/// 设备电量：小号看电最少的那个，中号最多三个；点开每个设备一行，耳机分左、右、盒。20% 起变红。
/// 没有报得出电量的设备时不在栏上。看哪几个可以勾，也可以放几个、各看各的。
@MainActor
final class BatteryWidget: DockWidget {
    var module: ShelfModule { didSet { drawn = nil } }
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?

    private let store: DeviceBatteryStore
    private var drawn: [DeviceBattery]?
    private weak var panelView: BatteryPanelView?

    init(module: ShelfModule, store: DeviceBatteryStore = .shared) {
        self.module = module; self.store = store
        store.listen { [weak self] in self?.changed(); return self != nil }
        store.start()
    }
    private func changed() {
        if drawn != visible { drawn = visible; onContentChange?() }
        panelView?.reload()
    }

    var devices: [DeviceBattery] { store.devices }
    private var hidden: [String] { module.hiddenDevices ?? [] }
    /// 勾着的几个。
    var visible: [DeviceBattery] { devices.filter { !hidden.contains($0.name) } }
    func isOn(_ name: String) -> Bool { !hidden.contains(name) }
    /// 勾上或去掉一个；连着的里面至少留一个。
    func toggle(_ name: String) {
        var next = hidden
        if let index = next.firstIndex(of: name) { next.remove(at: index) } else {
            guard visible.contains(where: { $0.name != name }) else { return }
            next.append(name)
        }
        var changed = module; changed.hiddenDevices = next.isEmpty ? nil : next
        onModuleChange?(changed, "设备电量\(next.contains(name) ? "不再显示" : "显示")\(name)。")
    }

    var isShown: Bool { !visible.isEmpty }
    var summary: String { visible.isEmpty ? "设备电量" : visible.map { "\($0.name) \($0.percent)%" }.joined(separator: "，") }
    func activate(unit: CGPoint?, span: Int) -> Bool { true }
    var panelWidth: CGFloat? { 300 }
    func panelVisibilityChanged(_ visible: Bool) { if visible { store.refresh() } }
    func makePanelContent(width: CGFloat) -> NSView? {
        let view = BatteryPanelView(width: width)
        view.widget = self
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        panelView = view
        return view
    }
    /// 只连着一个时没什么可选的。
    func menuItems() -> [NSMenuItem] {
        guard devices.count > 1 else { return [] }
        return devices.map { device in
            ShelfMenuItem.check(device.name, isOn: { [weak self] in self?.isOn(device.name) == true }) { [weak self] in self?.toggle(device.name) }
        }
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) { Self.draw(DeviceBattery.shown(devices, hidden: hidden, span: span), in: rect, span: span) }
    static let sample = [DeviceBattery(name: "AirPods Pro", kind: .headset, percent: 82, isApple: true), DeviceBattery(name: "妙控鼠标", kind: .mouse, percent: 64, isApple: true),
                         DeviceBattery(name: "妙控键盘", kind: .keyboard, percent: 17, isApple: true)]

    static func ringColor(_ device: DeviceBattery) -> NSColor { DockWidgetTile.rgb(device.isLow ? 0xFF4A3D : 0x2CC76A) }

    static func draw(_ devices: [DeviceBattery], in rect: CGRect, span: Int) {
        typealias Tile = DockWidgetTile
        Tile.flat(in: rect, fill: Tile.paper(dark: DockWidgetDrawing.isDark)) { context, box, dark in
            let ink = Tile.ink(dark: dark)
            @MainActor func ring(_ device: DeviceBattery, _ center: CGPoint, _ radius: CGFloat) {
                Tile.ring(context, center: center, radius: radius, line: 2.5, part: CGFloat(device.percent) / 100, ringColor(device))
                Tile.glyph(context, device.symbol, radius * 0.9, center, ink)
            }
            if span > 1, devices.count == 1, let device = devices.first {
                ring(device, CGPoint(x: box.minX + 14, y: box.midY), 9.4)
                Tile.text(context, "\(device.percent)%", 11.4, .bold, device.isLow ? ringColor(device) : ink, x: box.minX + 28, y: box.midY - 0.8, digits: true)
                Tile.text(context, device.name, 5.6, .semibold, Tile.faint(dark: dark), x: box.minX + 28.2, y: box.midY - 8.6, limit: box.width - 32)
                return
            }
            for (index, device) in devices.enumerated() {
                let x = box.minX + box.width * (CGFloat(index) + 0.5) / CGFloat(devices.count)
                ring(device, CGPoint(x: x, y: 22.3), 8.2)
                Tile.text(context, "\(device.percent)%", 5.8, .bold, device.isLow ? ringColor(device) : ink, x: x, y: 6.4, anchor: 0.5, digits: true)
            }
        }
    }
}

@MainActor
final class BatteryPanelView: WidgetPanelView {
    weak var widget: BatteryWidget?

    override func compose() -> CGFloat {
        text("设备电量", 13, .semibold, x: 0, middle: 12)
        var y: CGFloat = 24
        for (index, device) in (widget?.devices ?? []).enumerated() {
            y += index == 0 ? Self.blockGap : Self.rowGap
            let row = CGRect(x: 0, y: y, width: width, height: 50)
            ringRow("device-\(device.name)", row, symbol: device.symbol, part: Double(device.percent) / 100, color: BatteryWidget.ringColor(device), title: device.name, note: device.note, value: "\(device.percent)%")
            y = row.maxY
        }
        return y
    }
}
