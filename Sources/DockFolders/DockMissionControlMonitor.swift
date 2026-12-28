import AppKit
import CoreGraphics
import Darwin

/// 实时追踪调度中心（Mission Control / App Exposé）并在原生 Dock 置前（Showing all windows）前将其冻结于屏外：
/// 1. 实测 macOS 27 三指上滑时，WindowManager 会先于 Dock.app 置前约 35～65ms 创建并置前全屏 Exposé 画布窗口（level 19，
///    尺寸铺满显示器），而快速三指上滑到 Dock.app 调用 Showing all windows 时 newSystemControlValue 可能已达 0.2～0.4。
/// 2. 后台 userInteractive 探针线程（常态 12ms / 活跃期 2ms；画布比系统 Dock 早 35～65ms 出现，12ms 仍赶得及）无基线直接识别 WindowManager 的全屏 Exposé 画布（level 14...25 且宽高
///    ≥ 600×400），无需可变基线（彻底杜绝 1.5s 基线刷新在 35～65ms 前置窗口内污染基线导致 0.35s 误解冻），在 Dock.app 尚未 orderedIn
///    前即通知预热守护子进程（DockSessionStopGuard）立即 SIGSTOP 冻结 Dock.app，使其全程保持 orderedIn = 0、y = -41。
/// 3. 待 WindowManager 全屏 Exposé 画布退场后延时 65ms（让 WindowManager 发完最终的 controlValue = 0.0）再 SIGCONT 唤醒 Dock.app；
///    配合会话 v6 的 autohide-time-modifier = 0，Dock.app 在内存中瞬间合并状态至屏外并 0 帧收起，连续快滑亦无缝重冻结。
/// 4. 三指下滑（当前 App 的所有窗口）的画布上屏太晚，系统 Dock 早就露出来了；所以听到竖滑开始就先冻结（DockSwipeHold）。
@MainActor
final class DockMissionControlMonitor {
    typealias Handler = @MainActor (_ active: Bool) -> Void

    private let onChanged: Handler
    /// 藏着的系统 Dock 窗口自己上了屏，要核对它是否露了出来。
    private let onStrayReveal: @MainActor (_ dockScreen: NSScreen?) -> Void
    private var started = false
    private var isRelocating = false
    private var suppressedUntil: TimeInterval = 0
    private var gestureMonitors: [Any] = []
    private var workspaceObserver: NSObjectProtocol?
    private var swipeListener: DockSwipeListener?
    private var activationCount = 0
    private(set) var isActive = false

    var summary: [String: Any] {
        let probe = MissionControlDockProbe.shared.diagnostics
        return [
            "active": isActive,
            "activations": activationCount,
            "dockWindowID": probe.windowID,
            "guardArmed": probe.guardArmed,
            "dockPaused": probe.dockPaused,
            "pauseCount": probe.pauseCount,
            "preShowPauseCount": probe.preShowPauseCount,
            "swipePauseCount": probe.swipePauseCount,
            "dockShown": probe.dockShown,
            "strayReveals": probe.strayRevealCount
        ]
    }

    /// 系统 Dock 的窗口此刻在不在屏上。
    var isDockShown: Bool { MissionControlDockProbe.shared.diagnostics.dockShown }

    init(onStrayReveal: @escaping @MainActor (_ dockScreen: NSScreen?) -> Void, onChanged: @escaping Handler) {
        self.onStrayReveal = onStrayReveal
        self.onChanged = onChanged
    }

    func start() {
        guard !started else { return }
        started = true
        installBurstMonitors()
        let listener = DockSwipeListener { MissionControlDockProbe.shared.receiveSwipe(direction: $0, phase: $1) }
        listener.start()
        swipeListener = listener
        let dockPID = Self.currentDockPID()
        let wmPID = Self.currentWindowManagerPID()
        MissionControlDockProbe.shared.start(
            initialDockPID: dockPID,
            initialWindowManagerPID: wmPID,
            pauseAllowed: !isRelocating,
            suppressedUntil: suppressedUntil,
            strayHandler: { [weak self] bounds in
                guard let self, self.started, !self.isRelocating else { return }
                self.onStrayReveal(bounds.flatMap(Self.screen(forQuartzWindowBounds:)))
            }
        ) { [weak self] active in
            self?.handleProbeState(active: active)
        }
    }

    func stop() {
        guard started else { return }
        started = false
        for monitor in gestureMonitors { NSEvent.removeMonitor(monitor) }
        gestureMonitors.removeAll()
        swipeListener?.stop()
        swipeListener = nil
        if let workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver)
            self.workspaceObserver = nil
        }
        MissionControlDockProbe.shared.stopSynchronously()
        if isActive {
            isActive = false
            onChanged(false)
        }
    }

    func setRelocatingNativeDock(_ relocating: Bool) {
        isRelocating = relocating
        if relocating {
            suppressInternalDockReveal(for: 2.2)
        }
        MissionControlDockProbe.shared.setPauseAllowed(!relocating)
        if relocating, isActive {
            isActive = false
            onChanged(false)
        }
    }

    /// 应用栏自身调整隐藏系统 Dock 尺寸或自动隐藏时，系统 Dock 会短暂脉冲 orderedIn；同步下发给探针线程避免误暂停。
    func suppressInternalDockReveal(for duration: TimeInterval = 0.95) {
        suppressedUntil = max(suppressedUntil, ProcessInfo.processInfo.systemUptime + duration)
        MissionControlDockProbe.shared.setSuppressedUntil(suppressedUntil)
    }

    func notifyDockProcessMayHaveChanged() {
        guard started else { return }
        MissionControlDockProbe.shared.updateProcessIDs(
            dockPID: Self.currentDockPID(),
            windowManagerPID: Self.currentWindowManagerPID()
        )
    }

    private func installBurstMonitors() {
        guard gestureMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.gesture, .beginGesture, .swipe, .keyDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            var isExplicitExposeHotkey = false
            if event.type == .keyDown {
                // F3(160/99)、Ctrl+Up(126)、Ctrl+Down(125) 等显式调度中心/Exposé 快捷键。
                let code = event.keyCode
                let ctrl = event.modifierFlags.contains(.control)
                guard code == 160 || code == 99 || (ctrl && (code == 126 || code == 125)) else { return }
                isExplicitExposeHotkey = true
            }
            if isExplicitExposeHotkey {
                Task { @MainActor [weak self] in
                    self?.clearSuppressionForExplicitExposeTrigger()
                }
            }
            MissionControlDockProbe.shared.triggerHighFrequencyBurst()
        }) {
            gestureMonitors.append(global)
        }
        if workspaceObserver == nil {
            workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      app.bundleIdentifier == "com.apple.WindowManager" || app.bundleIdentifier == "com.apple.dock" else { return }
                Task { @MainActor [weak self] in
                    self?.notifyDockProcessMayHaveChanged()
                }
            }
        }
    }

    private func clearSuppressionForExplicitExposeTrigger() {
        guard !isRelocating else { return }
        suppressedUntil = 0
        MissionControlDockProbe.shared.setSuppressedUntil(0)
    }

    private func handleProbeState(active: Bool) {
        guard started else { return }
        let nextActive = active && !isRelocating
        guard nextActive != isActive else { return }
        isActive = nextActive
        if nextActive { activationCount += 1 }
        onChanged(nextActive)
    }

    private static func currentDockPID() -> pid_t {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier ?? 0
    }

    private static func currentWindowManagerPID() -> pid_t {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").first?.processIdentifier ?? 0
    }

    private static func screen(forQuartzWindowBounds cg: CGRect) -> NSScreen? {
        guard cg.width > 1, cg.height > 1 else { return nil }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NativeDockGeometry.screen(containing: CGPoint(x: cg.midX, y: primaryHeight - cg.midY))
    }
}

private final class MissionControlDockProbe: @unchecked Sendable {
    static let shared = MissionControlDockProbe()

    struct Diagnostics: Sendable {
        var windowID: UInt32
        var guardArmed: Bool
        var dockPaused: Bool
        var pauseCount: Int
        var preShowPauseCount: Int
        var swipePauseCount = 0
        var dockShown = false
        var strayRevealCount = 0
    }

    private typealias MainConnFn = @convention(c) () -> Int32
    private typealias GetCountFn = @convention(c) (Int32, Int32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetListFn = @convention(c) (Int32, Int32, Int32, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetLevelFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetOwnerFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetPIDFn = @convention(c) (Int32, UnsafeMutablePointer<pid_t>) -> Int32
    private typealias GetBoundsFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32
    private typealias IsOrderedInFn = @convention(c) (Int32, UInt32, UnsafeMutablePointer<UInt8>) -> Int32

    private enum WMWindowKind {
        case otherProcess
        /// 窗口服务没给出归属的窗口（系统自己的几块，常年在屏）。
        case unowned(firstSeen: TimeInterval)
        case wmPermanentBackdrop
        case wmDynamic(firstSeen: TimeInterval)
    }

    private let queue = DispatchQueue(label: "io.daliang.dockfolders.mission-control-probe", qos: .userInteractive)
    private let connection: Int32
    private let getCount: GetCountFn?
    private let getList: GetListFn?
    private let getOnScreenCount: GetCountFn?
    private let getOnScreenList: GetListFn?
    private let getLevel: GetLevelFn?
    private let getOwner: GetOwnerFn?
    private let getPID: GetPIDFn?
    private let getBounds: GetBoundsFn?
    private let orderedIn: IsOrderedInFn?

    private var timer: DispatchSourceTimer?
    private let stateLock = NSLock()
    private var cachedDiagnostics = Diagnostics(windowID: 0, guardArmed: false, dockPaused: false, pauseCount: 0, preShowPauseCount: 0)
    var diagnostics: Diagnostics { stateLock.withLock { cachedDiagnostics } }

    private var running = false
    private var pauseAllowed = true
    private var suppressedUntil: TimeInterval = 0
    private var dockPID: pid_t = 0
    private var windowManagerPID: pid_t = 0
    private var dockWindowID: UInt32 = 0

    // WindowServer 的 CGWindowID 单调递增且归属进程终生不变；常态桌面用单次 SLSGetOnScreenWindowList（仅 ~25 个在屏 wid）
    // 同时得知 Dock 是否在屏与是否存在新建 WindowManager 高层画布：已知非 WM 窗口和存活满 1s 的 level<=0 桌面底板窗口零额外 RPC，
    // 新建 WM 窗口在首秒内每拍实时读取层级，既防止漏检创建瞬间 level=0→19 的画布，又把空闲期每拍 IPC 从 16 次降为 1 次。
    private var widClassification: [UInt32: WMWindowKind] = [:]
    private var connPIDCache: [Int32: pid_t] = [:]
    private var onScreenScratch = [UInt32](repeating: 0, count: 256)
    private var lastOwnerVerifyAt: TimeInterval = 0

    private var sessionGuard: DockSessionStopGuard?
    private var lastArmAttempt: TimeInterval = 0
    private var pauseCount = 0
    private var preShowPauseCount = 0
    private var swipePauseCount = 0
    private var isPausedForExpose = false
    private var swipeHold = DockSwipeHold()
    /// 画布出来过、还没退场；只凭手势先冻结时，应用栏不当作进了调度中心。
    private var hasSeenCanvas = false
    private var wmExposeEndedAt: TimeInterval?
    private var postResumeDockDrainUntil: TimeInterval = 0
    private var wasDockOrderedIn = false
    private var lastReportedActive: Bool?
    private var lastResolveAttempt: TimeInterval = 0
    private var burstUntil: TimeInterval = 0
    private var isFastCadence = false
    private var strayReveal = StrayDockReveal()
    private var strayRevealCount = 0
    private var strayHandler: (@MainActor (_ bounds: CGRect?) -> Void)?
    private var handler: (@MainActor (_ active: Bool) -> Void)?

    private init() {
        guard let h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW | RTLD_LOCAL),
              let mainConnSym = dlsym(h, "SLSMainConnectionID"),
              let countSym = dlsym(h, "SLSGetWindowCount"),
              let listSym = dlsym(h, "SLSGetWindowList"),
              let levelSym = dlsym(h, "SLSGetWindowLevel"),
              let ownerSym = dlsym(h, "SLSGetWindowOwner"),
              let pidSym = dlsym(h, "SLSConnectionGetPID"),
              let ordSym = dlsym(h, "SLSWindowIsOrderedIn") else {
            connection = 0; getCount = nil; getList = nil; getOnScreenCount = nil; getOnScreenList = nil
            getLevel = nil; getOwner = nil; getPID = nil; getBounds = nil; orderedIn = nil
            return
        }
        connection = unsafeBitCast(mainConnSym, to: MainConnFn.self)()
        getCount = unsafeBitCast(countSym, to: GetCountFn.self)
        getList = unsafeBitCast(listSym, to: GetListFn.self)
        getOnScreenCount = dlsym(h, "SLSGetOnScreenWindowCount").map { unsafeBitCast($0, to: GetCountFn.self) }
        getOnScreenList = dlsym(h, "SLSGetOnScreenWindowList").map { unsafeBitCast($0, to: GetListFn.self) }
        getLevel = unsafeBitCast(levelSym, to: GetLevelFn.self)
        getOwner = unsafeBitCast(ownerSym, to: GetOwnerFn.self)
        getPID = unsafeBitCast(pidSym, to: GetPIDFn.self)
        getBounds = dlsym(h, "SLSGetWindowBounds").map { unsafeBitCast($0, to: GetBoundsFn.self) }
        orderedIn = unsafeBitCast(ordSym, to: IsOrderedInFn.self)
    }

    func start(initialDockPID: pid_t,
               initialWindowManagerPID: pid_t,
               pauseAllowed: Bool,
               suppressedUntil: TimeInterval,
               strayHandler: @escaping @MainActor (_ bounds: CGRect?) -> Void,
               handler: @escaping @MainActor (_ active: Bool) -> Void) {
        queue.async {
            self.dockPID = initialDockPID
            self.windowManagerPID = initialWindowManagerPID
            self.pauseAllowed = pauseAllowed
            self.suppressedUntil = suppressedUntil
            self.dockWindowID = 0
            self.widClassification.removeAll(keepingCapacity: true)
            self.connPIDCache.removeAll(keepingCapacity: true)
            self.lastOwnerVerifyAt = 0
            self.isPausedForExpose = false
            self.swipeHold = DockSwipeHold()
            self.hasSeenCanvas = false
            self.wmExposeEndedAt = nil
            self.postResumeDockDrainUntil = 0
            self.wasDockOrderedIn = false
            self.lastReportedActive = nil
            self.lastResolveAttempt = 0
            self.lastArmAttempt = 0
            self.strayReveal = StrayDockReveal()
            self.strayHandler = strayHandler
            self.handler = handler
            self.running = true
            let now = ProcessInfo.processInfo.systemUptime
            self.ensureSessionGuardIfNeeded(now: now)
            self.scheduleTimer(fast: false)
            self.pollOnce()
        }
    }

    func stopSynchronously() {
        queue.sync {
            self.running = false
            self.handler = nil
            self.strayHandler = nil
            self.timer?.cancel()
            self.timer = nil
            self.sessionGuard?.shutdownAndWaitForResume(timeout: 0.12)
            self.sessionGuard = nil
            self.dockWindowID = 0
            self.isPausedForExpose = false
            self.wmExposeEndedAt = nil
            self.postResumeDockDrainUntil = 0
            self.wasDockOrderedIn = false
            self.lastReportedActive = nil
            self.isFastCadence = false
            self.syncDiagnostics()
        }
    }

    func setPauseAllowed(_ allowed: Bool) {
        queue.sync {
            self.pauseAllowed = allowed
            let now = ProcessInfo.processInfo.systemUptime
            if !allowed {
                self.resumeFromExpose(now: now)
            } else if self.running {
                self.ensureSessionGuardIfNeeded(now: now)
            }
            self.syncDiagnostics()
        }
    }

    func setSuppressedUntil(_ deadline: TimeInterval) {
        queue.async {
            self.suppressedUntil = deadline
        }
    }

    func updateProcessIDs(dockPID: pid_t, windowManagerPID: pid_t) {
        queue.async {
            guard self.running else { return }
            if windowManagerPID > 1, windowManagerPID != self.windowManagerPID {
                self.windowManagerPID = windowManagerPID
                self.widClassification.removeAll(keepingCapacity: true)
                self.connPIDCache.removeAll(keepingCapacity: true)
            }
            if dockPID != self.dockPID {
                self.resumeFromExpose(now: ProcessInfo.processInfo.systemUptime)
                self.sessionGuard?.shutdownAndWaitForResume(timeout: 0.08)
                self.sessionGuard = nil
                self.dockPID = dockPID
                self.dockWindowID = 0
                self.lastOwnerVerifyAt = 0
                self.wasDockOrderedIn = false
                self.postResumeDockDrainUntil = 0
                self.lastResolveAttempt = 0
                self.lastArmAttempt = 0
                self.ensureSessionGuardIfNeeded(now: ProcessInfo.processInfo.systemUptime)
            }
            self.pollOnce()
        }
    }

    func receiveSwipe(direction: Int64, phase: Int64) {
        queue.async {
            guard self.running else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let wasHolding = self.swipeHold.isHolding(now: now)
            self.swipeHold.receive(direction: direction, phase: phase, now: now)
            if !wasHolding, self.swipeHold.isHolding(now: now) { self.pollOnce() }
        }
    }

    func triggerHighFrequencyBurst() {
        queue.async {
            guard self.running else { return }
            self.burstUntil = ProcessInfo.processInfo.systemUptime + 0.80
            if !self.isFastCadence { self.scheduleTimer(fast: true) }
            self.pollOnce()
        }
    }

    private func scheduleTimer(fast: Bool) {
        timer?.cancel()
        isFastCadence = fast
        let source = DispatchSource.makeTimerSource(queue: queue)
        let interval: DispatchTimeInterval = fast ? .milliseconds(2) : .milliseconds(12)
        let leeway: DispatchTimeInterval = fast ? .microseconds(400) : .milliseconds(2)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        source.setEventHandler { [weak self] in self?.pollOnce() }
        timer = source
        source.resume()
    }

    private func ensureSessionGuardIfNeeded(now: TimeInterval) {
        guard running, pauseAllowed, dockPID > 1 else { return }
        if let existing = sessionGuard {
            if existing.targetPID == dockPID, existing.isAlive { return }
            existing.shutdownAndWaitForResume(timeout: 0.05)
            sessionGuard = nil
        }
        guard now - lastArmAttempt >= 0.8 else { return }
        lastArmAttempt = now
        sessionGuard = try? DockSessionStopGuard.arm(processID: dockPID)
        syncDiagnostics()
    }

    private func resumeFromExpose(now: TimeInterval) {
        if isPausedForExpose || sessionGuard?.isPaused == true {
            sessionGuard?.resume()
            // 唤醒后 Dock.app 会在 ~10ms 内排空积压的 XPC 消息（Showing -> autoHideOn=1 -> Hiding），期间忽略纯 orderedIn 上升沿，
            // 但 WindowManager 的全屏 Exposé 画布检测全程保持就绪，随时支持 0 间隔连续三指上滑。
            postResumeDockDrainUntil = max(postResumeDockDrainUntil, now + 0.35)
        }
        isPausedForExpose = false
        hasSeenCanvas = false
        wmExposeEndedAt = nil
    }

    private func syncDiagnostics() {
        let diag = Diagnostics(
            windowID: dockWindowID,
            guardArmed: sessionGuard?.isAlive == true,
            dockPaused: sessionGuard?.isPaused == true,
            pauseCount: pauseCount,
            preShowPauseCount: preShowPauseCount,
            swipePauseCount: swipePauseCount,
            dockShown: wasDockOrderedIn,
            strayRevealCount: strayRevealCount
        )
        stateLock.withLock { cachedDiagnostics = diag }
    }

    private func pollOnce() {
        autoreleasepool {
            pollOnceBody()
        }
    }

    private func pollOnceBody() {
        guard running, connection != 0, let orderedIn else { return }
        let now = ProcessInfo.processInfo.systemUptime
        ensureSessionGuardIfNeeded(now: now)

        if dockWindowID != 0, !isPausedForExpose, now - lastOwnerVerifyAt >= 2.0, let getOwner {
            lastOwnerVerifyAt = now
            var ownerConn: Int32 = 0
            if getOwner(connection, dockWindowID, &ownerConn) != 0 || ownerConn == 0 {
                dockWindowID = 0
                wasDockOrderedIn = false
            }
        }
        if dockWindowID == 0 {
            guard now - lastResolveAttempt >= 0.4 else { return }
            lastResolveAttempt = now
            dockWindowID = resolveDockWindowID()
            lastOwnerVerifyAt = now
            syncDiagnostics()
            guard dockWindowID != 0 else { return }
        }

        let snapshot = queryOnScreenState(now: now, orderedIn: orderedIn)
        guard snapshot.valid else {
            if isPausedForExpose { resumeFromExpose(now: now) }
            dockWindowID = 0
            wasDockOrderedIn = false
            syncDiagnostics()
            return
        }
        let isShown = snapshot.dockOrderedIn
        if wasDockOrderedIn != isShown {
            wasDockOrderedIn = isShown
            syncDiagnostics()
        }

        let wmExposeActive = snapshot.wmExposeActive
        let isSwiping = swipeHold.isHolding(now: now)
        // 只认调度中心的画布和三指竖滑。画布多半比系统 Dock 先出现，偶尔晚约 10 毫秒，那时系统 Dock 还没开始滑（12-24 实测）；
        // 下滑的画布晚得多，靠手势先冻结。系统 Dock 一上屏就冻结，会把自己露出来的它定在屏上 0.35 秒。
        if !isPausedForExpose, pauseAllowed, wmExposeActive || isSwiping {
            if sessionGuard?.pause(now: now) == true {
                isPausedForExpose = true
                wmExposeEndedAt = nil
                pauseCount += 1
                if !isShown { preShowPauseCount += 1 }
                if !wmExposeActive { swipePauseCount += 1 }
                syncDiagnostics()
            }
        }
        if isPausedForExpose, wmExposeActive { hasSeenCanvas = true }

        if isPausedForExpose {
            sessionGuard?.keepAliveIfNeeded(now: now)
            if wmExposeActive {
                wmExposeEndedAt = nil
            } else {
                let ended = wmExposeEndedAt ?? now
                wmExposeEndedAt = ended
                // 等 WindowManager 退场收尾消息（controlValue = 0.0）完全投递后再唤醒 Dock.app，使其直接在屏外完成排空。
                if now - ended >= 0.065 {
                    hasSeenCanvas = false
                    if !isSwiping {
                        resumeFromExpose(now: now)
                        syncDiagnostics()
                    }
                }
            }
        }

        let isExpected = isPausedForExpose || wmExposeActive || isSwiping || !pauseAllowed || now < suppressedUntil || now < postResumeDockDrainUntil
        if strayReveal.update(now: now, isShown: isShown, isExpected: isExpected), let strayHandler {
            strayRevealCount += 1
            syncDiagnostics()
            let bounds = dockWindowBounds()
            DispatchQueue.main.async { strayHandler(bounds) }
        }

        let effectiveActive = wmExposeActive || (isPausedForExpose && hasSeenCanvas)
        let needsFast = isPausedForExpose || wmExposeActive || isShown || now < burstUntil
        if needsFast != isFastCadence {
            scheduleTimer(fast: needsFast)
        }

        guard effectiveActive != lastReportedActive else { return }
        lastReportedActive = effectiveActive

        guard let callback = handler else { return }
        DispatchQueue.main.async { callback(effectiveActive) }
    }

    /// 单次在屏列表同时读取 Dock 是否 orderedIn 与 WindowManager 是否已置前全屏 Exposé 画布（level 14...25）。
    /// 常态桌面每拍仅 1 次 SLSGetOnScreenWindowList RPC，空闲 CPU < 0.3%。
    private func queryOnScreenState(now: TimeInterval, orderedIn: IsOrderedInFn) -> (valid: Bool, dockOrderedIn: Bool, wmExposeActive: Bool) {
        if let getOnScreenList {
            var count: Int32 = 0
            var rc = getOnScreenList(connection, 0, Int32(onScreenScratch.count), &onScreenScratch, &count)
            if rc == 0, Int(count) >= onScreenScratch.count, let getOnScreenCount {
                var total: Int32 = 0
                if getOnScreenCount(connection, 0, &total) == 0, total >= Int32(onScreenScratch.count) {
                    onScreenScratch = [UInt32](repeating: 0, count: Int(total + 64))
                    rc = getOnScreenList(connection, 0, Int32(onScreenScratch.count), &onScreenScratch, &count)
                }
            }
            if rc == 0, count >= 0 {
                var dockShown = false
                var wmExpose = false
                if widClassification.count > 4096 {
                    widClassification = widClassification.filter {
                        switch $0.value {
                        case .otherProcess, .unowned: false
                        case .wmPermanentBackdrop, .wmDynamic: true
                        }
                    }
                }
                let limit = min(Int(count), onScreenScratch.count)
                for i in 0..<limit {
                    let wid = onScreenScratch[i]
                    guard wid != 0 else { continue }
                    if wid == dockWindowID { dockShown = true }
                    if !wmExpose, windowManagerPID > 1, isWMExposeWindow(wid: wid, alreadyConfirmedOnScreen: true, now: now, orderedIn: orderedIn) {
                        wmExpose = true
                    }
                }
                return (true, dockShown, wmExpose)
            }
        }

        // 降级兜底：若当前系统未导出 SLSGetOnScreenWindowList，则回退到全量列表。
        var flag: UInt8 = 0
        guard orderedIn(connection, dockWindowID, &flag) == 0 else { return (false, false, false) }
        return (true, flag != 0, fallbackHasActiveWMExposeCanvas(now: now, orderedIn: orderedIn))
    }

    private func isWMExposeWindow(wid: UInt32, alreadyConfirmedOnScreen: Bool, now: TimeInterval, orderedIn: IsOrderedInFn) -> Bool {
        guard let getLevel, let getOwner, let getPID else { return false }
        let firstSeen: TimeInterval
        switch widClassification[wid] {
        case .otherProcess, .wmPermanentBackdrop:
            return false
        case .wmDynamic(let seenAt):
            firstSeen = seenAt
        case nil, .unowned:
            var ownerConn: Int32 = 0
            guard getOwner(connection, wid, &ownerConn) == 0 else { return false }
            guard ownerConn != 0 else {
                // 首秒内每拍照查，满 1 秒仍无归属才当成别的进程，免得每拍为它们各多问一次窗口服务。
                if case .unowned(let seenAt) = widClassification[wid] {
                    if now - seenAt >= 1.0 { widClassification[wid] = .otherProcess }
                } else {
                    widClassification[wid] = .unowned(firstSeen: now)
                }
                return false
            }
            let pid: pid_t
            if let cachedPID = connPIDCache[ownerConn] {
                pid = cachedPID
            } else {
                var resolved: pid_t = 0
                _ = getPID(ownerConn, &resolved)
                connPIDCache[ownerConn] = resolved
                pid = resolved
            }
            guard pid == windowManagerPID else {
                widClassification[wid] = .otherProcess
                return false
            }
            firstSeen = now
            widClassification[wid] = .wmDynamic(firstSeen: now)
        }

        if !alreadyConfirmedOnScreen {
            var ord: UInt8 = 0
            guard orderedIn(connection, wid, &ord) == 0, ord != 0 else { return false }
        }
        var lvl: Int32 = 0
        guard getLevel(connection, wid, &lvl) == 0 else { return false }
        if lvl <= 0 {
            // 常驻桌面背景/普通层窗口（如 wid 19..26）存活超过 1 秒仍为 level <= 0 后固化为永久底板，后续零 RPC 跳过。
            if now - firstSeen >= 1.0 {
                widClassification[wid] = .wmPermanentBackdrop
            }
            return false
        }
        guard lvl >= 14, lvl <= 25 else { return false }
        if let getBounds {
            var rect = CGRect.zero
            guard getBounds(connection, wid, &rect) == 0,
                  rect.width >= 600, rect.height >= 80 else { return false }
        }
        return true
    }

    private func fallbackHasActiveWMExposeCanvas(now: TimeInterval, orderedIn: IsOrderedInFn) -> Bool {
        guard windowManagerPID > 1, let getCount, let getList else { return false }
        var total: Int32 = 0
        guard getCount(connection, 0, &total) == 0, total > 0 else { return false }
        var wids = [UInt32](repeating: 0, count: Int(total + 32))
        var count: Int32 = 0
        guard getList(connection, 0, Int32(wids.count), &wids, &count) == 0, count > 0 else { return false }
        for wid in wids.prefix(Int(count)) where wid != 0 {
            if isWMExposeWindow(wid: wid, alreadyConfirmedOnScreen: false, now: now, orderedIn: orderedIn) {
                return true
            }
        }
        return false
    }

    private func dockWindowBounds() -> CGRect? {
        var rect = CGRect.zero
        guard let getBounds, getBounds(connection, dockWindowID, &rect) == 0 else { return nil }
        return rect
    }

    private func resolveDockWindowID() -> UInt32 {
        guard connection != 0, dockPID > 1,
              let getCount, let getList, let getLevel, let getOwner, let getPID else { return 0 }
        let dockLevel = Int32(CGWindowLevelForKey(.dockWindow))
        var total: Int32 = 0
        guard getCount(connection, 0, &total) == 0, total > 0 else { return 0 }
        var wids = [UInt32](repeating: 0, count: Int(total + 32))
        var count: Int32 = 0
        guard getList(connection, 0, Int32(wids.count), &wids, &count) == 0, count > 0 else { return 0 }
        for wid in wids.prefix(Int(count)) where wid != 0 {
            var level: Int32 = 0
            guard getLevel(connection, wid, &level) == 0, level == dockLevel else { continue }
            var ownerConn: Int32 = 0
            var pid: pid_t = 0
            if getOwner(connection, wid, &ownerConn) == 0, getPID(ownerConn, &pid) == 0, pid == dockPID {
                return wid
            }
        }
        return 0
    }
}
