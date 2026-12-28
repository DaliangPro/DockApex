import AppKit
import ApplicationServices

/// 悬浮条避让：已运行的 App（尤其语音输入条这类辅助程序的浮窗）读不到应用栏占位，会按“底部没有 Dock”摆放，
/// 伸进应用栏。系统只认系统 Dock 的广播，隐藏时它总广播 0，先后启动都会丢占位，只能把窗口挪开。
/// 监听第三方程序的窗口出现、移动、改尺寸事件，事件一到立即检查（每 0.5 秒的轮询作兜底），
/// 伸进应用栏的小浮窗用辅助功能整体挪开一个占位厚度（保留它原本离边的间距）。
/// 不动：本应用与苹果系统进程的窗口、辅助功能里不是窗口或不让挪的、按着鼠标时（可能正在拖它）、
/// 真实位置尺寸与屏上边框对不上的（最小化或恢复的神灯动画中，屏上边框是贴着底边的小框）。
/// 挪开后 1.5 秒内又回到被挪走前的原位置算一次较劲，两次后放手，直到这个窗口关掉或被收起再出现；
/// 跟着光标换到新位置再伸进来不算较劲，继续按新位置挪开。
/// 输入法：启动时拿到的占位会被系统 Dock 之后的广播清掉，语音条同样要挪；候选框不挪。
final class DockFloatingAvoidance: @unchecked Sendable {
    struct Report: Sendable { var moved = 0; var released = 0; var lastApp = "" }
    private enum MoveResult { case moved, failed, animating }

    fileprivate struct SendableAXElement: @unchecked Sendable {
        let raw: AXUIElement
    }

    private struct Tracked {
        var movedAt: TimeInterval?
        /// 被我们挪走前的原位置；回到这里才算较劲，换到新位置伸进栏要再挪。
        var movedFrom: CGRect?
        var fights = 0
        var failures = 0
        var released = false
        /// 上次真实位置尺寸对不上时的屏上边框。
        var mismatch: CGRect?
        /// 高层级覆盖窗若本身不可移动（如录屏边框），记下静止外框以免空问；外框一变或重现即重新尝试。
        var unmovableFrame: CGRect?
    }

    private let queue = DispatchQueue(label: "io.daliang.dockfolders.floating-avoidance", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var zones: [DockWorkAreaZone] = []
    private var allScreenFrames: [CGRect] = []
    private var nativeReservedDisplayUUID: String?
    private var nativeSettledAfter: Date?
    private var tracked: [CGWindowID: Tracked] = [:]
    private var onScreenWindows = Set<CGWindowID>()
    /// 浮在普通窗口上面的窗口和它的层级。
    private var highLayers: [CGWindowID: Int] = [:]
    private var elementCache: [CGWindowID: AXUIElement] = [:]
    private var elementOwner: [CGWindowID: pid_t] = [:]
    private var systemCache: [pid_t: Bool] = [:]
    private var inputMethodCache: [pid_t: Bool] = [:]
    /// 输入法语音条被我们挪到的底边。它带阴影，挪好后仍伸进占位一点，靠这个认出已经挪过；收起再出现也不重复往上推。
    private var inputBarSpots: [CGWindowID: CGFloat] = [:]
    /// 正在监听的输入法进程，只在监听线程上读写。
    private var observedInputMethods = Set<pid_t>()
    private var nonRegularCache: [pid_t: Bool] = [:]
    private var launchDateCache: [pid_t: Date] = [:]
    private let ownBundlePath = Bundle.main.bundleURL.path
    /// 统计单独加锁：主线程写诊断时直接读，不等后台扫描（扫描里的辅助功能调用可能要几百毫秒）。
    private let reportLock = NSLock()
    private var report = Report()
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let onMove: @Sendable (String, CGFloat) -> Void

    /// 辅助功能事件在独立线程的 run loop 上接收，不经过主线程。
    private var observerThread: Thread?
    private var observerLoop: CFRunLoop?
    private var observers: [pid_t: AXObserver] = [:]
    private var runningObserver: NSKeyValueObservation?
    private var launchObserver: NSObjectProtocol?
    private var scanQueued = false
    private var nudgeQueued = false
    private var burstUntil: TimeInterval = 0
    private var isFastTimer = false
    private let eventLock = NSLock()
    private var pendingEventPIDs = Set<pid_t>()
    private var forwardQueued = false
    /// 窗口事件同时把触发事件的进程号转给大窗口避让（在主线程调用，零延迟合并），优先第一眼扫描该进程。
    var onWindowEvent: (@MainActor (Set<pid_t>) -> Void)?
    /// 推过输入法的语音条：说明这个输入法已经不知道应用栏占了多高（在主线程调用）。
    var onInputBarLift: (@MainActor (pid_t) -> Void)?

    init(onMove: @escaping @Sendable (String, CGFloat) -> Void) { self.onMove = onMove }

    /// 开始监听窗口事件（只调用一次）；占位区为空时事件到了也不做事。
    @MainActor
    func startObserving() {
        guard observerThread == nil else { return }
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            self?.observerLoop = CFRunLoopGetCurrent()
            ready.signal()
            // run loop 没有输入源会立即返回；挂一个永不触发的计时器保持运行。
            let keepAlive = CFRunLoopTimerCreateWithHandler(nil, .greatestFiniteMagnitude, 0, 0, 0) { _ in }
            CFRunLoopAddTimer(CFRunLoopGetCurrent(), keepAlive, .defaultMode)
            CFRunLoopRun()
        }
        thread.name = "io.daliang.dockfolders.floating-observers"
        thread.qualityOfService = .userInteractive
        observerThread = thread
        thread.start()
        ready.wait()
        for app in NSWorkspace.shared.runningApplications { watch(app) }
        // 后台类 App（没有 Dock 图标的语音输入条、截图工具等）启动和退出时系统不发启动、退出通知，要看运行列表的变化。
        runningObserver = NSWorkspace.shared.observe(\.runningApplications, options: [.new, .old]) { [weak self] _, change in
            for app in change.newValue ?? [] where change.kind == .insertion { self?.watch(app) }
            for app in change.oldValue ?? [] where change.kind == .removal { self?.unwatch(app.processIdentifier) }
        }
        // 刚进列表时 App 的类型可能还没报上来，苹果自带的普通 App 会被当成后台进程跳过；等启动通知再登记一次，已登记的不重复。
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.watch(app) }
        }
    }

    /// 全部普通窗口应用（含访达、备忘录、Safari 等苹果自带应用）及第三方辅助进程均监听窗口事件；
    /// 苹果后台守护进程与本应用自身不监听。输入法只看窗口出现、移动、改尺寸，并且只管语音条（见 inputWindowEvent）。
    /// 刚启动的 App 还没准备好时登记不上，隔 1、3、9 秒再试。
    private func watch(_ app: NSRunningApplication, attempt: Int = 0) {
        let pid = app.processIdentifier
        let isRegularApp = app.activationPolicy == .regular, isInput = Self.isInputMethodApplication(app)
        guard pid != ownPID,
              isRegularApp || !Self.isSystemApplication(app, ownBundlePath: ownBundlePath),
              let loop = observerLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            guard let self, self.observers[pid] == nil else { return }
            var observer: AXObserver?
            guard AXObserverCreate(pid, dockFloatingObserverCallback, &observer) == .success, let observer else { return }
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.25)
            let context = Unmanaged.passUnretained(self).toOpaque()
            var registered = 0
            let changes = [kAXWindowCreatedNotification, kAXWindowMovedNotification, kAXWindowResizedNotification]
            for name in changes + (isInput ? [] : [kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification, kAXCreatedNotification]) {
                if AXObserverAddNotification(observer, element, name as CFString, context) == .success { registered += 1 }
            }
            guard registered > 0 else {
                guard attempt < 3 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + pow(3, Double(attempt))) { [weak self] in
                    if !app.isTerminated { self?.watch(app, attempt: attempt + 1) }
                }
                return
            }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
            self.observers[pid] = observer
            if isInput { self.observedInputMethods.insert(pid) }
        }
        CFRunLoopWakeUp(loop)
    }

    private func unwatch(_ pid: pid_t) {
        queue.async { [weak self] in
            guard let self else { return }
            self.systemCache.removeValue(forKey: pid)
            self.inputMethodCache.removeValue(forKey: pid)
            self.nonRegularCache.removeValue(forKey: pid)
            self.launchDateCache.removeValue(forKey: pid)
            for (wid, owner) in self.elementOwner where owner == pid {
                self.elementCache.removeValue(forKey: wid)
                self.elementOwner.removeValue(forKey: wid)
                self.onScreenWindows.remove(wid)
                self.highLayers.removeValue(forKey: wid)
                self.inputBarSpots.removeValue(forKey: wid)
            }
        }
        guard let loop = observerLoop else { return }
        CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            self?.observedInputMethods.remove(pid)
            guard let observer = self?.observers.removeValue(forKey: pid) else { return }
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        CFRunLoopWakeUp(loop)
    }

    /// 输入法打字时候选框每个字都在动，这些事件只量一下位置就放过；是伸进应用栏的语音条才挪、才补扫，也不惊动大窗口让位。
    private func inputWindowEvent(pid: pid_t, element: SendableAXElement) {
        queue.async { [self] in
            guard !zones.isEmpty else { return }
            AXUIElementSetMessagingTimeout(element.raw, 0.08)
            guard let position = Self.position(element.raw), let size = Self.size(element.raw) else { return }
            let frame = CGRect(x: position.x, y: CGDisplayBounds(CGMainDisplayID()).height - position.y - size.height, width: size.width, height: size.height)
            guard let number = Self.windowNumber(element.raw), inputBarTarget(frame, window: number) != nil else { return }
            fastLiftObservedElement(element, pid: pid)
            activateBurstWindow()
            scan()
        }
    }

    private func inputBarTarget(_ frame: CGRect, window number: CGWindowID) -> CGPoint? {
        if let spot = inputBarSpots[number], abs(spot - frame.minY) < 2 { return nil }
        return DockWorkAreaGeometry.inputBarAdjustment(frame, zones: zones, allScreenFrames: allScreenFrames)
    }

    /// 窗口事件：对辅助浮窗直接零周转上抬，并安排完整扫描与大窗口让位。
    fileprivate func windowEvent(pid: pid_t, element: SendableAXElement?) {
        if observedInputMethods.contains(pid) {
            if let element { inputWindowEvent(pid: pid, element: element) }
            return
        }
        let shouldForward: Bool = eventLock.withLock {
            if pid > 0 { pendingEventPIDs.insert(pid) }
            guard !forwardQueued else { return false }
            forwardQueued = true
            return true
        }
        if shouldForward {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let pids: Set<pid_t> = self.eventLock.withLock {
                    let captured = self.pendingEventPIDs
                    self.pendingEventPIDs.removeAll()
                    self.forwardQueued = false
                    return captured
                }
                MainActor.assumeIsolated { self.onWindowEvent?(pids) }
            }
        }
        queue.async { [self] in
            if let element, pid > 0, pid != ownPID {
                fastLiftObservedElement(element, pid: pid)
            }
            activateBurstWindow()
            if !scanQueued {
                scanQueued = true
                queue.async { [self] in
                    scanQueued = false
                    scan()
                }
            }
        }
    }

    /// 修饰键或快捷键触发语音胶囊（常驻单例 orderFrontRegardless 未必发窗口创建通知）时，在首帧附近快速补扫并短暂提频。
    func nudgeSoon() {
        queue.async { [self] in
            guard !zones.isEmpty else { return }
            activateBurstWindow()
            guard !nudgeQueued else { return }
            nudgeQueued = true
            queue.asyncAfter(deadline: .now() + 0.018) { [self] in
                scan()
                queue.asyncAfter(deadline: .now() + 0.048) { [self] in
                    nudgeQueued = false
                    scan()
                }
            }
        }
    }

    var summary: Report { reportLock.withLock { report } }

    /// 占位区为空即停止扫描。常态以 600ms 低频兜底（空闲近乎 0% CPU），按键/修饰键/窗口事件触发后短暂切 65ms 突发帧率。
    func update(zones: [DockWorkAreaZone], allScreenFrames: [CGRect] = [],
                nativeReservedDisplayUUID: String? = nil, nativeSettledAfter: Date? = nil) {
        queue.async { [self] in
            self.zones = zones
            self.allScreenFrames = allScreenFrames
            self.nativeReservedDisplayUUID = nativeReservedDisplayUUID
            self.nativeSettledAfter = nativeSettledAfter
            if zones.isEmpty {
                timer?.cancel(); timer = nil; isFastTimer = false; burstUntil = 0
                return
            }
            if timer == nil {
                scheduleFallbackTimer(fast: false)
            }
            scan()
        }
    }

    private func activateBurstWindow(duration: TimeInterval = 1.4) {
        guard !zones.isEmpty else { return }
        burstUntil = max(burstUntil, ProcessInfo.processInfo.systemUptime + duration)
        if !isFastTimer {
            scheduleFallbackTimer(fast: true)
        }
    }

    private func scheduleFallbackTimer(fast: Bool) {
        timer?.cancel()
        isFastTimer = fast
        let source = DispatchSource.makeTimerSource(queue: queue)
        let interval: DispatchTimeInterval = fast ? .milliseconds(65) : .milliseconds(600)
        let leeway: DispatchTimeInterval = fast ? .milliseconds(10) : .milliseconds(80)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        source.setEventHandler { [weak self] in self?.scan() }
        source.resume()
        timer = source
    }

    func stop() { update(zones: []) }

    /// 辅助功能回调直接交来的已上屏浮窗元素：仅对已确认在屏上的辅助浮窗直接挪开，避免触碰隐藏在 (0, 0) 的离屏宿主窗口。
    private func fastLiftObservedElement(_ wrapped: SendableAXElement, pid: pid_t) {
        guard !zones.isEmpty, AXIsProcessTrusted(), !isSystem(pid) else { return }
        let element = wrapped.raw
        // 输入法的事件先按位置认过是语音条，不等它进窗口列表，免得先在底下露一下再跳上去。
        guard let wid = Self.windowNumber(element),
              onScreenWindows.contains(wid) || isInputMethod(pid),
              isNonRegular(pid) || highLayers[wid] != nil else { return }
        AXUIElementSetMessagingTimeout(element, 0.08)
        guard Self.hasAllowedWindowRole(element), !Self.isMinimized(element) else { return }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        guard let position = Self.position(element), let size = Self.size(element) else { return }
        let actual = CGRect(x: position.x, y: primaryHeight - position.y - size.height, width: size.width, height: size.height)
        guard !alreadyHonorsNativeReservation(pid: pid, frame: actual),
              !Self.isUserDragging(near: actual, primaryHeight: primaryHeight),
              let target = isInputMethod(pid) ? inputBarTarget(actual, window: wid)
                  : adjustment(actual, element: element, layer: highLayers[wid] ?? 0) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var state = tracked[wid] ?? Tracked()
        if DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: state.movedFrom, movedAt: state.movedAt, current: actual, now: now) {
            state.fights += 1
            if state.fights >= 20, let movedAt = state.movedAt, now - movedAt < 0.03 {
                tracked[wid] = state
                return
            }
        }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &settable) == .success,
              settable.boolValue else { return }
        var point = CGPoint(x: target.x, y: primaryHeight - target.y - actual.height)
        guard let value = AXValueCreate(.cgPoint, &point),
              AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success else { return }
        elementCache[wid] = element
        elementOwner[wid] = pid
        if isInputMethod(pid) { inputBarSpots[wid] = target.y }
        state.movedAt = now
        state.movedFrom = actual
        state.failures = 0
        state.mismatch = nil
        state.unmovableFrame = nil
        tracked[wid] = state
        recordMoved(pid: pid, distance: max(abs(target.y - actual.minY), abs(target.x - actual.minX)))
    }

    private func scan() {
        guard !zones.isEmpty, AXIsProcessTrusted() else { return }
        // 窗口列表向子进程现要（见 WindowFeed）：在本进程读会占住窗口服务连接锁，让主线程提交界面干等。
        let list = WindowListFeed.shared.windows()
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let now = ProcessInfo.processInfo.systemUptime
        var seen = Set<CGWindowID>()
        var needsFastRetry = false
        for info in list {
            let number = info.number, pid = info.owner
            // 输入法候选框与语音胶囊（如微信输入法 asrWindowLevel = 2147483629）常在屏蔽层以上，不设 1000 层级上限。
            guard pid != ownPID, info.layer >= 0, info.alpha > 0.01 else { continue }
            seen.insert(number)
            let isHighLayer = info.layer > 0
            highLayers[number] = isHighLayer ? info.layer : nil
            let frame = CGRect(x: info.bounds.minX, y: primaryHeight - info.bounds.maxY, width: info.bounds.width, height: info.bounds.height)
            guard !isSystem(pid) else { continue }
            let isInput = isInputMethod(pid)
            if isInput, !isHighLayer { continue }
            guard let target = isInput ? inputBarTarget(frame, window: number)
                : DockWorkAreaGeometry.floatingAdjustment(frame, zones: zones, allScreenFrames: allScreenFrames, allowsTall: isHighLayer) else {
                if var settled = tracked[number], let movedAt = settled.movedAt, now - movedAt >= 0.35, settled.fights > 0 {
                    settled.fights = 0
                    tracked[number] = settled
                }
                continue
            }
            guard !alreadyHonorsNativeReservation(pid: pid, frame: frame),
                  !Self.isUserDragging(near: frame, primaryHeight: primaryHeight) else { continue }
            var state = tracked[number] ?? Tracked()
            if !isHighLayer, state.released { continue }
            if let unmovable = state.unmovableFrame {
                if DockWorkAreaGeometry.approximatelyEqual(unmovable, frame, tolerance: 2) { continue }
                state.unmovableFrame = nil
                state.failures = 0
            }
            if DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: state.movedFrom, movedAt: state.movedAt, current: frame, now: now) {
                state.fights += 1
                if !isHighLayer, state.fights >= 4 {
                    state.released = true
                    reportLock.withLock { report.released += 1 }
                    tracked[number] = state
                    continue
                }
                // 输入法语音胶囊在识别/波纹/单行展开等状态切换时会反复按旧缓存的 0 点底边重摆：绝不永久放手，
                // 仅在极端高频死循环（>=20 次）时限制到约 33Hz，既不盖住应用栏也不占 CPU。
                if isHighLayer, state.fights >= 20, let movedAt = state.movedAt, now - movedAt < 0.03 {
                    tracked[number] = state
                    needsFastRetry = true
                    continue
                }
            }
            let result = move(pid: pid, window: number, frame: frame, to: target, primaryHeight: primaryHeight, layer: info.layer)
            // 普通窗口（layer == 0）最小化或恢复动画中边框与 AX 真实尺寸对不上，80ms 后复查。
            if result == .animating, state.mismatch != frame {
                state.mismatch = frame; tracked[number] = state; needsFastRetry = true; continue
            }
            guard result == .moved else {
                state.failures += 1
                if isHighLayer {
                    if state.failures <= 3 {
                        needsFastRetry = true
                    } else if state.failures >= 5 {
                        state.unmovableFrame = frame
                    }
                } else if state.failures >= 4 {
                    state.released = true
                    reportLock.withLock { report.released += 1 }
                }
                tracked[number] = state
                continue
            }
            state.movedAt = now
            state.movedFrom = frame
            state.failures = 0
            state.mismatch = nil
            state.unmovableFrame = nil
            tracked[number] = state
            recordMoved(pid: pid, distance: max(abs(target.y - frame.minY), abs(target.x - frame.minX)))
        }
        // 收起或关掉的窗口重新出现时从头算。
        onScreenWindows = seen
        tracked = tracked.filter { seen.contains($0.key) }
        highLayers = highLayers.filter { seen.contains($0.key) }
        for wid in Array(elementCache.keys) where !seen.contains(wid) {
            elementCache.removeValue(forKey: wid)
            elementOwner.removeValue(forKey: wid)
        }
        if needsFastRetry {
            activateBurstWindow(duration: 0.8)
            if !scanQueued {
                scanQueued = true
                queue.asyncAfter(deadline: .now() + 0.05) { [self] in scanQueued = false; scan() }
            }
        } else if isFastTimer, now >= burstUntil, !zones.isEmpty {
            scheduleFallbackTimer(fast: false)
        }
    }

    private func recordMoved(pid: pid_t, distance: CGFloat) {
        guard distance >= 0.5 else { return }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        reportLock.withLock { report.moved += 1; report.lastApp = name }
        onMove(name, distance)
        if isInputMethod(pid) {
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.onInputBarLift?(pid) } }
        }
    }

    private static func isSystemApplication(_ app: NSRunningApplication?, ownBundlePath: String) -> Bool {
        guard let app else { return true }
        if app.bundleIdentifier?.hasPrefix("com.apple.") == true { return true }
        if let path = (app.bundleURL ?? app.executableURL)?.path,
           path.hasPrefix("/System/") || path.hasPrefix("/usr/") || path.hasPrefix(ownBundlePath) {
            return true
        }
        return false
    }

    private static func isInputMethodApplication(_ app: NSRunningApplication?) -> Bool {
        guard let app, app.activationPolicy != .regular else { return false }
        if app.bundleIdentifier?.contains(".inputmethod.") == true { return true }
        if let rawPath = (app.bundleURL ?? app.executableURL)?.standardizedFileURL.path {
            if rawPath.hasPrefix("/Library/Input Methods/")
                || rawPath.hasPrefix("/System/Library/Input Methods/")
                || rawPath.hasPrefix(NSHomeDirectory() + "/Library/Input Methods/") {
                return true
            }
        }
        return false
    }

    private func isSystem(_ pid: pid_t) -> Bool {
        if let cached = systemCache[pid] { return cached }
        if systemCache.count > 512 { systemCache.removeAll() }
        let value = Self.isSystemApplication(NSRunningApplication(processIdentifier: pid), ownBundlePath: ownBundlePath)
        systemCache[pid] = value
        return value
    }

    private func isInputMethod(_ pid: pid_t) -> Bool {
        if let cached = inputMethodCache[pid] { return cached }
        if inputMethodCache.count > 512 { inputMethodCache.removeAll() }
        let value = Self.isInputMethodApplication(NSRunningApplication(processIdentifier: pid))
        inputMethodCache[pid] = value
        return value
    }

    /// 在 WindowServer 预留区停稳后启动的进程（含后台无感同步后的微信输入法）已直接持有原生 57 点 visibleFrame；
    /// 其浮窗外框若仅底部/侧边透明阴影留白（如微信语音面板底部 30 点阴影）伸入占位区，可见胶囊本体已在应用栏上方，不再二次挪动以免闪烁。
    private func alreadyHonorsNativeReservation(pid: pid_t, frame: CGRect) -> Bool {
        guard let uuid = nativeReservedDisplayUUID,
              let settled = nativeSettledAfter,
              let zone = zones.first(where: { $0.displayUUID == uuid }),
              frame.intersects(zone.reservedFrame) else { return false }
        let launched: Date?
        if let cached = launchDateCache[pid] {
            launched = cached
        } else {
            let value = NSRunningApplication(processIdentifier: pid)?.launchDate
            if let value { launchDateCache[pid] = value }
            launched = value
        }
        guard let launched, launched > settled else { return false }
        let shadowAllowance = DockWorkAreaGeometry.inputBarShadow
        switch zone.position {
        case .bottom: return frame.minY >= zone.reservedFrame.maxY - shadowAllowance
        case .left:   return frame.minX >= zone.reservedFrame.maxX - shadowAllowance
        case .right:  return frame.maxX <= zone.reservedFrame.minX + shadowAllowance
        }
    }

    private func isNonRegular(_ pid: pid_t) -> Bool {
        if let cached = nonRegularCache[pid] { return cached }
        if nonRegularCache.count > 512 { nonRegularCache.removeAll() }
        let value = NSRunningApplication(processIdentifier: pid)?.activationPolicy != .regular
        nonRegularCache[pid] = value
        return value
    }

    private static func isUserDragging(near appKitRect: CGRect, primaryHeight: CGFloat) -> Bool {
        guard CGEventSource.buttonState(.combinedSessionState, button: .left),
              let loc = CGEvent(source: nil)?.location else { return false }
        let pointer = CGPoint(x: loc.x, y: primaryHeight - loc.y)
        return appKitRect.insetBy(dx: -32, dy: -32).contains(pointer)
    }

    /// 浮窗该挪到哪里。高大的只挪浮条一类：层级比 Dock（20）低的标准窗口是用户自己置顶的普通窗口，不动。
    private func adjustment(_ frame: CGRect, element: AXUIElement, layer: Int) -> CGPoint? {
        if let target = DockWorkAreaGeometry.floatingAdjustment(frame, zones: zones, allScreenFrames: allScreenFrames) { return target }
        guard layer > 0, let target = DockWorkAreaGeometry.floatingAdjustment(frame, zones: zones, allScreenFrames: allScreenFrames, allowsTall: true),
              layer >= 20 || !Self.isStandardWindow(element) else { return nil }
        return target
    }

    private static func isStandardWindow(_ element: AXUIElement) -> Bool {
        var subrole: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success
            && (subrole as? String) == kAXStandardWindowSubrole
    }

    private static func hasAllowedWindowRole(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        let allowedRoles: Set<String> = [kAXWindowRole, kAXPopoverRole, "AXSystemDialog"]
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success
            && (role as? String).map(allowedRoles.contains) == true
    }

    private static func isMinimized(_ element: AXUIElement) -> Bool {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &raw) == .success else { return false }
        return (raw as? Bool) == true
    }

    /// 在 App 的辅助功能窗口（含缓存与无焦点面板子元素兜底）里找到该浮窗，真实位置可挪则挪，写后读回核对。
    private func move(pid: pid_t, window number: CGWindowID, frame: CGRect, to target: CGPoint,
                      primaryHeight: CGFloat, layer: Int) -> MoveResult {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let element: AXUIElement
        if let cached = elementCache[number], Self.windowNumber(cached) == number {
            element = cached
        } else if let found = Self.findWindowElement(app: app, number: number) {
            elementCache[number] = found
            elementOwner[number] = pid
            element = found
        } else {
            elementCache.removeValue(forKey: number)
            elementOwner.removeValue(forKey: number)
            return .failed
        }
        AXUIElementSetMessagingTimeout(element, 0.15)
        guard Self.hasAllowedWindowRole(element), !Self.isMinimized(element) else { return .failed }
        guard let position = Self.position(element), let size = Self.size(element) else { return .failed }
        let actual = CGRect(x: position.x, y: primaryHeight - position.y - size.height, width: size.width, height: size.height)
        let destination: CGPoint
        let targetHeight: CGFloat
        let isInput = isInputMethod(pid)
        if layer > 0 {
            if alreadyHonorsNativeReservation(pid: pid, frame: actual) { return .moved }
            // 高层级浮窗（如微信语音输入胶囊）不会做最小化神灯缩略动画，但会在 60Hz 宽度展开动画中与快照差几像素：
            // 直接按实时 AX 几何现算目标位置，展开动画途中也始终保持在应用栏上方。
            guard let liveTarget = isInput ? inputBarTarget(actual, window: number) : adjustment(actual, element: element, layer: layer) else {
                if isInput { return .moved }
                // 快照里要挪、实时看已经在外面的算挪好；用户自己置顶的大窗口不挪，记下来免得反复问。
                return DockWorkAreaGeometry.floatingAdjustment(actual, zones: zones, allScreenFrames: allScreenFrames, allowsTall: true) == nil ? .moved : .failed
            }
            destination = liveTarget
            targetHeight = actual.height
        } else {
            guard abs(actual.minX - frame.minX) < 4, abs(actual.minY - frame.minY) < 4,
                  abs(actual.width - frame.width) < 4, abs(actual.height - frame.height) < 4 else { return .animating }
            destination = target
            targetHeight = frame.height
        }
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &settable) == .success, settable.boolValue else { return .failed }
        var point = CGPoint(x: destination.x, y: primaryHeight - destination.y - targetHeight)
        guard let value = AXValueCreate(.cgPoint, &point),
              AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success,
              let moved = Self.position(element) else { return .failed }
        guard abs(moved.x - point.x) < 4, abs(moved.y - point.y) < 4 else { return .failed }
        if isInput { inputBarSpots[number] = destination.y }
        return .moved
    }

    private static func findWindowElement(app: AXUIElement, number: CGWindowID) -> AXUIElement? {
        for attribute in [kAXWindowsAttribute, kAXChildrenAttribute] {
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, attribute as CFString, &raw) == .success,
               let elements = raw as? [AXUIElement],
               let found = elements.first(where: { windowNumber($0) == number }) {
                return found
            }
        }
        return nil
    }

    private static func position(_ element: AXUIElement) -> CGPoint? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &raw) == .success, let raw,
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var result = CGPoint.zero
        return AXValueGetValue(raw as! AXValue, .cgPoint, &result) ? result : nil
    }

    private static func size(_ element: AXUIElement) -> CGSize? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &raw) == .success, let raw,
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var result = CGSize.zero
        return AXValueGetValue(raw as! AXValue, .cgSize, &result) ? result : nil
    }

    /// 辅助功能窗口对应的窗口编号；大窗口避让也用它对上屏上窗口列表。
    static func windowNumber(_ element: AXUIElement) -> CGWindowID? {
        typealias Getter = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        var number: CGWindowID = 0
        guard unsafeBitCast(symbol, to: Getter.self)(element, &number) == 0, number != 0 else { return nil }
        return number
    }
}

private func dockFloatingObserverCallback(observer: AXObserver, element: AXUIElement, notification: CFString,
                                          refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    Unmanaged<DockFloatingAvoidance>.fromOpaque(refcon).takeUnretainedValue()
        .windowEvent(pid: pid, element: .init(raw: element))
}
