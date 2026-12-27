import AppKit
import Darwin
import IOKit.ps

/// 一次系统读数。百分比为 0～1。
struct SystemStatusSample: Sendable, Equatable {
    struct TopApp: Sendable, Equatable {
        var pid: pid_t
        var cpu: Double
    }
    var time: TimeInterval
    var cpu: Double
    var memoryUsed: UInt64
    var memoryTotal: UInt64
    var downloadPerSecond: Double
    var uploadPerSecond: Double
    var topApps: [TopApp]
    /// 只在展开的面板要看内存时才统计，平时为空。
    var topMemory: [MemoryApp] = []
    /// 电量，没有电池的 Mac 为空。
    var battery: Battery?

    struct Battery: Sendable, Equatable {
        var level: Double
        var isCharging: Bool
    }

    struct MemoryApp: Sendable, Equatable {
        var pid: pid_t
        var bytes: UInt64
    }
    var memory: Double { memoryTotal > 0 ? Double(memoryUsed) / Double(memoryTotal) : 0 }
}

/// 在后台队列里定时读系统公开接口，不需要任何权限。CPU、网速和 App 占用都按两次读数之差计算。
final class SystemStatusSampler: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.daliang.dockfolders.system-status", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var interval: TimeInterval = 0
    private var lastCPU: (busy: UInt64, total: UInt64)?
    private var lastNetwork: (time: TimeInterval, received: UInt64, sent: UInt64)?
    private var lastApps: (time: TimeInterval, cpu: [pid_t: UInt64])?
    private var appPIDs: [pid_t] = []
    private var countsMemory = false
    /// 系统把子进程（浏览器的网页、App 的后台服务）算在哪个 App 头上，与“活动监视器”和强制退出窗口一致。
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private let responsible: ResponsibleFn? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: ResponsibleFn.self) }
    private let timebase: (numer: UInt32, denom: UInt32) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (info.numer, max(1, info.denom))
    }()
    private let onSample: @Sendable (SystemStatusSample) -> Void

    init(onSample: @escaping @Sendable (SystemStatusSample) -> Void) { self.onSample = onSample }

    /// 只统计普通 App（应用栏里能看到的那些），由主线程传进来。
    func setApplications(_ pids: [pid_t]) { queue.async { self.appPIDs = pids } }

    func setCountsMemory(_ on: Bool) { queue.async { self.countsMemory = on } }

    /// 当场统计一遍各 App 的内存（几毫秒），展开面板前用。
    func memoryNow() -> [SystemStatusSample.MemoryApp] { queue.sync { readTopMemory() } }

    /// 改采样间隔；0 表示停止。
    func setInterval(_ seconds: TimeInterval) {
        queue.async { [self] in
            guard seconds != self.interval else { return }
            self.interval = seconds
            self.timer?.cancel(); self.timer = nil
            guard seconds > 0 else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: seconds, leeway: .milliseconds(Int(seconds * 100)))
            timer.setEventHandler { [weak self] in self?.sample() }
            timer.resume()
            self.timer = timer
        }
    }

    private func sample() {
        let now = ProcessInfo.processInfo.systemUptime
        let memory = readMemory()
        let network = readNetwork()
        var download = 0.0, upload = 0.0
        if let network, let last = lastNetwork, now > last.time {
            // 网卡断开时总数会变小，这一次按没有流量算。
            func speed(_ now: UInt64, _ before: UInt64, _ time: TimeInterval) -> Double { now > before ? Double(now - before) / time : 0 }
            download = speed(network.received, last.received, now - last.time)
            upload = speed(network.sent, last.sent, now - last.time)
        }
        if let network { lastNetwork = (now, network.received, network.sent) }
        onSample(SystemStatusSample(time: now, cpu: readCPU(), memoryUsed: memory.used, memoryTotal: memory.total,
                                    downloadPerSecond: max(0, download), uploadPerSecond: max(0, upload),
                                    topApps: readTopApps(now: now), topMemory: countsMemory ? readTopMemory() : [], battery: readBattery()))
    }

    /// 每个 App 连同它的子进程一共占多少内存，从高到低排。
    private func readTopMemory() -> [SystemStatusSample.MemoryApp] {
        let apps = Set(appPIDs)
        var pids = [pid_t](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 64)
        let count = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size)))
        var totals: [pid_t: UInt64] = [:]
        for pid in pids.prefix(max(0, count)) where pid > 0 {
            let owner = apps.contains(pid) ? pid : responsible?(pid) ?? pid
            guard apps.contains(owner) else { continue }
            var info = rusage_info_v4()
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if result == 0 { totals[owner, default: 0] += info.ri_phys_footprint }
        }
        return totals.sorted { $0.value > $1.value }.map { .init(pid: $0.key, bytes: $0.value) }
    }

    private func readBattery() -> SystemStatusSample.Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let state = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  state[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = state[kIOPSCurrentCapacityKey] as? Int, let full = state[kIOPSMaxCapacityKey] as? Int, full > 0 else { continue }
            return .init(level: min(1, Double(current) / Double(full)), isCharging: state[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        }
        return nil
    }

    private func readCPU() -> Double {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1), idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        let busy = user + system + nice, total = busy + idle
        defer { lastCPU = (busy, total) }
        guard let last = lastCPU, total > last.total else { return 0 }
        return Double(busy &- last.busy) / Double(total - last.total)
    }

    /// 已用内存按“活动监视器”的口径：App 内存＋联动＋压缩。
    private func readMemory() -> (used: UInt64, total: UInt64) {
        var total: UInt64 = 0
        var size = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &total, &size, nil, 0)
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return (0, total) }
        let page = UInt64(getpagesize())
        let app = UInt64(stats.internal_page_count) &- UInt64(stats.purgeable_count)
        let used = (app + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        return (min(used, total), total)
    }

    private func readNetwork() -> (received: UInt64, sent: UInt64)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var received: UInt64 = 0, sent: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_LINK),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let data = entry.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
            received += UInt64(data.pointee.ifi_ibytes); sent += UInt64(data.pointee.ifi_obytes)
        }
        return (received, sent)
    }

    /// 普通 App 的 CPU 占用（按单个核心计，可超过 100%），取最高的三个。
    private func readTopApps(now: TimeInterval) -> [SystemStatusSample.TopApp] {
        var current: [pid_t: UInt64] = [:]
        for pid in appPIDs {
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { continue }
            current[pid] = info.pti_total_user + info.pti_total_system
        }
        defer { lastApps = (now, current) }
        guard let last = lastApps, now > last.time else { return [] }
        let elapsed = (now - last.time) * 1_000_000_000
        return current.compactMap { pid, ticks -> SystemStatusSample.TopApp? in
            guard let previous = last.cpu[pid], ticks >= previous else { return nil }
            let nanoseconds = Double(ticks - previous) * Double(timebase.numer) / Double(timebase.denom)
            return .init(pid: pid, cpu: nanoseconds / elapsed)
        }
        .filter { $0.cpu >= 0.005 }
        .sorted { $0.cpu > $1.cpu }
        .prefix(3).map { $0 }
    }
}

/// 两个小组件共用：系统状态只看一项（CPU 或内存，右键切换），1 格和 2 格都是一池水；全局状态几项一起看，2 格是 CPU、内存，4 格再加电池，每项一个大数字加一条细条。
/// 系统状态整块卡片是一池水，占用多少水就涨到多高，前后两层波浪反向缓慢横移；超过 80% 水变橙。
/// 展开：CPU、内存、网速、占用最高的 App；只看内存时换成各个 App 占的内存，从高到低全部列出。
/// 点一行切到该 App，指针停在哪一行，哪一行右边出现“退出”。
@MainActor
final class SystemStatusWidget: DockWidget {
    var module: ShelfModule
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?

    private var latest: SystemStatusSample?
    private var drawnKey = ""
    private weak var panelView: SystemStatusPanelView?
    private var sampler: SystemStatusSampler?
    private var appObserver: [NSObjectProtocol] = []

    init(module: ShelfModule) {
        self.module = module
        let sampler = SystemStatusSampler { [weak self] sample in
            Task { @MainActor in self?.receive(sample) }
        }
        self.sampler = sampler
        updateApplications()
        // 栏上的数字每 3 秒更新；展开时每秒一次。
        sampler.setInterval(3)
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            appObserver.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateApplications() }
            })
        }
    }

    isolated deinit {
        sampler?.setInterval(0)
        for observer in appObserver { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }

    private func updateApplications() {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        sampler?.setApplications(apps.map(\.processIdentifier))
        warmIcons(apps)
    }

    /// 图标第一次画要几十到一百多毫秒，先在后台备好，展开时和文字一起出来。
    private func warmIcons(_ apps: [NSRunningApplication]) {
        NSApp?.effectiveAppearance.performAsCurrentDrawingAppearance {
            for path in apps.compactMap({ $0.bundleURL?.path }) { _ = DockWidgetIconCache.shared.icon(forFile: path) {} }
        }
    }

    /// 收到一次读数；检查程序直接给假读数。
    func receive(_ sample: SystemStatusSample) {
        var sample = sample
        // 展开前一刻读的那次没有统计 App 内存，晚到时不能把已经列出来的清掉。
        if sample.topMemory.isEmpty, panelView != nil, let listed = latest?.topMemory { sample.topMemory = listed }
        latest = sample
        let key = contentKey(sample)
        if key != drawnKey { drawnKey = key; onContentChange?() }
        panelView?.update(sample)
    }

    /// 栏上和提示文字里真正写出来的内容（整数百分比）：没变就不重画。小号只写自己那一项，电量只有大号的全局状态才写。
    private func contentKey(_ sample: SystemStatusSample) -> String {
        let cpu = Self.percent(sample.cpu) + "\(sample.cpu > 0.8)", memory = Self.percent(sample.memory) + "\(sample.memory > 0.8)"
        switch display {
        case .cpu where module.span == 1: return "cpu " + cpu
        case .memory where module.span == 1: return "memory " + memory
        case .cpu, .memory: return "\(display) \(cpu) \(memory)"
        case .all: return "all \(cpu) \(memory)" + (module.span > 2 ? sample.battery.map { " " + Self.percent($0.level) + "\($0.isCharging)" } ?? "" : "")
        }
    }

    var summary: String {
        guard let latest else { return display == .all ? "全局状态" : "系统状态" }
        switch display {
        case .cpu: return "CPU \(Self.percent(latest.cpu))"
        case .memory: return "内存 \(Self.percent(latest.memory))"
        case .all:
            let battery = module.span == 4 ? latest.battery.map { "，电池 \(Self.percent($0.level))" } ?? "" : ""
            return "全局状态：CPU \(Self.percent(latest.cpu))，内存 \(Self.percent(latest.memory))" + battery
        }
    }

    static func percent(_ value: Double) -> String { "\(Int((max(0, value) * 100).rounded()))%" }

    func activate(unit: CGPoint?, span: Int) -> Bool { true }

    func panelVisibilityChanged(_ visible: Bool) {
        sampler?.setCountsMemory(visible && display == .memory)
        sampler?.setInterval(visible ? 1 : 3)
    }
    var panelWidth: CGFloat? { 300 }

    func makePanelContent(width: CGFloat) -> NSView? {
        let view = SystemStatusPanelView(width: width, display: display)
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        // 平时不统计 App 内存；先统计好再展开，面板一次就是完整的高度，不会弹出后又撑大。
        if display == .memory, let sampler { latest?.topMemory = sampler.memoryNow() }
        if let latest { view.update(latest) }
        panelView = view
        return view
    }

    enum Display: String { case all, cpu, memory }
    var display: Display { Self.display(of: module) }
    static func display(of module: ShelfModule) -> Display {
        module.kind == ShelfModule.systemOverview ? .all : module.display == Display.cpu.rawValue ? .cpu : .memory
    }

    static func module(_ module: ShelfModule, showing mode: Display) -> ShelfModule {
        var changed = module; changed.display = mode.rawValue
        return changed
    }

    func menuItems() -> [NSMenuItem] {
        let monitor = ShelfMenuItem("打开活动监视器") {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.ActivityMonitor") {
                NSWorkspace.shared.openApplication(at: url, configuration: .init())
            }
        }
        guard display != .all else { return [monitor] }
        var items: [NSMenuItem] = [monitor, .separator()]
        for (mode, title) in [(Display.cpu, "CPU"), (.memory, "内存")] {
            let item = ShelfMenuItem(title) { [weak self] in
                guard let self, self.display != mode else { return }
                self.onModuleChange?(Self.module(self.module, showing: mode), "系统状态改为显示\(title)。")
            }
            item.state = display == mode ? .on : .off
            items.append(item)
        }
        return items
    }

    // MARK: 栏上的样子

    /// 只看一项时位图里是没有水的样子；水和水里的字在动画图层里（见 liveSource），由系统渲染进程播放。
    func draw(in rect: CGRect, span: Int, base: CGFloat) {
        if let level { Self.drawLevel(in: rect, span: span, level, wet: false) }
        else { Self.drawColumns(in: rect, span: span, cpu: latest?.cpu ?? 0, memory: latest?.memory ?? 0, battery: latest?.battery) }
    }

    /// 示意 Dock 上画一张静止的：水面一道浅波。
    func drawStill(in rect: CGRect, span: Int, base: CGFloat) {
        if let level { Self.drawStillLevel(in: rect, span: span, level) } else { draw(in: rect, span: span, base: base) }
    }

    /// 几项并排：名称、大数字、细条。左右两侧按 1 格显示时只放 CPU。电量低时细条变红。
    static func drawColumns(in rect: CGRect, span: Int, cpu: Double, memory: Double, battery: SystemStatusSample.Battery? = nil) {
        typealias Tile = DockWidgetTile
        let dark = DockWidgetDrawing.isDark
        var items: [(name: String, value: Double, color: UInt32)] = [("CPU", cpu, 0x2F80F5)]
        if span > 1 { items.append(("内存", memory, 0xF5318C)) }
        if span > 2, let battery { items.append(("电池", battery.level, battery.level <= 0.2 && !battery.isCharging ? 0xFF4A3D : 0x22B45F)) }
        Tile.shell(in: rect, fill: [Tile.rgb(dark ? 0x2B303A : 0xEEF2F8)], line: Tile.rgb(dark ? 0x475063 : 0xD0D9E6)) { context, box, _ in
            let ink = Tile.ink(dark: dark), pitch = box.width / CGFloat(items.count), size: CGFloat = span > 2 ? 10.4 : 9.4, pad: CGFloat = span == 1 ? 3.6 : 4.6
            for (index, item) in items.enumerated() {
                let x = box.minX + pitch * CGFloat(index) + pad, width = pitch - pad * 2
                if index > 0 { context.setFillColor(ink.withAlphaComponent(0.14).cgColor); context.fill(CGRect(x: x - pad - 0.2, y: 10, width: 0.4, height: 17)) }
                Tile.text(context, item.name, 5, .semibold, Tile.faint(dark: dark), x: x, y: 24.1)
                Tile.text(context, percent(item.value), size, .bold, ink, x: x, y: 13.8, limit: width + 1, digits: true)
                Tile.meter(context, CGRect(x: x, y: 9, width: width, height: 2.2), CGFloat(item.value), Tile.rgb(item.color), track: Tile.rgb(dark ? 0x4A5262 : 0xD3DAE5))
            }
        }
    }

    /// 只看一项时的样子：淡色底，占用多少水涨多高，水会漫过字；左边大数字和名称，中号右边再放另一项和细条。超过 80% 整块变橙。
    struct Level: Equatable { var name: String, value: Double, otherName: String, other: Double }
    private var level: Level? {
        let cpu = latest?.cpu ?? 0, memory = latest?.memory ?? 0
        switch display {
        case .cpu: return Level(name: "CPU", value: cpu, otherName: "内存", other: memory)
        case .memory: return Level(name: "内存", value: memory, otherName: "CPU", other: cpu)
        case .all: return nil
        }
    }
    static let sample = Level(name: "内存", value: 0.62, otherName: "CPU", other: 0.18)

    /// 水上（wet 为假）和水下的底色、字色；超过 80% 变橙。面板上的大块也用它。
    static func levelColors(_ value: Double, wet: Bool) -> (fill: [NSColor], ink: NSColor) {
        let high = value > 0.8, dark = DockWidgetDrawing.isDark
        let fill: [UInt32], ink: UInt32
        switch (wet, dark) {
        case (false, false): fill = high ? [0xFFF1E0, 0xFFE6C9] : [0xE6EFFC, 0xD8E6FB]; ink = high ? 0x7A3E00 : 0x1B4684
        case (false, true): fill = high ? [0x4A3420, 0x3A2818] : [0x263752, 0x1D2B42]; ink = high ? 0xFFE2C2 : 0xD3E3FF
        case (true, false): fill = high ? [0xFFB04A, 0xFF9319] : [0x5BA0FF, 0x3784FA]; ink = high ? 0x3A1C00 : 0x0B1B33
        case (true, true): fill = high ? [0xE98A1F, 0xC96A0C] : [0x3F86F2, 0x2A66D6]; ink = 0xFFFFFF
        }
        return (fill.map { DockWidgetTile.rgb($0) }, DockWidgetTile.rgb(ink))
    }

    /// 没有水（wet 为假）或全是水的一整块，两张叠起来由水面切开，字正好对齐。
    static func drawLevel(in rect: CGRect, span: Int, _ level: Level, wet: Bool) {
        typealias Tile = DockWidgetTile
        let colors = levelColors(level.value, wet: wet)
        Tile.flat(in: rect, fill: colors.fill) { context, box, _ in levelTexts(context, box, span: span, level, ink: colors.ink) }
    }

    private static func levelTexts(_ context: CGContext, _ box: CGRect, span: Int, _ level: Level, ink: NSColor) {
        typealias Tile = DockWidgetTile
        let number = "\(Int((max(0, level.value) * 100).rounded()))", long = number.count > 2, soft = ink.withAlphaComponent(0.85)
        let size: CGFloat = span == 1 ? (long ? 10 : 13) : long ? 11.5 : 15, unit: CGFloat = span == 1 ? 6 : long ? 5.6 : 7
        let width = Tile.width(number, size, .bold, digits: true), y = box.minY + (span == 1 ? 13.2 : 13.6)
        let x = span == 1 ? box.midX - (width + 0.5 + Tile.width("%", unit, .semibold)) / 2 : box.minX + 6
        Tile.text(context, number, size, .bold, ink, x: x, y: y, digits: true)
        Tile.text(context, "%", unit, .semibold, ink.withAlphaComponent(0.75), x: x + width + 0.5, y: y)
        guard span > 1 else { Tile.text(context, level.name, 6.4, .semibold, soft, x: box.midX, y: box.minY + 5.4, anchor: 0.5); return }
        Tile.text(context, level.name, 6.8, .semibold, soft, x: x + 0.3, y: box.minY + 5.2)
        let right = box.maxX - 6, wide: CGFloat = 25, small: CGFloat = level.other >= 0.995 ? 4.5 : 5
        Tile.text(context, level.otherName, small, .semibold, soft, x: right - wide, y: box.minY + 16.2)
        Tile.text(context, percent(level.other), small, .semibold, ink, x: right, y: box.minY + 16.2, anchor: 1, digits: true)
        Tile.meter(context, CGRect(x: right - wide, y: box.minY + 11.6, width: wide, height: 2.1), CGFloat(level.other), ink, track: ink.withAlphaComponent(0.22))
    }

    static func drawStillLevel(in rect: CGRect, span: Int, _ level: Level) {
        drawLevel(in: rect, span: span, level, wet: false)
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let pond = Pond(size: rect.size)
        NSGraphicsContext.saveGraphicsState()
        context.translateBy(x: rect.minX, y: rect.minY + pond.top(level.value))
        context.addPath(pond.surface(phase: 0)); context.clip()
        context.translateBy(x: -rect.minX, y: -rect.minY - pond.top(level.value))
        drawLevel(in: rect, span: span, level, wet: true)
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: 水面

    private var pool: PondSource?
    /// 水里那张图画的是什么：应用栏每次刷新都会来取图层，内容没变就不重画。
    private var wetKey = ""
    /// 波浪按同一个起点算相位，重建时不跳。
    private let waveEpoch = CACurrentMediaTime()

    func liveSource(size: CGSize, span: Int, base: CGFloat) -> PondSource? {
        guard let level else { pool = nil; return nil }
        if pool?.pond.size != size { pool = PondSource(Pond(size: size), epoch: waveEpoch); wetKey = "" }
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let key = "\(span) \(dark) \(level.name) \(Self.percent(level.value)) \(level.value > 0.8) \(Self.percent(level.other))"
        let wet = key == wetKey ? nil : DockWidgetDrawing.image(size: size) { Self.drawLevel(in: $0, span: span, level, wet: true) }
        wetKey = key
        pool?.show(wet, value: level.value)
        return pool
    }
}

/// 栏上的水的来源。一个图层只能挂在一处，每块屏的应用栏各要一份，水位和画面一起更新。
@MainActor
final class PondSource {
    let pond: Pond
    private let epoch: CFTimeInterval
    private var ponds: [PondLayer] = []
    private var wet: NSImage?
    private var value = 0.0

    init(_ pond: Pond, epoch: CFTimeInterval) { self.pond = pond; self.epoch = epoch }

    /// 新做一份，拿到后马上挂上；不再挂在任何图标上的随后丢掉。
    func makeLayer() -> CALayer {
        dropUnused()
        let layer = PondLayer(pond, epoch: epoch)
        layer.show(wet, value: value)
        ponds.append(layer)
        return layer.container
    }
    func show(_ wet: NSImage?, value: Double) {
        dropUnused()
        if let wet { self.wet = wet }
        self.value = value
        for pond in ponds { pond.show(wet, value: value) }
    }
    private func dropUnused() { ponds.removeAll { $0.container.superlayer == nil } }
}

/// 一池水的尺寸和水面形状。栏上按画布 37 点高换算到实际大小，面板上是一整块。左下为原点。
@MainActor
struct Pond {
    let size: CGSize, box: CGRect, contour: CGPath
    /// 波浪的大小，栏上是画布的一点。
    private let u: CGFloat

    init(size: CGSize) {
        self.size = size; u = size.height / DockWidgetTile.canvas
        box = DockWidgetTile.flatBox(in: CGRect(origin: .zero, size: size)).applying(CGAffineTransform(scaleX: u, y: u))
        contour = DockWidgetTile.contour(box, DockWidgetTile.corner * u)
    }
    init(slab size: CGSize) {
        self.size = size; u = 4
        box = CGRect(origin: .zero, size: size); contour = DockWidgetTile.contour(box, 14)
    }
    func top(_ value: Double) -> CGFloat { box.minY + box.height * CGFloat(max(0.04, min(1, value))) }
    /// 某一刻的水（水面在 y = 0）：主波走两个波长、副波反向走一个波长，phase 从 0 到 1 首尾相接。
    func surface(phase: Double) -> CGPath {
        let path = CGMutablePath(), steps = Int(max(size.width / u, size.width / 2))
        path.move(to: CGPoint(x: 0, y: -size.height * 1.5))
        for step in 0...steps {
            let part = CGFloat(step) / CGFloat(steps), x = Double(size.width / u * part), y = 0.6 * sin(2 * .pi * (x / 34 + 2 * phase)) + 0.25 * sin(2 * .pi * (x / 57 - phase) + 1.3)
            path.addLine(to: CGPoint(x: size.width * part, y: CGFloat(y) * u))
        }
        path.addLine(to: CGPoint(x: size.width, y: -size.height * 1.5)); path.closeSubpath()
        return path
    }
}

/// 会动的水：container 按轮廓裁切；water 是整块泡在水里的样子，被 surface 切出水面以下的部分。
@MainActor
final class PondLayer {
    let pond: Pond, container = CALayer()
    private let water = CALayer(), surface = CAShapeLayer()
    private var shownTop: CGFloat?

    init(_ pond: Pond, epoch: CFTimeInterval, period: CFTimeInterval = 9) {
        self.pond = pond
        let clip = CAShapeLayer()
        container.bounds = CGRect(origin: .zero, size: pond.size)
        clip.frame = container.bounds; clip.path = pond.contour
        container.mask = clip
        water.frame = container.bounds; water.contentsGravity = .resize
        clip.contentsScale = 4; surface.contentsScale = 4
        surface.anchorPoint = .zero; surface.bounds = container.bounds
        let frames = 54, paths = (0...frames).map { pond.surface(phase: Double($0) / Double(frames)) }
        surface.path = paths[0]
        let wave = CAKeyframeAnimation(keyPath: "path")
        wave.values = paths; wave.calculationMode = .linear
        wave.duration = period; wave.repeatCount = .infinity
        wave.beginTime = epoch; wave.isRemovedOnCompletion = false
        surface.add(wave, forKey: "surface")
        water.mask = surface
        container.addSublayer(water)
    }

    /// 换上泡在水里的那张图（nil 为不换）；水位变化带一点回弹滑过去。
    func show(_ wet: NSImage?, value: Double) {
        let target = pond.top(value)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let wet { water.contents = (wet.representations.first as? NSBitmapImageRep)?.cgImage }
        if shownTop != target {
            surface.position = CGPoint(x: 0, y: target)
            if let old = shownTop {
                let spring = CASpringAnimation(keyPath: "position.y")
                spring.fromValue = old; spring.toValue = target
                spring.damping = 14; spring.stiffness = 120; spring.mass = 1
                spring.duration = spring.settlingDuration
                surface.add(spring, forKey: "level")
            }
            shownTop = target
        }
        CATransaction.commit()
    }
}

/// 面板最上面的一池水：大数字和名称，水多高就是占用多少，和栏上同一套颜色和波浪。
@MainActor
final class PondView: NSView {
    struct Face: Equatable { var name: String, value: Double, note: String? = nil }
    private let live: PondLayer, digits: CGFloat
    private var face: Face?

    init(size: CGSize, digits: CGFloat) {
        live = PondLayer(Pond(slab: size), epoch: CACurrentMediaTime(), period: 18); self.digits = digits
        super.init(frame: CGRect(origin: .zero, size: size))
        wantsLayer = true; layerContentsRedrawPolicy = .never
        live.container.frame = bounds
        layer?.addSublayer(live.container)
        setAccessibilityElement(true); setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); redraw() }

    func show(_ face: Face) {
        guard face != self.face else { return }
        self.face = face; redraw()
        setAccessibilityValue(([face.name + " " + SystemStatusWidget.percent(face.value)] + [face.note].compactMap { $0 }).joined(separator: "，"))
    }
    private func redraw() {
        guard let face else { return }
        let dry = DockWidgetDrawing.image(size: bounds.size) { draw(face, in: $0, wet: false) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.contents = (dry.representations.first as? NSBitmapImageRep)?.cgImage
        CATransaction.commit()
        live.show(DockWidgetDrawing.image(size: bounds.size) { draw(face, in: $0, wet: true) }, value: face.value)
    }
    private func draw(_ face: Face, in box: CGRect, wet: Bool) {
        typealias Tile = DockWidgetTile
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let colors = SystemStatusWidget.levelColors(face.value, wet: wet), ink = colors.ink, soft = ink.withAlphaComponent(0.88)
        Tile.slab(context, box, fill: colors.fill) {
            let number = "\(Int((max(0, face.value) * 100).rounded()))", baseline = box.maxY - digits * 1.1
            Tile.text(context, number, digits, .bold, ink, x: 13, y: baseline, digits: true)
            Tile.text(context, "%", digits * 0.46, .semibold, ink.withAlphaComponent(0.8), x: 14 + Tile.width(number, digits, .bold, digits: true), y: baseline)
            Tile.text(context, face.name, 13, .semibold, soft, x: 14, y: 13.4)
            if let note = face.note { Tile.text(context, note, 12, .semibold, soft, x: box.maxX - 13, y: 13.4, anchor: 1, digits: true) }
        }
    }
}

/// 展开面板：上面是水，中间是其余几项，下面是各个 App 的占用；看内存时列出全部，放不下的往下滚。
@MainActor
final class SystemStatusPanelView: WidgetPanelView {
    private let display: SystemStatusWidget.Display
    private let ponds: [PondView]
    private var sample: SystemStatusSample?
    let list: AppUsageListView, scroll = NSScrollView()
    private var scrolledAt = -TimeInterval.infinity, isForwarding = false
    /// 最多露出六行半，留半行看得出下面还有。
    private static let shownRows: CGFloat = 6.5

    init(width: CGFloat, display: SystemStatusWidget.Display) {
        self.display = display
        let half = CGSize(width: (width - Self.rowGap) / 2, height: 92)
        ponds = display == .all ? [PondView(size: half, digits: 32), PondView(size: half, digits: 32)] : [PondView(size: CGSize(width: width, height: 100), digits: 40)]
        list = AppUsageListView(width: width)
        super.init(width: width)
        for pond in ponds { pond.isHidden = true; addSubview(pond) }
        list.onOpen = { [weak self] in self?.closeWidgetPanel() }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.scrollerStyle = .overlay
        scroll.scrollerInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        scroll.horizontalScrollElasticity = .none
        scroll.wantsLayer = true; scroll.layer?.cornerRadius = 12; scroll.layer?.cornerCurve = .continuous; scroll.layer?.masksToBounds = true
        scroll.documentView = list; scroll.isHidden = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        addSubview(scroll)
    }
    @objc private func scrolled() { scrolledAt = ProcessInfo.processInfo.systemUptime; list.followPointer() }
    /// 指针在水面或读数上时，滚的也是下面的列表；列表自己不要的会再传回来，不能又交给它。
    override func scrollWheel(with event: NSEvent) {
        guard !scroll.isHidden, !isForwarding else { super.scrollWheel(with: event); return }
        isForwarding = true; defer { isForwarding = false }
        scroll.scrollWheel(with: event)
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    func update(_ sample: SystemStatusSample) {
        self.sample = sample
        let rows = display == .memory ? sample.topMemory.map { ($0.pid, Double($0.bytes), Self.size($0.bytes)) } : sample.topApps.map { ($0.pid, $0.cpu, SystemStatusWidget.percent($0.cpu)) }
        let most = rows.map(\.1).max() ?? 0
        // 正在滚时次序先不动，停下再排。
        if ProcessInfo.processInfo.systemUptime - scrolledAt > 0.4 {
            list.entries = rows.compactMap { pid, amount, value in NSRunningApplication(processIdentifier: pid).map { .init(app: $0, value: value, part: most > 0 ? amount / most : 0) } }
        }
        let cpu = PondView.Face(name: "CPU", value: sample.cpu), memory = PondView.Face(name: "内存", value: sample.memory, note: display == .all ? nil : Self.memory(sample))
        for (pond, face) in zip(ponds, display == .all ? [cpu, memory] : [display == .cpu ? cpu : memory]) { pond.show(face); pond.isHidden = false }
        // 排名变了，指针下可能已经换成别的 App：先不亮，等指针再动，免得退错。
        reload()
        list.reloadRows()
    }

    private static func memory(_ sample: SystemStatusSample) -> String {
        String(format: "%.1f / %.0f GB", Double(sample.memoryUsed) / 1_073_741_824, Double(sample.memoryTotal) / 1_073_741_824)
    }
    static func size(_ bytes: UInt64) -> String {
        let mega = Double(bytes) / 1_048_576
        return mega >= 1000 ? String(format: "%.1f GB", mega / 1024) : String(format: "%.0f MB", mega)
    }
    static func duration(_ minutes: Int) -> String { String(format: "%d:%02d", minutes / 60, minutes % 60) }
    static func rate(_ bytes: Double) -> String {
        switch bytes {
        case ..<1_000: return "\(Int(bytes)) B/s"
        case ..<1_000_000: return String(format: "%.0f KB/s", bytes / 1_000)
        default: return String(format: "%.1f MB/s", bytes / 1_000_000)
        }
    }

    override func compose() -> CGFloat {
        guard let sample else { text("正在读取…", 13, .regular, GlassInk.secondary, x: 0, middle: 10); return 20 }
        if !painting { for (index, pond) in ponds.enumerated() { pond.setFrameOrigin(CGPoint(x: CGFloat(index) * (pond.frame.width + Self.rowGap), y: 0)) } }
        var readings: [(symbol: String, name: String, value: String)] = []
        switch display {
        case .cpu: readings.append(("memorychip", "内存", Self.memory(sample)))
        case .memory: readings.append(("cpu", "CPU", SystemStatusWidget.percent(sample.cpu)))
        case .all: if let battery = sample.battery { readings.append((battery.isCharging ? "battery.100percent.bolt" : "battery.75percent", "电池", SystemStatusWidget.percent(battery.level))) }
        }
        readings += [("arrow.down", "下载", Self.rate(sample.downloadPerSecond)), ("arrow.up", "上传", Self.rate(sample.uploadPerSecond))]
        let lines = CGRect(x: 0, y: ponds[0].frame.height + Self.blockGap, width: width, height: CGFloat(readings.count) * 26 + 8)
        card(lines)
        for (index, line) in readings.enumerated() {
            let middle = lines.minY + 17 + CGFloat(index) * 26
            symbol(line.symbol, 12, GlassInk.secondary, at: CGPoint(x: 21, y: middle))
            text(line.name, 13, x: 38, middle: middle)
            text(line.value, 13, .medium, x: width - 12, middle: middle, anchor: 1, digits: true)
        }
        if !painting { scroll.isHidden = list.entries.isEmpty }
        guard !list.entries.isEmpty else { return lines.maxY }
        text(display == .memory ? "App 占用" : "占用最高", 11, .regular, GlassInk.secondary, x: 2, middle: lines.maxY + 13)
        let full = AppUsageListView.height(list.entries.count), most = 4 + Self.shownRows * AppUsageListView.rowHeight
        let apps = CGRect(x: 0, y: lines.maxY + 23, width: width, height: min(full, most))
        card(apps)
        if !painting {
            scroll.frame = apps
            scroll.verticalScrollElasticity = full > most ? .allowed : .none
            list.setFrameSize(CGSize(width: width, height: full))
        }
        return apps.maxY
    }
}

/// 占用列表：一行一个 App，点一行切过去，指针停上去可以退出它。行多时放在滚动区里。
@MainActor
final class AppUsageListView: WidgetPanelView {
    struct Entry { let app: NSRunningApplication, value: String, part: Double }
    static let rowHeight: CGFloat = 30
    var entries: [Entry] = []
    var onOpen: (() -> Void)?

    override func compose() -> CGFloat {
        for (index, entry) in entries.enumerated() { appRow(entry, CGRect(x: 4, y: 4 + CGFloat(index) * Self.rowHeight, width: width - 8, height: Self.rowHeight)) }
        return Self.height(entries.count)
    }
    static func height(_ rows: Int) -> CGFloat { CGFloat(rows) * rowHeight + 8 }

    /// 滚动后指针没动、下面的行换了：按现在的位置重新亮。
    func followPointer() {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        hover(visibleRect.contains(point) ? zone(at: point)?.id : nil)
    }

    private static func canQuit(_ app: NSRunningApplication) -> Bool {
        app.bundleIdentifier != "com.apple.finder" && app.processIdentifier != ProcessInfo.processInfo.processIdentifier
    }
    private func appRow(_ entry: Entry, _ row: CGRect) {
        let app = entry.app, pid = app.processIdentifier, name = app.localizedName ?? "", quits = Self.canQuit(app)
        let wide = GlassInk.capsuleWidth("退出") - 6, quit = CGRect(x: row.maxX - 8 - wide, y: row.midY - 9, width: wide, height: 18)
        let onRow = zone("app-\(pid)", row, name, value: entry.value, press: { [weak self] in app.activate(); self?.onOpen?() })
        // 正常退出，有没保存的内容时由那个 App 自己问。
        let onQuit = quits && zone("quit-\(pid)", quit.insetBy(dx: -4, dy: -4), "退出“\(name)”", needsHover: true, press: { app.terminate() })
        let hot = onRow || onQuit
        if hot { fill(row, radius: 9, .controlAccentColor) }
        if painting, let path = app.bundleURL?.path, let icon = DockWidgetIconCache.shared.icon(forFile: path, then: { [weak self] in self?.needsDisplay = true }) {
            icon.draw(in: CGRect(x: 11, y: row.midY - 10, width: 20, height: 20), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        let bar = CGRect(x: width - 124, y: row.midY - 2, width: 46, height: 4)
        if hot, quits { if painting { GlassInk.capsuleOnAccent("退出", in: quit, hovered: onQuit) } } else {
            meter(bar, CGFloat(entry.part), hot ? .white : DockWidgetTile.rgb(0x3186F6), track: hot ? NSColor(white: 1, alpha: 0.3) : .labelColor.withAlphaComponent(0.12))
            text(entry.value, 12, .medium, hot ? .white : .labelColor, x: width - 12, middle: row.midY, anchor: 1, digits: true, plain: hot)
        }
        text(name, 13, .regular, hot ? .white : .labelColor, x: 38, middle: row.midY, limit: bar.minX - 8 - 38, plain: hot)
    }
}
