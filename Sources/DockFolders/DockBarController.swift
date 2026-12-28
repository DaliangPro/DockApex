import AppKit
import QuartzCore

struct DockBarAppearance: Equatable, Sendable {
    var iconSize: CGFloat = 37
    var maxIconSize: CGFloat = 62
    var magnification = true
    var showRunningIndicators = true
    var animateLaunching = true
    var hideDelay: TimeInterval = 0.55
    static let nativeDefaults = DockBarAppearance()
}

/// 窗口显隐、交互保持和屏幕迁移共用状态，普通点击不激活本应用。
@MainActor
final class DockBarController: NSObject {
    var onGeometryChanged: (() -> Void)?
    /// 应用栏是否正在屏幕上（含自动隐藏/全屏时的唤出过程）。
    var onPresentationChanged: ((Bool) -> Void)?
    /// 自制菜单打开/关闭；用于暂停标签遮盖，避免把系统菜单截进遮盖画面。
    private(set) var isPresented = false
    private(set) var isHovering = false
    private let onOpen: (String, CGPoint) -> Void
    private let onMerge: (String, String) -> Void
    private let onReorder: (String, Int) -> Void
    private let onExternalDrop: (DockExternalDrop) -> Void
    private let onContext: (String) -> NSMenu
    private let onRemove: (String) -> Void
    private let onFocus: (Bool) -> Void
    /// 拖分隔线调大小：开始时收起面板，松手时把新尺寸交出去保存。
    var onResizeBegan: (() -> Void)?
    var onResizeEnded: ((CGFloat) -> Void)?
    /// 正在拖分隔线时的图标尺寸。只改画面，占位、保存和别的屏等松手再更新：占位每变一次，输入法和分屏工具都会跟着重启。
    private var resizingIconSize: CGFloat?
    private var showsResizeCursor = false
    private var panel: DockMotionPanel?
    private var surface: DockMotionSurface?
    private static let normalPanelLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 2)
    private var hintPanel: NSPanel?
    private var hintLabel: NSTextField?
    private var hintBubble: HintBubbleView?
    private var hintStrip = CGRect.zero
    private var suppressesHint = false
    private var items: [DockDisplayItem] = []
    private var position = DockPosition.bottom
    private var appearance = DockBarAppearance.nativeDefaults
    private var autoHide = false
    private var configuredAutoHide = false
    private var fullscreenDisplays = Set<UInt32>()
    private var enabled = false
    private var screen: NSScreen?
    private var pinnedDisplayUUID: String?
    private var targetFrame = CGRect.zero
    private var presentedFrame = CGRect.zero
    private var exposure: CGFloat = 0
    private var wantsVisible = false
    /// 系统 Dock 必须露出来的那一两秒里应用栏整条让开，免得两条叠在一起。占位和交互状态不变。
    private(set) var isSuspended = false
    /// 平时的窗口只属于桌面，不进全屏页面：滑到全屏时应用栏留在桌面上，不用跟过去再收起，也就不会闪；滑回来时它本来就在。
    /// 系统只在窗口第一次上屏时决定它进不进全屏，之后改不了（12-22 实测），所以在全屏里唤出时换到另一个窗口。
    private var desktopPanel: DockMotionPanel?
    private var fullscreenPanel: DockMotionPanel?
    private var container: NSView?
    /// 右键菜单从玻璃里长出时，窗口向上多留的高度；只在开合时各改一次窗口，不逐帧改。
    private var menuHeadroom: CGFloat = 0
    /// 所在屏正显示全屏页面，应用栏完整地留在桌面上，当前看不到。
    private var parked = false
    private var isOnFullscreenSpace: Bool { screen.map { fullscreenDisplays.contains(screenID($0)) } == true }
    private var hideDeadline: TimeInterval?
    private var holds = Set<String>()
    private var pointerCapture = false
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var pollTimer: Timer?
    private var frameDisplayLink: CADisplayLink?
    private var frameDisplayID: UInt32?
    private var screenObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var lastFrameTime: TimeInterval = 0
    private var pendingScreen: (id: UInt32, since: TimeInterval)?
    private var pendingShow: (items: [DockDisplayItem], position: DockPosition, autoHide: Bool, appearance: DockBarAppearance)?
    private var showGeneration = 0
    private var lastPointer: CGPoint?
    private var eventPointer: (point: CGPoint, hardware: CGPoint, timestamp: TimeInterval)?
    private var previousReservedArea: DockReservedArea?
    private struct HintMeasurementKey: Equatable {
        let text: String
        let font: NSFont?
        let appearance: NSAppearance.Name
        let displayID: UInt32?
        let screenFrame: CGRect?
        let safeFrame: CGRect
        let backingScale: CGFloat?
    }
    private var hintMeasurement: (key: HintMeasurementKey, size: CGSize)?
    private var lastHint: (text: String, frame: CGRect)?
    private var frameCadence = DockFrameCadence()
    private var frameStartedAt: TimeInterval?
    private var lastFramePointer: CGPoint?
    private var lastPointerMotion: TimeInterval = 0
    private var busyObserver: CFRunLoopObserver?
    private var sweep: (started: TimeInterval, duration: TimeInterval, from: CGPoint, to: CGPoint)?

    init(onOpen: @escaping (String, CGPoint) -> Void,
         onMerge: @escaping (String, String) -> Void,
         onReorder: @escaping (String, Int) -> Void,
         onExternalDrop: @escaping (DockExternalDrop) -> Void,
         onContext: @escaping (String) -> NSMenu,
         onRemove: @escaping (String) -> Void = { _ in },
         onFocus: @escaping (Bool) -> Void = { _ in }) {
        self.onOpen = onOpen
        self.onMerge = onMerge
        self.onReorder = onReorder
        self.onExternalDrop = onExternalDrop
        self.onContext = onContext
        self.onRemove = onRemove
        self.onFocus = onFocus
        super.init()
    }

    func show(items: [DockDisplayItem], position: DockPosition, autoHide: Bool,
              appearance: DockBarAppearance = .nativeDefaults) {
        if surface?.isDragging == true {
            pendingShow = (items, position, autoHide, appearance)
            surface?.updateRuntime(items)
            return
        }
        showGeneration += 1
        pendingShow = nil
        let initial = !enabled
        let moved = self.position != position
        let previousAutoHide = self.autoHide
        self.items = items
        self.position = position
        self.configuredAutoHide = autoHide
        self.appearance = appearance
        enabled = true
        if panel == nil { makePanel() }
        ensureHintPanel()
        chooseValidScreen()
        self.autoHide = configuredAutoHide || isOnFullscreenSpace
        let hidingChanged = previousAutoHide != self.autoHide
        updateGeometry(snap: initial || moved)
        surface?.update(items: items, position: position, metrics: fittedMetrics(), appearance: appearance)
        installObservers()
        if parked, configuredAutoHide || !isOnFullscreenSpace { unpark(sliding: configuredAutoHide) }
        if isOnFullscreenSpace, !configuredAutoHide, parked || initial || moved || hidingChanged { park() }
        else if initial || moved || hidingChanged || !self.autoHide { reveal("show:\(initial ? "i" : "")\(moved ? "m" : "")\(hidingChanged ? "h" : "")\(!self.autoHide ? "a" : "")") }
        if self.autoHide, holds.isEmpty { hideDeadline = hideDeadline ?? now + (initial ? 1.2 : appearance.hideDelay) }
        startFrames()
    }

    /// 只换图片或名称（小组件内容更新）：不重排、不改窗口，拖动中也直接换。
    func updateRuntime(_ updates: [DockDisplayItem]) {
        let map = Dictionary(updates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        items = items.map { map[$0.id] ?? $0 }
        if let pending = pendingShow { pendingShow = (pending.items.map { map[$0.id] ?? $0 }, pending.position, pending.autoHide, pending.appearance) }
        surface?.updateRuntime(updates)
    }

    /// 使用当前呈现矩形；面板、菜单和 VoiceOver 与用户看到的位置一致。
    func anchorRect(for id: String) -> CGRect? { surface?.screenRect(for: id) }
    func previewAnchor(for id: String) -> WindowPreviewController.Anchor? { surface?.previewAnchor(for: id) }
    func growthSite(for id: String) -> DockGrowthSite? { surface.map { DockGrowthSite(surface: $0, id: id) } }
    /// 未放大时的位置（静止布局），不随指针悬停变化。
    func restingRect(for id: String) -> CGRect? { surface?.restingScreenRect(for: id) }
    func retainGroupAnchor(_ id: String) { surface?.retainGroupAnchor(id) }
    /// 拖着文件靠近时弹投放区用：应用栏完整露着、没有展开别的内容时才给。
    func dropZoneSpot(for id: String, at point: CGPoint) -> DockDropZoneSpot? {
        guard enabled, !parked, !isSuspended, exposure > 0.99, position == .bottom else { return nil }
        return surface?.dropZoneSpot(for: id, at: point)
    }
    /// 从这个图标上长出提示：全屏页面上不弹；应用栏平时藏着的，先等它滑出来。
    func noticeSpot(for id: String) -> DockNoticeSpot {
        guard enabled, !isSuspended, !isOnFullscreenSpace, !holds.contains("mission-control"), let surface, let screen,
              surface.hasItem(id), !surface.isBusyForNotice else { return .blocked }
        guard !parked, exposure > 0.99, !surface.isClosingGrowth else { return .wait }
        guard let anchor = surface.screenRect(for: id) else { return .blocked }
        return .ready(anchor: anchor, site: DockGrowthSite(surface: surface, id: id), position: position, visible: screen.visibleFrame)
    }
    func containsScreenPoint(_ point: CGPoint) -> Bool { !parked && surface?.containsScreenPoint(point) == true }
    func anticipateMinimization() {
        guard enabled, !parked else { return }
        if autoHide { reveal("anticipate-minimize"); hideDeadline = max(hideDeadline ?? 0, now + 1.0) }
        surface?.anticipateMinimization()
        startFrames()
    }

    func setMissionControlActive(_ active: Bool) {
        guard enabled else { return }
        setInteractionHold("mission-control", active: active)
        if active, !isSuspended {
            if exposure < 1 || parked {
                parked = false
                usePanel(fullscreen: isOnFullscreenSpace)
                exposure = 1
                wantsVisible = true
                applyWindowFrame()
                if !isPresented { isPresented = true; onPresentationChanged?(true) }
            }
            if let panel, !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    /// 仅诊断用：当前图标在屏幕上的位置，便于验收脚本定位点击与拖动目标。
    var itemFramesForDiagnostics: [[String: Any]] {
        items.compactMap { item in
            guard let rect = anchorRect(for: item.id) else { return nil }
            // 不写名称：最小化窗口的名称就是窗口标题，属于用户内容。
            return ["id": item.id, "isGroup": item.isGroup, "frame": NSStringFromRect(rect)]
        }
    }

    /// 当前指针下的条目 ID（app: / group: / system:window:）。
    var hoveredItemID: String? { surface?.interactionSummary["hot"] as? String }

    var displayUUID: String? { screen.map { DockDisplayDescriptor.uuid(for: $0) } }
    var displayFrame: CGRect? { screen?.frame }
    var isDragging: Bool { surface?.isDragging == true }
    var frameTimingSummary: [String: Any] {
        ["measurement": "最近最多 240 次活跃显示回调；排除空闲暂停间隔。主线程 cadence，不是屏幕合成 FPS。",
         "sampleCount": frameCadence.sampleCount, "intervalCount": frameCadence.intervalCount,
         "intervalP95Ms": frameCadence.intervalP95 * 1_000,
         "intervalMaxMs": frameCadence.maximumInterval * 1_000,
         "intervalsOverOneAndHalfFrames": frameCadence.delayedIntervalCount,
         "callbackWorkP95Ms": frameCadence.workP95 * 1_000,
         "callbackWorkMaxMs": frameCadence.maximumWork * 1_000,
         "frameBusyP95Ms": frameCadence.busyP95 * 1_000,
         "frameBusyMaxMs": frameCadence.maximumBusy * 1_000,
         "interaction": surface?.interactionSummary ?? [:], "reveals": revealLog,
         "pointer": ["current": NSStringFromPoint(currentPointer), "hardware": NSStringFromPoint(NSEvent.mouseLocation),
                     "event": eventPointer.map { NSStringFromPoint($0.point) + " hw " + NSStringFromPoint($0.hardware) } ?? "",
                     "inside": surface?.containsScreenPoint(currentPointer) == true, "frames": frameDisplayLink.map { !$0.isPaused } ?? false,
                     "panel": panel.map { NSStringFromRect($0.frame) } ?? "", "ignores": panel?.ignoresMouseEvents == true]]
    }
    var reservedArea: DockReservedArea? { autoHide ? nil : restingArea }
    /// 平时的占位：全屏时的临时隐藏不算，只有用户自己开了自动隐藏才没有。
    var restingArea: DockReservedArea? {
        guard enabled, !configuredAutoHide, let screen, let displayUUID else { return nil }
        let frame = screen.frame
        let thickness = DockMotionLayout.restingThickness(metrics: fittedMetrics(live: false))
        let reserved: CGRect
        switch position {
        case .bottom: reserved = CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: thickness)
        case .left: reserved = CGRect(x: frame.minX, y: frame.minY, width: thickness, height: frame.height)
        case .right: reserved = CGRect(x: frame.maxX - thickness, y: frame.minY, width: thickness, height: frame.height)
        }
        return DockReservedArea(displayUUID: displayUUID, screenFrame: frame, reservedFrame: reserved, position: position)
    }

    /// nil 使用原生风格的屏幕边缘停留迁移；指定 UUID 的控制器始终留在该屏。
    func setDisplay(uuid: String?) {
        let previous = displayUUID
        pinnedDisplayUUID = uuid
        chooseValidScreen()
        guard enabled, previous != displayUUID else { return }
        updateGeometry(snap: true)
        applyFullscreenPolicy()
        surface?.update(items: items, position: position, metrics: fittedMetrics(), appearance: appearance)
        startFrames()
    }

    func setFullscreenDisplays(_ displays: Set<UInt32>) {
        fullscreenDisplays = displays
        applyFullscreenPolicy()
    }

    private func applyFullscreenPolicy() {
        let fullscreen = isOnFullscreenSpace
        if !fullscreen { usePanel(fullscreen: false) }
        let next = configuredAutoHide || fullscreen
        guard next != autoHide else { return }
        autoHide = next
        if next { park() }
        else { unpark(sliding: false); reveal("fullscreen-off") }
        notifyGeometryChanged()
    }

    /// 切到全屏页面：应用栏原样留在桌面，不做收起动画。在全屏里唤出又收起之后也回到这个状态。
    private func park() {
        parked = true
        surface?.dropGrowth()
        wantsVisible = false; hideDeadline = nil
        if hintPanel?.isVisible == true { hintPanel?.orderOut(nil) }
        lastHint = nil
        if isHovering { isHovering = false; onPresentationChanged?(isPresented) }
        usePanel(fullscreen: false)
        if !isSuspended {
            exposure = 1
            applyWindowFrame()
            if let panel, !panel.isVisible { panel.orderFrontRegardless() }
        }
        startFrames()
    }

    /// sliding：接下来要从屏幕边滑出来，先回到完全收起的位置。
    private func unpark(sliding: Bool) {
        guard parked else { return }
        parked = false
        if sliding { exposure = 0; applyWindowFrame() }
    }

    /// 把应用栏内容放进桌面窗口或全屏窗口；内容、位置和交互状态都不变。
    private func usePanel(fullscreen: Bool) {
        guard let container, let current = panel else { return }
        let wanted: DockMotionPanel
        if fullscreen { wanted = fullscreenPanel ?? makeWindow(fullscreen: true); fullscreenPanel = wanted }
        else { guard let desktopPanel else { return }; wanted = desktopPanel }
        guard wanted !== current else { return }
        wanted.title = current.title; wanted.setAccessibilityTitle(current.title)
        wanted.setFrame(current.frame, display: false)
        wanted.ignoresMouseEvents = current.ignoresMouseEvents
        current.contentView = NSView()
        wanted.contentView = container
        panel = wanted
        applyWindowFrame()
        if current === fullscreenPanel {
            current.orderOut(nil)
            if !isSuspended, exposure > 0.01 { wanted.orderFrontRegardless() }
        }
    }

    /// 有面板、菜单开着或正在拖动时，不能突然收起应用栏。
    var isInteracting: Bool { !holds.isEmpty || isDragging }

    func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        guard enabled else { return }
        if suspended { surface?.dropGrowth(); hintPanel?.orderOut(nil); lastHint = nil }
        else if wantsVisible || !autoHide || parked, let panel, !panel.isVisible { panel.orderFrontRegardless() }
        startFrames()
    }

    func setInteractionHold(_ reason: String, active: Bool) {
        if active { holds.insert(reason); reveal("hold:\(reason)") }
        else {
            guard holds.remove(reason) != nil else { return }
            if holds.isEmpty { hideDeadline = now + appearance.hideDelay; surface?.releaseActiveGroup() }
        }
        // 分组/文件面板打开时，应用栏自己的名称提示会浮在面板之上；先收掉并暂停，关闭后恢复。
        // 几个面板会接连顶替（活动提示被分组顶掉），都收了才恢复。
        let panels: Set<String> = ["group", "files", "widget", "drop-zone", "notice"]
        if panels.contains(reason) {
            suppressesHint = !holds.isDisjoint(with: panels)
            if active { showHint(nil, anchor: .zero) }
        }
    }

    func hide() {
        enabled = false
        pendingShow = nil
        hideDeadline = nil
        surface?.dropGrowth()
        holds.removeAll(); suppressesHint = false
        surface?.cancelInteraction()
        surface?.releaseActiveGroup()
        stopFrames()
        // 观察者只加不撤的话，切换显示模式重建应用栏时会越积越多。
        if let busyObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), busyObserver, .commonModes); self.busyObserver = nil }
        pollTimer?.invalidate(); pollTimer = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        globalMonitor = nil; localMonitor = nil; screenObserver = nil
        exposure = 0; wantsVisible = false
        if isPresented { isPresented = false; onPresentationChanged?(false) }
        parked = false
        usePanel(fullscreen: false)
        panel?.orderOut(nil)
        hintPanel?.orderOut(nil)
        notifyGeometryChanged()
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private func screenID(_ screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    private func chooseValidScreen() {
        if let pinnedDisplayUUID {
            screen = NSScreen.screens.first { DockDisplayDescriptor.uuid(for: $0) == pinnedDisplayUUID } ?? NSScreen.screens.first
        } else if let screen, let current = eligibleScreens.first(where: { screenID($0) == screenID(screen) }) {
            self.screen = current
        } else {
            screen = eligibleScreens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? eligibleScreens.first
        }
        if let screen {
            panel?.title = "DockApex · 应用栏 · \(screen.localizedName)"
            panel?.setAccessibilityTitle(panel?.title)
        }
    }

    private var eligibleScreens: [NSScreen] {
        if pinnedDisplayUUID != nil {
            // 指定屏幕已在 setDisplay / 屏幕变化通知中解析；指针轮询无需重复向 WindowServer 查 UUID。
            return (screen ?? NSScreen.screens.first).map { [$0] } ?? []
        }
        // 这是本应用的窗口，不沿用系统 Dock 在共享 Spaces 模式下仅显示主屏的限制。
        return NSScreen.screens
    }

    /// 图标最大能到多少：整条栏不超出屏幕。
    private var largestIconSize: CGFloat {
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let length = (position == .bottom ? frame.width : frame.height) - 50
        return max(16, DockMotionLayout.largestFittingIconSize(items: motionItems(items), available: length))
    }

    private func fittedMetrics(live: Bool = true) -> DockMotionMetrics {
        let wanted = (live ? resizingIconSize : nil) ?? appearance.iconSize
        let base = min(max(16, wanted), largestIconSize)
        return DockMotionMetrics(iconSize: base, maximumIconSize: max(base, min(128, appearance.maxIconSize)), magnification: appearance.magnification)
    }

    private func updateGeometry(snap: Bool) {
        guard let screen else { return }
        let metrics = fittedMetrics()
        let motion = motionItems(items)
        let frame = screen.frame
        let vertical = position != .bottom
        let available = (vertical ? frame.height : frame.width) - 24
        let length = min(available, max(90, DockMotionLayout.baseLength(items: motion, metrics: metrics)
                                      + (metrics.maximumIconSize - metrics.iconSize) * 5.2))
        // 拖分隔线期间窗口一次留够最大尺寸，不随图标逐帧改窗口。
        let thickest = resizingIconSize == nil ? metrics.maximumIconSize : max(metrics.maximumIconSize, min(128, largestIconSize))
        let thickness = thickest + metrics.edgeInset + 13
        switch position {
        case .bottom: targetFrame = CGRect(x: frame.midX - length / 2, y: frame.minY, width: length, height: thickness)
        case .left: targetFrame = CGRect(x: frame.minX, y: frame.midY - length / 2, width: thickness, height: length)
        case .right: targetFrame = CGRect(x: frame.maxX - thickness, y: frame.midY - length / 2, width: thickness, height: length)
        }
        if snap || presentedFrame.isEmpty { presentedFrame = targetFrame }
        applyWindowFrame()
        notifyGeometryChanged()
        if let link = frameDisplayLink, frameDisplayID != screenID(screen) {
            let wasRunning = !link.isPaused
            stopFrames()
            if wasRunning { startFrames() }
        }
    }

    private func notifyGeometryChanged() {
        let current = reservedArea
        guard previousReservedArea != current else { return }
        previousReservedArea = current
        onGeometryChanged?()
    }

    private func motionItems(_ items: [DockDisplayItem]) -> [DockMotionItem] {
        var previousRegion: Int?
        return items.map { item in
            let region: Int
            switch item.section {
            // 原生 Dock（显示最近使用时）把没固定的运行中 App 放在分隔线右侧，和最近使用同区。
            case .applications: region = 0
            case .running, .recent: region = 1
            case .files: region = 2
            }
            defer { previousRegion = region }
            return DockMotionItem(id: item.id,
                                  canMerge: DockMotionSurface.canMergeID(item.id),
                                  separatorBefore: previousRegion != nil && previousRegion != region, span: item.span)
        }
    }

    private func makeWindow(fullscreen: Bool) -> DockMotionPanel {
        let panel = DockMotionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "DockApex · 应用栏"
        panel.setAccessibilityTitle(panel.title)
        panel.level = Self.normalPanelLevel
        panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false; panel.isMovable = false
        panel.isExcludedFromWindowsMenu = true; panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, fullscreen ? .fullScreenAuxiliary : .fullScreenNone, .stationary, .ignoresCycle]
        return panel
    }

    private func makePanel() {
        let panel = makeWindow(fullscreen: false)
        let surface = DockMotionSurface()
        surface.onOpen = { [weak self] id, point in
            if let item = self?.items.first(where: { $0.id == id }), item.isGroup || (id.hasPrefix("file:") && item.acceptsFileDrops) { self?.surface?.retainGroupAnchor(id) }
            self?.onOpen(id, point)
        }
        surface.onMerge = { [weak self] source, target in self?.onMerge(source, target) }
        surface.onReorder = { [weak self] source, index in self?.onReorder(source, index) }
        surface.onRemove = { [weak self] id in self?.onRemove(id) }
        surface.onExternalDrop = { [weak self] drop in self?.onExternalDrop(drop) }
        surface.onContext = { [weak self] id in self?.onContext(id) ?? NSMenu() }
        surface.onHint = { [weak self] text, anchor in self?.showHint(text, anchor: anchor) }
        surface.onHold = { [weak self] reason, active in self?.setInteractionHold(reason, active: active) }
        surface.onNeedsFrames = { [weak self] in self?.startFrames() }
        surface.onResize = { [weak self] phase in self?.resize(phase) }
        surface.onMenuHeadroom = { [weak self] height in
            guard let self, self.menuHeadroom != height else { return }
            self.menuHeadroom = height
            self.applyWindowFrame()
        }
        surface.onDragState = { [weak self] internalDrag, active in self?.dragState(internalDrag: internalDrag, active: active) }
        // 收起时窗口不动，只让应用栏在窗口里滑出边缘；滑出去的部分由这层裁掉。
        let container = NSView()
        container.wantsLayer = true; container.layer?.masksToBounds = true
        container.addSubview(surface)
        panel.contentView = container
        self.panel = panel; desktopPanel = panel; self.container = container; self.surface = surface
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak surface] in surface?.warmUpMenu() }
    }

    private func dragState(internalDrag: Bool, active: Bool) {
        if active {
            setInteractionHold("drag", active: true)
            if internalDrag { pointerCapture = true; captureKeyboard() }
        } else {
            pointerCapture = false
            releaseKeyboard()
            setInteractionHold("drag", active: false)
            let generation = showGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.enabled, self.showGeneration == generation, let pending = self.pendingShow else { return }
                self.pendingShow = nil
                self.show(items: pending.items, position: pending.position, autoHide: pending.autoHide, appearance: pending.appearance)
            }
        }
    }

    private var resizeStart: CGFloat = 37
    private func resize(_ phase: DockMotionSurface.ResizePhase) {
        switch phase {
        case .began:
            resizeStart = fittedMetrics().iconSize
            resizingIconSize = resizeStart
            onResizeBegan?()
            setInteractionHold("resize", active: true)
            pointerCapture = true
        case .moved(let translation):
            guard resizingIconSize != nil else { return }
            let size = DockMotionLayout.resizedIconSize(from: resizeStart, translation: translation, position: position, limit: largestIconSize)
            guard size != resizingIconSize else { return }
            resizingIconSize = size
        case .ended:
            guard let size = resizingIconSize else { return }
            let final = min(size.rounded(), largestIconSize.rounded(.down))
            resizingIconSize = nil
            pointerCapture = false
            if final != resizeStart { appearance.iconSize = final; onResizeEnded?(final) }
            setInteractionHold("resize", active: false)
        }
        updateGeometry(snap: true)
        surface?.update(items: items, position: position, metrics: fittedMetrics(), appearance: appearance)
        updateResizeCursor()
        startFrames()
    }

    /// 指针在分隔线上（或正拖着它）时换成调大小的光标。
    private func updateResizeCursor() {
        let wanted = resizingIconSize != nil || (!parked && exposure > 0.9 && surface?.isOnSeparator(currentPointer) == true)
        if wanted { DockResizeCursor.set(position == .bottom ? .resizeUpDown : .resizeLeftRight) }
        else if showsResizeCursor { DockResizeCursor.set(.arrow) }
        showsResizeCursor = wanted
    }

    /// 栏内拖动期间接收按键（Esc 取消拖动）。
    private func captureKeyboard() {
        guard let panel, let surface else { return }
        panel.permitsKey = true
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(surface)
        onFocus(true)
    }

    private func releaseKeyboard() {
        panel?.resignKey()
        panel?.permitsKey = false
        onFocus(false)
    }

    /// 事件的全局屏幕坐标（AppKit 左下原点）。无 window 引用的本应用窗口，locationInWindow 是窗口内坐标，不能直接当屏幕坐标。
    nonisolated fileprivate static func screenPoint(of event: NSEvent) -> CGPoint {
        if let location = event.cgEvent?.location {
            let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
            return CGPoint(x: location.x, y: primaryHeight - location.y)
        }
        return NSEvent.mouseLocation
    }

    private func installObservers() {
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                let isClick = event.type == .leftMouseDown || event.type == .rightMouseDown
                let point = Self.screenPoint(of: event)
                let timestamp = event.timestamp
                Task { @MainActor [weak self] in self?.recordPointer(point, timestamp: timestamp); self?.pointerUpdated(isClick: isClick) }
            }
        }
        if localMonitor == nil {
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    let point = Self.screenPoint(of: event)
                    self?.recordPointer(point, timestamp: event.timestamp)
                    self?.pointerUpdated(isClick: event.type == .leftMouseDown || event.type == .rightMouseDown)
                }
                return event
            }
        }
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.chooseValidScreen(); self.updateGeometry(snap: true)
                    self.surface?.update(items: self.items, position: self.position, metrics: self.fittedMetrics(), appearance: self.appearance)
                }
            }
        }
        if workspaceObservers.isEmpty {
            for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification] {
                workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.enabled else { return }
                        self.chooseValidScreen(); self.updateGeometry(snap: true)
                        self.surface?.update(items: self.items, position: self.position, metrics: self.fittedMetrics(), appearance: self.appearance)
                        if self.wantsVisible { self.startFrames() }
                    }
                })
            }
        }
        if pollTimer == nil {
            let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pointerUpdated(isClick: false) }
            }
            timer.tolerance = 0.025
            pollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func pointerUpdated(isClick: Bool) {
        guard enabled else { return }
        let point = parked ? Self.awayPointer : currentPointer
        let edgePoint = currentPointer
        let pointerChanged = lastPointer.map { hypot(point.x - $0.x, point.y - $0.y) > 0.2 } ?? true
        lastPointer = point
        let time = now
        let inside = surface?.containsScreenPoint(point) == true
        if inside != isHovering { isHovering = inside; onPresentationChanged?(isPresented) }
        if !holds.isEmpty { hideDeadline = nil }
        else if inside, exposure > 0.2 { hideDeadline = nil }
        else if autoHide, wantsVisible { hideDeadline = hideDeadline ?? time + appearance.hideDelay }
        let edgeScreen = eligibleScreens.first { DockMotionLayout.isAtEdge(edgePoint, screen: $0.frame, position: position) }
        if let edgeScreen {
            let id = screenID(edgeScreen)
            if screen.map(screenID) != id, surface?.isDragging != true, holds.isEmpty {
                if pendingScreen?.id != id { pendingScreen = (id, time) }
                if let pendingScreen, time - pendingScreen.since >= 0.35 {
                    screen = edgeScreen; updateGeometry(snap: true)
                    applyFullscreenPolicy()
                    surface?.update(items: items, position: position, metrics: fittedMetrics(), appearance: appearance)
                    self.pendingScreen = nil; reveal("screen")
                }
            } else {
                pendingScreen = nil
                if autoHide { hideDeadline = nil; if !wantsVisible || exposure < 0.99 { reveal("edge") } }
            }
        } else { pendingScreen = nil }
        if autoHide, holds.isEmpty, let hideDeadline, time >= hideDeadline, !inside {
            wantsVisible = false; self.hideDeadline = nil; hintPanel?.orderOut(nil); startFrames()
        }
        if !autoHide { wantsVisible = true }
        if (exposure > 0.01 || wantsVisible), surface?.needsContinuousFrames == true
            || pointerChanged && (inside || surface?.hasHoverAppearance == true) { startFrames() }
        surface?.hoverMenu(at: edgePoint); surface?.hoverEndTray(at: edgePoint)
        updateMousePassThrough()
        updateResizeCursor()
    }

    /// 应用栏留在桌面、眼前是全屏页面时，屏幕底边的指针不该让它放大或弹名称。
    private static let awayPointer = CGPoint(x: -1_000_000, y: -1_000_000)

    private func recordPointer(_ point: CGPoint, timestamp: TimeInterval) {
        guard eventPointer == nil || timestamp >= eventPointer!.timestamp else { return }
        eventPointer = (point, NSEvent.mouseLocation, timestamp)
    }

    /// 事件流优先。硬件位置未变化时，不能覆盖远程控制或辅助功能产生的合法事件坐标。
    private var currentPointer: CGPoint {
        if let sweep {
            // 自测扫动：每 1.5 秒从首个图标扫到最后一个再扫回，不移动真实鼠标。
            let phase = ((now - sweep.started) / 1.5).truncatingRemainder(dividingBy: 2)
            let t = CGFloat(phase <= 1 ? phase : 2 - phase)
            return CGPoint(x: sweep.from.x + (sweep.to.x - sweep.from.x) * t, y: sweep.from.y + (sweep.to.y - sweep.from.y) * t)
        }
        let hardware = NSEvent.mouseLocation
        guard let eventPointer else { return hardware }
        if hypot(hardware.x - eventPointer.hardware.x, hardware.y - eventPointer.hardware.y) > 0.5 { return hardware }
        return eventPointer.point
    }

    private var revealLog: [String] = []
    private func reveal(_ reason: String = "") {
        guard enabled else { return }
        if exposure < 0.5 { revealLog.append(String(format: "%.1f %@ cur%@ hw%@ ev%@", now, reason, NSStringFromPoint(currentPointer), NSStringFromPoint(NSEvent.mouseLocation), eventPointer.map { NSStringFromPoint($0.point) } ?? "-")); if revealLog.count > 12 { revealLog.removeFirst() } }
        unpark(sliding: true)
        if exposure <= 0.01 { usePanel(fullscreen: isOnFullscreenSpace) }
        hideDeadline = nil
        wantsVisible = true
        if exposure <= 0.01, !isSuspended { panel?.orderFrontRegardless() }
        startFrames()
    }

    @discardableResult
    func updateReferenceDrag(at point: CGPoint?) -> Bool { surface?.updateReferenceDrag(at: point) ?? false }
    func dropReference(_ url: URL, at point: CGPoint) -> Bool { surface?.dropReference(url, at: point) ?? false }

    /// 指针在系统 Dock 图标区移动时，移动事件被拦截、系统报告的指针位置停在原处；
    /// 由拦截线程把真实位置当作一次事件记下，每帧按它放大。
    func pointerNudged(at point: CGPoint) {
        recordPointer(point, timestamp: ProcessInfo.processInfo.systemUptime)
        pointerUpdated(isClick: false)
    }

    /// 自测：虚拟指针沿栏来回扫动 `duration` 秒，期间清零并重新统计帧时序；真实鼠标不动。
    func runSweepBenchmark(duration: TimeInterval) {
        guard enabled, let first = items.first, let last = items.last,
              let from = surface?.screenRect(for: first.id), let to = surface?.screenRect(for: last.id) else { return }
        frameCadence.reset()
        sweep = (now, duration, CGPoint(x: from.midX, y: from.midY), CGPoint(x: to.midX, y: to.midY))
        pointerUpdated(isClick: false)
        startFrames()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self else { return }
            self.sweep = nil
            self.pointerUpdated(isClick: false)
        }
    }

    /// 回调本身只是一帧的一部分；在主线程进入等待前记下整帧耗时（含布局、绘制与 Core Animation 提交）。
    private func installBusyObserver() {
        guard busyObserver == nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let started = self.frameStartedAt else { return }
                self.frameStartedAt = nil
                self.frameCadence.recordBusy(self.now - started)
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        busyObserver = observer
    }

    private func startFrames() {
        guard enabled, let screen else { return }
        installBusyObserver()
        let id = screenID(screen)
        if let link = frameDisplayLink, frameDisplayID == id {
            // 同一块屏只恢复已挂起的计时器，不反复销毁重建。
            if link.isPaused {
                lastFrameTime = now; frameStartedAt = nil
                // 面板层级高于普通窗口，已在屏上就不用重排；每次重排都要同步等 WindowServer，忙时卡几十到几百毫秒。
                if wantsVisible, !isSuspended, let panel, !panel.isVisible { panel.orderFrontRegardless() }
                link.isPaused = false
            }
            return
        }
        stopFrames()
        lastFrameTime = now
        // 屏幕同步调度也能驱动完全藏到边缘外的面板；随当前屏幕迁移重建。
        let link = screen.displayLink(target: self, selector: #selector(displayFrame(_:)))
        let maximum = Float(max(60, screen.maximumFramesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
        frameDisplayLink = link
        frameDisplayID = id
        if wantsVisible, !isSuspended, let panel, !panel.isVisible { panel.orderFrontRegardless() }
        link.add(to: .main, forMode: .common)
    }

    /// 画面静止时挂起计时器，保留到下次动起来直接恢复。
    private func pauseFrames() {
        frameStartedAt = nil
        frameDisplayLink?.isPaused = true
        frameCadence.endActiveSegment()
    }

    private func stopFrames() {
        frameStartedAt = nil
        frameDisplayLink?.invalidate()
        frameDisplayLink = nil
        frameDisplayID = nil
        frameCadence.endActiveSegment()
    }

    @objc private func displayFrame(_ link: CADisplayLink) {
        guard enabled else { stopFrames(); return }
        let callbackStarted = now
        // 上一帧到这一帧之间主线程一直没空下来：整段都算上一帧的忙碌时间。
        if let previous = frameStartedAt { frameCadence.recordBusy(callbackStarted - previous) }
        frameStartedAt = callbackStarted
        let expectedInterval = max(0.001, link.targetTimestamp - link.timestamp)
        let time = link.targetTimestamp > 0 ? link.targetTimestamp : now
        let delta = min(0.05, max(0.001, time - lastFrameTime)); lastFrameTime = time
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let fraction: CGFloat = reduce ? 1 : CGFloat(1 - exp(-delta / 0.055))
        presentedFrame = DockMotionLayout.interpolated(presentedFrame, toward: targetFrame, fraction: fraction)
        if rectDelta(presentedFrame, targetFrame) < 0.08 { presentedFrame = targetFrame }
        let goal: CGFloat = !isSuspended && (parked || wantsVisible || !holds.isEmpty || !autoHide) ? 1 : 0
        exposure += (goal - exposure) * (reduce ? 1 : CGFloat(1 - exp(-delta / 0.055)))
        if abs(exposure - goal) < 0.003 { exposure = goal }
        applyWindowFrame()
        if (exposure > 0.01) != isPresented { isPresented = exposure > 0.01; onPresentationChanged?(isPresented) }
        let pointer = parked ? Self.awayPointer : currentPointer
        if lastFramePointer.map({ hypot(pointer.x - $0.x, pointer.y - $0.y) > 0.2 }) ?? true { lastPointerMotion = callbackStarted }
        lastFramePointer = pointer
        let moving = surface?.advance(time: time, delta: delta, pointer: pointer) ?? false
        updateMousePassThrough()
        frameCadence.record(at: callbackStarted, expectedInterval: expectedInterval, workDuration: max(0, now - callbackStarted))
        // 指针在栏上移动时，放大布局一帧就对准指针，看起来“已静止”；此时仍要按屏幕刷新率连续出帧，
        // 否则画面只在鼠标事件到达时才更新，节奏跟着事件走，显得掉帧。指针停住 0.3 秒后再挂起。
        let tracking = callbackStarted - lastPointerMotion < 0.3 && surface?.containsScreenPoint(pointer) == true
        if goal == 0, exposure == 0 {
            if isOnFullscreenSpace, !configuredAutoHide, !isSuspended, !parked { park() }
            else { panel?.orderOut(nil); hintPanel?.orderOut(nil); pauseFrames() }
        } else if !moving, !tracking, exposure == goal, presentedFrame == targetFrame {
            pauseFrames()
        }
    }

    private func rectDelta(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height))
    }

    private func updateMousePassThrough() {
        guard let panel else { return }
        let ignoresMouseEvents = !pointerCapture && surface?.isDragging != true
            && !holds.contains("menu") && surface?.isResizing != true && !containsScreenPoint(currentPointer)
        // AppKit 的 setter 即使值相同也会修改 WindowServer tags 并提交事务；只在命中状态真正改变时更新。
        if panel.ignoresMouseEvents != ignoresMouseEvents { panel.ignoresMouseEvents = ignoresMouseEvents }
    }

    /// 应用栏窗口铺满整条屏幕边（厚度与应用栏相同），条目增减时不逐帧改窗口尺寸：每改一次都要等窗口服务回执，
    /// 窗口最小化时它正忙，一次要等 0.1–0.23 秒，应用栏伸缩一卡一卡（10-25 用户反馈、卡顿栈）。
    /// 栏内的玻璃和图标本来就按目标平滑过渡；布局在窗口里居中，窗口与应用栏都居中于屏幕，位置不变。
    /// 窗口透明处在栏外，鼠标照样穿透（见 updateMousePassThrough）。
    private func applyWindowFrame() {
        guard let panel, !presentedFrame.isEmpty else { return }
        var content = presentedFrame
        var frame = presentedFrame
        if let screen {
            switch position {
            case .bottom: frame = CGRect(x: screen.frame.minX, y: frame.minY, width: screen.frame.width, height: frame.height)
            case .left, .right: frame = CGRect(x: frame.minX, y: screen.frame.minY, width: frame.width, height: screen.frame.height)
            }
        }
        // 窗口不能跟着移出屏幕：下方或旁边紧挨另一块屏时，系统会把它当成那块屏的窗口，挪到那边的菜单栏下面，
        // 应用栏收到一半就消失，滑出时要到最后一刻才跳出来（12-22 实测 y -59 直接变成 -126）。
        let offset = (position == .bottom ? frame.height + 8 : frame.width + 8) * (1 - exposure)
        var slide = CGPoint.zero
        switch position {
        case .bottom: slide.y = -offset
        case .left: slide.x = -offset
        case .right: slide.x = offset
        }
        content.origin.x += slide.x; content.origin.y += slide.y
        // 菜单长出的部分只加在窗口上方；应用栏视图的尺寸和位置不变，栏上的布局不受影响。
        var window = frame
        if position == .bottom { window.size.height += menuHeadroom }
        if panel.frame != window { panel.setFrame(window, display: false) }
        if let surface {
            let local = CGRect(origin: slide, size: frame.size)
            if surface.frame != local { surface.frame = local }
        }
        surface?.contentScreenFrame = content
        if let screen {
            let clip = frame.intersection(screen.frame).offsetBy(dx: -frame.minX, dy: -frame.minY)
            surface?.setScreenClip(clip)
        }
    }

    /// 预建名称提示的玻璃胶囊，避免第一次悬停时在主线程现建窗口和材质。
    /// 提示窗口是一条固定在应用栏上方的透明条，胶囊在条内移动：放大时图标逐帧移动，
    /// 若移动窗口本身，每帧都要同步重排玻璃并与 WindowServer 往返一次，是悬停掉帧的主要来源。
    private func ensureHintPanel() {
        guard hintPanel == nil else { return }
        let (panel, label) = HintBubbleView.makePanel(title: "DockApex · 操作提示")
        let bubble = panel.contentView as? HintBubbleView
        let strip = NSView()
        strip.wantsLayer = true
        panel.contentView = strip
        if let bubble { strip.addSubview(bubble) }
        hintPanel = panel; hintLabel = label; hintBubble = bubble
    }

    /// 覆盖应用栏及其上方一段；只在应用栏位置或尺寸变化时移动。
    private func hintStripFrame(containing bubble: CGRect) -> CGRect {
        let bar = targetFrame
        var strip: CGRect
        switch position {
        case .bottom: strip = CGRect(x: bar.minX - 240, y: bar.minY, width: bar.width + 480, height: bar.height + 60)
        case .left: strip = CGRect(x: bar.minX, y: bar.minY - 60, width: bar.width + 400, height: bar.height + 120)
        case .right: strip = CGRect(x: bar.minX - 400, y: bar.minY - 60, width: bar.width + 400, height: bar.height + 120)
        }
        if let screen { strip = strip.intersection(screen.frame) }
        return strip.contains(bubble) ? strip : strip.union(bubble)
    }

    /// 窗口预览出现时收起名称提示（预览里已有窗口标题）。
    func hideNameHint() {
        if hintPanel?.isVisible == true { hintPanel?.orderOut(nil) }
        lastHint = nil
    }

    private func showHint(_ text: String?, anchor: CGRect) {
        // 菜单开着时不写图标名，只写留白里那几个图标按钮的名字。
        guard !suppressesHint || surface?.namesEndButton == true, !WindowPreviewController.shared.isShown, let text, exposure > 0.9 else {
            if hintPanel?.isVisible == true { hintPanel?.orderOut(nil) }
            lastHint = nil
            return
        }
        ensureHintPanel()
        guard let hintPanel, let hintLabel, let hintBubble else { return }
        if hintLabel.stringValue != text { hintLabel.stringValue = text }
        let safe = screen?.visibleFrame ?? CGRect(origin: .zero, size: CGSize(width: 1440, height: 900))
        let key = HintMeasurementKey(text: text, font: hintLabel.font, appearance: hintLabel.effectiveAppearance.name,
                                     displayID: screen.map(screenID), screenFrame: screen?.frame,
                                     safeFrame: safe, backingScale: screen?.backingScaleFactor)
        let size: CGSize
        if let hintMeasurement, hintMeasurement.key == key {
            size = hintMeasurement.size
        } else {
            // 文本、外观或显示环境变化才重新测量；图标逐帧移动只调整提示位置。
            size = CGSize(width: min(360, ceil(hintLabel.fittingSize.width) + 26), height: HintBubbleView.bodyHeight + HintBubbleView.tailHeight)
            hintMeasurement = (key, size)
        }
        var origin: CGPoint
        switch position {
        case .bottom: origin = CGPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + 5.5)
        case .left: origin = CGPoint(x: anchor.maxX + 12, y: anchor.midY - size.height / 2)
        case .right: origin = CGPoint(x: anchor.minX - size.width - 12, y: anchor.midY - size.height / 2)
        }
        origin.x = min(max(origin.x, safe.minX + 5), safe.maxX - size.width - 5)
        origin.y = min(max(origin.y, safe.minY + 5), safe.maxY - size.height - 5)
        let frame = CGRect(origin: origin, size: size)
        let isVisible = hintPanel.isVisible
        if lastHint?.text == text, lastHint?.frame == frame, isVisible { return }
        let strip = hintStripFrame(containing: frame)
        if hintStrip != strip { hintStrip = strip; hintPanel.setFrame(strip, display: false) }
        let local = CGRect(x: frame.minX - strip.minX, y: frame.minY - strip.minY, width: frame.width, height: frame.height)
        // 只移动位置时不改尺寸，胶囊不重排；尺寸变化（换了名称）才整体设置。
        if hintBubble.frame.size != local.size { hintBubble.frame = local }
        else if hintBubble.frame.origin != local.origin { hintBubble.setFrameOrigin(local.origin) }
        hintBubble.tailX = position == .bottom ? (anchor.midX - frame.minX).rounded() : nil
        lastHint = (text, frame)
        if !isVisible { hintPanel.orderFrontRegardless() }
    }
}

/// 应用栏从不激活本应用，普通的 NSCursor.set() 会被系统忽略；先给窗口服务连接打上“后台也能换光标”的标记。
@MainActor
enum DockResizeCursor {
    private static let allowed: Bool = {
        typealias Connection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let connection = dlsym(handle, "SLSMainConnectionID"), let set = dlsym(handle, "SLSSetConnectionProperty") else { return false }
        let id = unsafeBitCast(connection, to: Connection.self)()
        return unsafeBitCast(set, to: SetProperty.self)(id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }()
    static func set(_ cursor: NSCursor) { if allowed { cursor.set() } }
}

@MainActor
private final class DockMotionPanel: NSPanel {
    var permitsKey = false
    override var canBecomeKey: Bool { permitsKey }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class DockMotionSurface: NSView, NSMenuDelegate {
    static let finderID = "app:/System/Library/CoreServices/Finder.app"
    var onOpen: ((String, CGPoint) -> Void)?
    var onMerge: ((String, String) -> Void)?
    var onReorder: ((String, Int) -> Void)?
    var onRemove: ((String) -> Void)?
    var onExternalDrop: ((DockExternalDrop) -> Void)?
    var onContext: ((String) -> NSMenu)?
    var onHint: ((String?, CGRect) -> Void)?
    var onHold: ((String, Bool) -> Void)?
    var onNeedsFrames: (() -> Void)?
    enum ResizePhase { case began, moved(CGPoint), ended }
    var onResize: ((ResizePhase) -> Void)?
    var onDragState: ((Bool, Bool) -> Void)?
    private(set) var isDragging = false
    /// 应用栏本身（不含窗口铺满屏幕边的透明部分）在屏幕上的位置，由控制器每帧更新。
    var contentScreenFrame = CGRect.zero
    private var items: [DockDisplayItem] = []
    private var icons: [String: DockMotionIcon] = [:]
    private var motion: [DockMotionItem] = []
    private var metrics = DockMotionMetrics()
    private var visualSettings = DockBarAppearance.nativeDefaults
    private var position = DockPosition.bottom
    private var presented: [String: CGRect] = [:]
    private var layoutFrames: [String: CGRect] = [:]
    private var lastClip = CGRect.null
    private var lastClipBounds = CGRect.null
    private var backdropRect = CGRect.zero
    private var separators: [CGRect] = []
    private var placeholder: CGRect?
    private var backdrop: NSView!
    private let overlay = DockMotionOverlay()
    private var pointer = CGPoint.zero
    private var hotID: String?
    private var reportedHover: String?
    private var activeGroupID: String?
    private var activeGroupSnapshot: DockMotionSnapshot?
    /// 锁定布局按哪个尺寸算的。应用栏窗口随条目增减逐帧改尺寸，旧尺寸里算出的位置会让图标偏离面板。
    private var activeGroupBounds = CGRect.zero
    /// 分组展开时冻结的放大状态：放大量，以及指针相对该图标静止中心的位置。
    private var groupMagnification: (id: String, amount: CGFloat, offset: CGPoint?)?
    private var pressedID: String?
    private var pressedPointer: CGPoint?
    private var magnifyAmount: CGFloat = 0
    private var lastMagnificationPointer: CGPoint?
    private var sourceID: String?
    private var grabOffset = CGPoint.zero
    private var dragPoint = CGPoint.zero
    private var dragGap: Int?
    /// 拖动影子的尺寸：宽小组件不是方形。
    private var dragGhostSize = CGSize(width: 37, height: 37)
    private var dragStarted: TimeInterval = 0
    private var lastDragEvent: TimeInterval = 0
    private var hardwareDragObservedDown = false
    private var outsideForRemoval = false
    private var mergeIntent = DockMergeIntent()
    private var externalDrag = false
    /// 每次外部拖入记一条：数据类型与来源允许的操作（不记文件名），用于排查拖不进来的来源。由应用控制器设置。
    static var logDrop: ((String) -> Void)?
    private var loggedDragSequence: Int?
    private var externalApps = true
    private var externalTargetID: String?
    private var ghostPanel: NSPanel?
    private var ghostView: DockMotionGhost?
    private var launching: [String: TimeInterval] = [:]
    private static let arrivalDuration: TimeInterval = 0.16
    private var arriving: [String: TimeInterval] = [:]
    /// 刚入栏、画面还没到的条目：占着位置但不露面，画面到了才开始淡入。
    private var awaitingArtwork: Set<String> = []
    private var anticipatedMinimizationUntil: TimeInterval?
    private var observedMenu: NSMenu?
    private weak var forwardedMenuDelegate: NSMenuDelegate?
    private var menuSnapshot: DockMotionSnapshot?
    private var layoutReleasedAt: TimeInterval?
    /// 从玻璃里长出的右键菜单。收回动画走完才置空；收回期间 menuClosing 为 true，不再响应点选。
    private var grownMenu: DockGrownMenu?
    private var menuClosing = false
    /// 玻璃长出与收回的动作；菜单和面板共用。
    private var motionGrowth = DockGlassMotion()
    /// 收到底时应用栏上沿的一下弹动。
    private var landing: DockGlassDent?
    /// 接在分组上面的预览显出多少。
    private var riderReveal: CGFloat = 0
    /// 菜单旁边展开子项时，子项那一段的高度，以及菜单本身的左右边。收起后留到玻璃收回菜单的宽度为止。
    private var sideStep: (height: DockGrownMenu.Spring, minX: CGFloat, maxX: CGFloat, opensRight: Bool)?
    private var menuKeyTap: DockMenuKeyTap?
    private var menuMonitors: [Any] = []
    /// 菜单开着换到另一个图标：冻结的放大布局平滑过渡到新图标，不跳。
    private var menuSettleFraction: CGFloat?
    /// 正在打开的菜单走玻璃长出，不用给系统菜单窗口加淡入。
    private var canGrowCurrent = false
    private static weak var surfaceWithMenu: DockMotionSurface?
    /// 从玻璃里长出的面板（分组、文件夹、窗口预览），与菜单共用同一块玻璃和同一组弹簧，互相切换时玻璃直接滑过去。
    private var grownPanel: DockGrownOccupant?
    /// 接在分组上面的窗口预览。
    private var grownRider: DockGrownOccupant?
    private struct PanelPlace { enum Side { case left, right, free }; var side: Side; var minX: CGFloat; var foot: CGFloat }
    /// 窗口预览的位置在出现时定下；分组和文件夹展开时应用栏的布局本来就冻结，每帧现算。
    private var panelPlace: PanelPlace?
    private var panelScreenRect = CGRect.zero
    private var departedGrowth: (id: String, midX: CGFloat)?
    /// 面板伸出端头时应用栏多出来的那一截（本视图坐标），以及放在里面的按钮。
    private var widened = CGRect.zero
    private lazy var endTray = DockEndTray()
    /// 右键空白处时点的位置，菜单正对这里。
    private var blankCenter: CGFloat?
    private var reservedHeadroom: CGFloat = 0
    /// 菜单需要窗口在应用栏上方多留的高度；0 为收回。
    var onMenuHeadroom: ((CGFloat) -> Void)?
    /// 拖动松手后的落位：各图标和底板从松手那一刻的位置按固定曲线滑到新布局，计时从第一帧画面开始、每帧最多推进 1/60 秒，
    /// 不按帧间隔逐帧逼近（松手时保存、重排占了主线程，第一帧间隔变长就会一下走掉大半程）。
    private var settle: (start: [String: CGRect], backdrop: CGRect, last: TimeInterval?, elapsed: TimeInterval)?
    private static let settleDuration: TimeInterval = 0.25
    /// 第一帧图标正好画在浮动图标处，再过一帧才收起浮动图标，避免中间空一帧或两个图像错开。
    private var ghostHideFrames = 0
    private var dragSizes: [String: CGFloat] = [:]
    private var mergeSnapshot: DockMotionSnapshot?
    private var overlayState = DockMotionOverlayState()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        backdrop = makeBackdrop()
        addSubview(backdrop)
        overlay.autoresizingMask = [.width, .height]
        overlay.setAccessibilityElement(false)
        addSubview(overlay)
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(true); setAccessibilityRole(.toolbar)
        setAccessibilityLabel("应用栏，支持放大、排序和拖叠分组")
        setAccessibilityIdentifier("dockfolders.application-bar")
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    /// 玻璃背景。圆角对齐原生 Dock：10-23 同一壁纸下截图拟合原生约 13.4 点（原先 15 点偏圆）；12-19 垫纯色实测原生
    /// 52 点高时约 14 点，按高度比例到应用栏的 49.5 点也是约 13.4。自建玻璃用 13.4，系统玻璃两支仍用 13。
    /// macOS 26 起深浅色都用自建玻璃，按原生实测参数各一套（12-19 浅色、12-19 深色垫图卡实测：面不模糊、只做色调映射，
    /// 上下缘有亮边，边缘一圈有折射），随外观自己切换；系统玻璃的各种变体都带模糊和灰雾，调不出原生的样子。
    /// 私有类不可用时退回系统玻璃，不开交互玻璃：实测悬停放大扫动时它让每帧多出约 3ms 的玻璃重排，120Hz 下明显掉帧。
    private func makeBackdrop() -> NSView {
        let view: NSView
        if #available(macOS 26.0, *), DockGlassBackdropView.isSupported {
            let glass = DockGlassBackdropView(); glass.cornerRadius = 13.4
            view = glass
        } else if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(); glass.style = .regular; glass.cornerRadius = 13
            glass.contentView = NSView()
            view = glass
        } else {
            let effect = NSVisualEffectView(); effect.material = .popover; effect.blendingMode = .behindWindow; effect.state = .active
            effect.wantsLayer = true; effect.layer?.cornerRadius = 13; effect.layer?.masksToBounds = true
            view = effect
        }
        view.setAccessibilityElement(false)
        view.frame = backingAlignedRect(backdropRect, options: .alignAllEdgesNearest)
        return view
    }

    func update(items: [DockDisplayItem], position: DockPosition, metrics: DockMotionMetrics, appearance: DockBarAppearance) {
        self.items = items; self.position = position; self.metrics = metrics; self.visualSettings = appearance
        var priorRegion: Int?
        motion = items.map { item in
            let region: Int
            switch item.section { case .applications: region = 0; case .running, .recent: region = 1; case .files: region = 2 }
            defer { priorRegion = region }
            return DockMotionItem(id: item.id, canMerge: Self.canMergeID(item.id), separatorBefore: priorRegion != nil && priorRegion != region, span: item.span)
        }
        let ids = Set(items.map(\.id))
        let previousOrder = self.icons.keys.count
        let dynamicUpdate = !presented.isEmpty
        for (id, view) in icons where !ids.contains(id) {
            view.removeFromSuperview()
            icons.removeValue(forKey: id)
            if id == (grownMenu?.id ?? grownPanel?.growthID), let frame = presented[id] { departedGrowth = (id, frame.midX) }
            presented.removeValue(forKey: id)
            layoutFrames.removeValue(forKey: id)
            arriving.removeValue(forKey: id); awaitingArtwork.remove(id)
        }
        var minimizedArrived = false
        for item in items {
            if let existing = icons[item.id] { existing.update(item); revealArtwork(item) }
            else {
                let icon = DockMotionIcon(item: item); icon.surface = self; addSubview(icon); icons[item.id] = icon
                if dynamicUpdate, item.id.hasPrefix("system:window:") {
                    minimizedArrived = true
                    if item.awaitsArtwork {
                        awaitingArtwork.insert(item.id)
                        icon.alphaValue = 0
                    } else if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                        arriving[item.id] = ProcessInfo.processInfo.systemUptime + Self.arrivalDuration
                        icon.alphaValue = 0.05
                    }
                }
            }
            if item.isRunning { launching.removeValue(forKey: item.id) }
        }
        if minimizedArrived { anticipatedMinimizationUntil = nil }
        if dynamicUpdate, (minimizedArrived || icons.count != previousOrder) {
            layoutReleasedAt = ProcessInfo.processInfo.systemUptime
            onNeedsFrames?()
        }
        setAccessibilityChildren(items.compactMap { icons[$0.id] })
        // 展开期间条目变化（如有应用启动）时，按新条目重算锁定的布局，面板仍对准文件夹。
        if activeGroupID != nil, activeGroupSnapshot != nil { lockGroupLayout() }
        if presented.isEmpty { installSnapshot(pointer: nil, fraction: 1, time: ProcessInfo.processInfo.systemUptime) }
        if overlay.frame != bounds { overlay.frame = bounds }
        updateOverlay()
    }

    func updateRuntime(_ items: [DockDisplayItem]) {
        let runtime = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.items = self.items.map { runtime[$0.id] ?? $0 }
        for item in items { icons[item.id]?.update(item); revealArtwork(item) }
        updateOverlay()
    }

    private func revealArtwork(_ item: DockDisplayItem) {
        guard !item.awaitsArtwork, awaitingArtwork.remove(item.id) != nil else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { icons[item.id]?.alphaValue = 1 }
        else { arriving[item.id] = ProcessInfo.processInfo.systemUptime + Self.arrivalDuration }
        onNeedsFrames?()
    }

    private func canMove(_ id: String) -> Bool { !id.hasPrefix("system:") && id != Self.finderID }
    /// 能参与拖叠建组的只有 App 与分组；系统入口、文件、小组件都不行。
    static func canMergeID(_ id: String) -> Bool {
        !id.hasPrefix("system:") && !id.hasPrefix("file:") && !id.hasPrefix("module:") && id != finderID
    }
    private var localPointer: CGPoint {
        pointer
    }

    /// 窗口预览的位置：底部应用栏从这个图标上方的玻璃里长出来，左右应用栏在图标外侧单独弹出。
    func previewAnchor(for id: String) -> WindowPreviewController.Anchor? {
        guard let frame = presented[id], let window, window.isVisible else { return nil }
        return .init(rect: window.convertToScreen(convert(frame, to: nil)), position: position, site: DockGrowthSite(surface: self, id: id))
    }

    func hasItem(_ id: String) -> Bool { icons[id] != nil }
    /// 开着菜单或面板、正在拖动或调大小。
    var isBusyForNotice: Bool { isResizing || isDragging || observedMenu != nil || (grownMenu ?? grownPanel as AnyObject?) != nil && !menuClosing }
    var isClosingGrowth: Bool { menuClosing }

    func dropZoneSpot(for id: String, at point: CGPoint) -> DockDropZoneSpot? {
        guard let frame = presented[id], let window, window.isVisible, !isResizing, sourceID == nil else { return nil }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        return .init(bar: window.convertToScreen(convert(backdropRect, to: nil)), icon: window.convertToScreen(convert(frame, to: nil)),
                     site: DockGrowthSite(surface: self, id: id), isBusy: grownMenu != nil || grownPanel != nil || observedMenu != nil,
                     hitID: DockMotionLayout.hitTest(local, frames: presented, orderedIDs: items.map(\.id), expansion: 0))
    }

    func screenRect(for id: String) -> CGRect? {
        guard let rect = (activeGroupID == id ? activeGroupSnapshot?.frames[id] : nil) ?? presented[id], let window else { return nil }
        return window.convertToScreen(convert(rect, to: nil))
    }

    func restingScreenRect(for id: String) -> CGRect? {
        guard let window else { return nil }
        var restingMetrics = metrics; restingMetrics.magnification = false
        let resting = DockMotionLayout.snapshot(items: motion, in: bounds, position: position, metrics: restingMetrics, pointer: nil)
        guard let rect = resting.frames[id] else { return nil }
        return window.convertToScreen(convert(rect, to: nil))
    }

    func containsScreenPoint(_ point: CGPoint) -> Bool {
        if containsBarPoint(point) { return true }
        guard let window, window.isVisible else { return false }
        return widened.contains(convert(window.convertPoint(fromScreen: point), from: nil))
    }
    /// 不含面板伸出端头时加宽的那一截：指针在那里时图标不放大。
    private func containsBarPoint(_ point: CGPoint) -> Bool {
        guard let window, window.isVisible else { return false }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        let iconsUnion = presented.filter { $0.key != sourceID }.values.reduce(CGRect.null) { $0.union($1) }
        return openMenuContains(local) || backdropRect.insetBy(dx: -6, dy: -5).contains(local)
            || !iconsUnion.isNull && iconsUnion.insetBy(dx: -4, dy: -4).contains(local)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        // point 是上级视图的坐标；应用栏视图只在收起滑动时才有偏移。
        if let menu = grownMenu, !menuClosing, menu.contains(convert(point, from: superview)) { return menu.clip.hitTest(convert(point, from: superview)) }
        if endTray.superview === self, let button = endTray.button(at: convert(point, from: superview)) { return button }
        if widened.contains(convert(point, from: superview)) { return endTray }
        if separatorContains(point) { return self }
        if let id = DockMotionLayout.hitTest(point, frames: presented, orderedIDs: items.map(\.id)), let icon = icons[id] { return icon }
        return backdropRect.contains(point) ? self : nil
    }

    private func separatorContains(_ point: CGPoint) -> Bool {
        separators.contains { DockMotionLayout.separatorHandle($0, background: backdropRect, position: position, metrics: metrics).contains(point) }
    }

    /// 屏幕上这一点能按住调大小：在分隔线上，没有菜单、面板开着，也没在拖图标。
    func isOnSeparator(_ screenPoint: CGPoint) -> Bool {
        guard let window, window.isVisible, !isDragging, observedMenu == nil, grownMenu == nil, activeGroupID == nil else { return false }
        return separatorContains(convert(window.convertPoint(fromScreen: screenPoint), from: nil))
    }

    // MARK: 拖分隔线调大小

    /// 按下的位置；移动超过 2 点才算开始，只点一下不动。
    private var resizeOrigin: CGPoint?
    private(set) var isResizing = false
    private var resizeSawButton = false

    override func mouseDown(with event: NSEvent) {
        guard separatorContains(convert(event.locationInWindow, from: nil)) else { super.mouseDown(with: event); return }
        if event.modifierFlags.contains(.control) { super.mouseDown(with: event); return }
        resizeOrigin = DockBarController.screenPoint(of: event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let resizeOrigin else { super.mouseDragged(with: event); return }
        let point = DockBarController.screenPoint(of: event)
        let translation = CGPoint(x: point.x - resizeOrigin.x, y: point.y - resizeOrigin.y)
        if !isResizing {
            guard abs(position == .bottom ? translation.y : translation.x) > 2 else { return }
            isResizing = true; resizeSawButton = false
            onResize?(.began)
        }
        onResize?(.moved(translation))
    }

    override func mouseUp(with event: NSEvent) {
        guard resizeOrigin != nil else { super.mouseUp(with: event); return }
        endResize()
    }

    private func endResize() {
        resizeOrigin = nil
        guard isResizing else { return }
        isResizing = false
        onResize?(.ended)
    }

    var needsContinuousFrames: Bool {
        isResizing || observedMenu == nil && (isDragging || !launching.isEmpty || !arriving.isEmpty || anticipatedMinimizationUntil != nil) || settle != nil || ghostHideFrames > 0
    }

    func anticipateMinimization() {
        guard !isDragging else { return }
        anticipatedMinimizationUntil = ProcessInfo.processInfo.systemUptime + 0.75
        onNeedsFrames?()
    }
    var interactionSummary: [String: Any] {
        ["hot": hotID ?? "",
         "pressed": pressedID ?? "", "activeGroup": activeGroupID ?? "", "menuOpen": observedMenu != nil,
         "retainedSnapshot": menuSnapshot != nil || mergeSnapshot != nil || activeGroupSnapshot != nil, "dragging": isDragging]
    }
    var hasHoverAppearance: Bool { hotID != nil || activeGroupID != nil }

    func setScreenClip(_ rect: CGRect) {
        guard rect != lastClip || bounds != lastClipBounds else { return }
        lastClip = rect
        lastClipBounds = bounds
        if !bounds.isEmpty, !rect.isNull, !rect.isEmpty, rect.insetBy(dx: -0.5, dy: -0.5).contains(bounds) {
            if layer?.mask != nil { layer?.mask = nil }
            return
        }
        if layer?.mask == nil { layer?.mask = CAShapeLayer() }
        if let mask = layer?.mask as? CAShapeLayer {
            mask.frame = bounds
            mask.path = CGPath(rect: rect.isNull || rect.isEmpty ? .zero : rect, transform: nil)
        }
    }

    func advance(time: TimeInterval, delta: TimeInterval, pointer screenPoint: CGPoint) -> Bool {
        guard let window else { return false }
        launching = launching.filter { time < $0.value }
        pointer = convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        // 状态自愈：按键已松开、菜单未真正打开时，不能让旧状态冻结放大和提示。
        if pressedPointer != nil, sourceID == nil, NSEvent.pressedMouseButtons & 0b11 == 0 { pressedID = nil; pressedPointer = nil }
        // targetTimestamp 可指向下一显示帧，只能驱动画面插值；拖叠按真实时间算指针速度。
        let interactionTime = ProcessInfo.processInfo.systemUptime
        if isResizing {
            // 松手事件丢了（例如切换桌面）也要结束。
            if NSEvent.pressedMouseButtons & 1 != 0 { resizeSawButton = true } else if resizeSawButton { endResize() }
        }
        if let until = anticipatedMinimizationUntil, interactionTime >= until { anticipatedMinimizationUntil = nil }
        if ghostHideFrames > 0 {
            ghostHideFrames -= 1
            if ghostHideFrames == 0 { ghostPanel?.orderOut(nil) }
        }
        for (id, until) in arriving where interactionTime >= until {
            arriving.removeValue(forKey: id)
            if sourceID != id, icons[id]?.alphaValue != 1 { icons[id]?.alphaValue = 1 }
        }
        if sourceID != nil {
            dragPoint = pointer
            updateIntent(at: pointer, time: interactionTime)
            moveGhost(screenPoint)
            if NSEvent.pressedMouseButtons & 1 != 0 { hardwareDragObservedDown = true }
            else if hardwareDragObservedDown, interactionTime - lastDragEvent > 0.08 { finishDrag(at: pointer, cancelled: false) }
        } else if externalDrag { updateIntent(at: dragPoint, time: interactionTime) }
        let inside = containsBarPoint(screenPoint)
        let hot = activeGroupID ?? (inside && !isResizing && !separatorContains(pointer) ? DockMotionLayout.hitTest(pointer, frames: presented, orderedIDs: items.map(\.id), expansion: 5) : nil)
        hotID = hot
        let hovered = isDragging || observedMenu != nil || activeGroupID != nil ? nil : hot
        if hovered != reportedHover { reportedHover = hovered; Self.onHoverChanged?(hovered) }
        var magnificationPointer: CGPoint?
        // 拖分隔线时整条栏不放大，尺寸变化直接跟手。
        if !isDragging, !isResizing {
            if let pressedPointer { magnificationPointer = pressedPointer }
            else if inside { magnificationPointer = pointer }
            // 指针移到窗口预览上：应用栏保持刚才的放大，玻璃和图标都不挪。
            else if !menuClosing, grownPanel?.growthFollowsHover == true, panelScreenRect.contains(screenPoint) { magnificationPointer = lastMagnificationPointer }
        }
        // 原生实测：栏内位置立即跟手；放大程度在移入时约 120ms、移出时约 110ms 内缓入缓出。
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // 分组展开期间布局锁定在点击那一刻的放大快照（与右键菜单一致）；锁定的布局变了（如条目增减）就平滑过去。
        let groupSettling = activeGroupSnapshot != nil && !isDragging
        let target: CGFloat = magnificationPointer != nil ? 1 : 0
        if let magnificationPointer { lastMagnificationPointer = magnificationPointer }
        // 菜单开着、分组展开时放大量与布局一起冻结。否则指针移到菜单上时放大量照常衰减，关菜单那一帧布局按衰减后的放大量重算，
        // 图标先猛地缩小再长回来，看起来一闪（10-23 逐帧实测关菜单一帧内 62 → 57 点）。
        // 拖动期间布局用开始拖动时冻结的放大尺寸，放大量也保持不退；否则松手时从 0 重新放大，整条栏先缩一下再长回来
        // （12-20 逐帧记录：松手后底板先缩约 15 点、约 0.1 秒后长回）。
        if menuSnapshot != nil || activeGroupSnapshot != nil || isDragging {}
        else if reduce { magnifyAmount = target }
        else if target > magnifyAmount { magnifyAmount = min(1, magnifyAmount + CGFloat(delta / 0.12)) }
        else if target < magnifyAmount { magnifyAmount = max(0, magnifyAmount - CGFloat(delta / 0.11)) }
        let effective = magnifiedMetrics(magnifyAmount)
        let magnifying = magnifyAmount > 0 && !isDragging
        // 关菜单、收起分组后约 0.2 秒内从冻结的布局缓到当前目标（与指针移出栏时同样的缓动），不在一帧里跳过去；之后恢复放大即时跟手。
        let easingOutOfFreeze = layoutReleasedAt.map { interactionTime - $0 < 0.2 } ?? false
        if !easingOutOfFreeze { layoutReleasedAt = nil }
        if menuSettleFraction != nil { menuSettleFraction = reduce ? 1 : CGFloat(1 - exp(-delta / 0.045)) }
        let fraction: CGFloat = reduce || isResizing || (!easingOutOfFreeze && !groupSettling && (magnifying || target == 1)) ? 1 : CGFloat(1 - exp(-delta / 0.045))
        let geometryMoving = installSnapshot(pointer: magnifying ? lastMagnificationPointer : nil, fraction: fraction, time: time,
                                             metrics: magnifying ? effective : metrics)
            || (magnifyAmount > 0 && magnifyAmount < 1)
        let landed = advanceLanding(delta: delta)
        let menuMoving = advanceGrownMenu(delta: delta, reduceMotion: reduce) || landed
        for (id, view) in icons {
            // 分组展开后角标已显示在组内成员上，栏上的分组角标先隐去。
            view.badgeSuppressed = id == activeGroupID
            if mergeCommit?.target == id { view.setMerge(.landing) }
            else if mergeIntent.target == id { view.setMerge(.armed) }
            else { view.setMerge(.none) }
        }
        if isDragging {
            if panelDropTarget != nil {
                onHint?("松开加入分组", CGRect(x: screenPoint.x - 1, y: screenPoint.y + 30, width: 2, height: 2))
            } else if outsideForRemoval { onHint?("松开移出应用栏", screenRect(for: sourceID ?? "") ?? window.frame) }
            else if externalDrag, let targetID = externalTargetID, let item = items.first(where: { $0.id == targetID }),
                    !externalApps || isFileOperationTarget(targetID), let rect = screenRect(for: targetID) {
                onHint?(isFileOperationTarget(targetID) ? "松开移到“\(item.name)”" : "松开用“\(item.name)”打开", rect)
            }
            // 不对着图标：放下就是在应用栏上加一个入口。图标不让位，用文字说明。
            else if externalDrag, externalTargetID == nil, !externalApps {
                onHint?("松开添加到应用栏", CGRect(x: screenPoint.x - 1, y: screenPoint.y + 30, width: 2, height: 2))
            }
            // 拖到目标中央即长出文件夹底板并出这一条提示。
            else if let id = mergeIntent.target, let item = items.first(where: { $0.id == id }), let rect = screenRect(for: id) {
                onHint?(item.isGroup ? "松开加入分组" : "松开创建分组", rect)
            } else { onHint?(nil, .zero) }
        } else if observedMenu == nil, let hot, let item = items.first(where: { $0.id == hot }), let rect = screenRect(for: hot) {
            onHint?(item.name, rect)
        } else if let button = endTray.hovered, namesEndButton {
            // 只有图标的按钮，停上去写出名字。
            onHint?(button.title, window.convertToScreen(endTray.convert(button.frame, to: nil)))
        } else { onHint?(nil, .zero) }
        return geometryMoving || menuMoving || needsContinuousFrames
    }

    @discardableResult
    private func installSnapshot(pointer: CGPoint?, fraction: CGFloat, time: TimeInterval, metrics override: DockMotionMetrics? = nil) -> Bool {
        if activeGroupSnapshot != nil, activeGroupBounds != bounds { lockGroupLayout() }
        let now = ProcessInfo.processInfo.systemUptime
        let retained = menuSnapshot ?? mergeSnapshot ?? (isDragging ? nil : activeGroupSnapshot)
        let anticipatingSlot = sourceID == nil && !externalDrag && anticipatedMinimizationUntil != nil
        let effectiveGap = dragGap ?? (anticipatingSlot ? (items.firstIndex(where: { $0.id.hasPrefix("file:") || $0.id == "system:trash" }) ?? items.count) : nil)
        let snapshot = DockMotionLayout.snapshot(
            items: motion, in: bounds, position: position, metrics: override ?? metrics,
            pointer: pointer, retainedSnapshot: retained,
            draggedID: sourceID, insertionGap: effectiveGap,
            placeholderRegionAfter: dragGap == nil && anticipatingSlot,
            preservedSizes: dragSizes)
        // 菜单与合并快照需原地冻结；分组展开快照重算后（条目增减、拖动结束）平滑过去。
        let layoutFraction: CGFloat = retained == nil || (menuSnapshot == nil && mergeSnapshot == nil) ? fraction : (menuSnapshot != nil ? menuSettleFraction ?? 1 : 1)
        var moving = false
        // 松手落位：按从第一帧起经过的时间取减速曲线上的进度，起点是松手那一刻的位置，终点是当前布局。
        var settled: CGFloat?
        if let current = settle {
            if isDragging || retained != nil { settle = nil }
            else {
                // 每帧最多推进一帧（1/60 秒）的时间：松手后主线程忙、某帧来晚了，动画只是稍停，不会一下跳过一段。
                let elapsed = current.elapsed + (current.last.map { min(1.0 / 60, max(0, time - $0)) } ?? 0)
                settle?.last = time; settle?.elapsed = elapsed
                let progress = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : min(1, elapsed / Self.settleDuration)
                if progress >= 1 { settle = nil } else { settled = 1 - pow(1 - CGFloat(progress), 3) }
            }
        }
        if let settled, let current = settle {
            backdropRect = DockMotionLayout.interpolated(current.backdrop, toward: snapshot.background, fraction: settled)
            moving = true
        } else {
            backdropRect = backdropRect.isEmpty ? snapshot.background : DockMotionLayout.interpolated(backdropRect, toward: snapshot.background, fraction: layoutFraction)
            if frameDistance(backdropRect, snapshot.background) < 0.08 { backdropRect = snapshot.background } else { moving = true }
        }
        // 显示外框按像素对齐：布局算出的背景宽度不是整像素，边缘一列只盖住一半；原生的边缘是整像素（12-19 垫纯色实测）。
        // 命中测试和拖放判断仍用未对齐的 backdropRect。
        let alignedBackdrop = backingAlignedRect(backdropRect, options: .alignAllEdgesNearest)
        if backdrop.frame != alignedBackdrop { backdrop.frame = alignedBackdrop }
        separators = snapshot.separators
        placeholder = snapshot.placeholder
        for (id, rect) in snapshot.frames {
            var baseFrame: CGRect
            if let settled, let current = settle {
                baseFrame = DockMotionLayout.interpolated(current.start[id] ?? rect, toward: rect, fraction: settled)
                moving = true
            } else {
                baseFrame = DockMotionLayout.interpolated(layoutFrames[id] ?? rect, toward: rect, fraction: layoutFraction)
                if frameDistance(baseFrame, rect) < 0.08 { baseFrame = rect } else { moving = true }
            }
            layoutFrames[id] = baseFrame
            var frame = baseFrame
            if retained == nil, let until = launching[id], time < until, visualSettings.animateLaunching, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let phase = (until - time) * 8
                let lift = abs(sin(phase)) * min(12, metrics.iconSize * 0.25)
                switch position { case .bottom: frame.origin.y += lift; case .left: frame.origin.x += lift; case .right: frame.origin.x -= lift }
            }
            if let until = arriving[id], now < until, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let raw = max(0, min(1, 1 - CGFloat((until - now) / Self.arrivalDuration)))
                let inv = 1 - raw
                let eased = 1 - inv * inv * inv
                let scale = 0.52 + 0.48 * eased
                frame = frame.insetBy(dx: frame.width * (1 - scale) / 2, dy: frame.height * (1 - scale) / 2)
                let alpha = min(1, max(0.05, raw * 1.35))
                if let icon = icons[id], abs(icon.alphaValue - alpha) > 0.01 { icon.alphaValue = alpha }
                moving = true
            } else if sourceID != id, landingSource != id, !awaitingArtwork.contains(id), let icon = icons[id], icon.alphaValue != 1 {
                icon.alphaValue = 1
            }
            presented[id] = frame
            if let icon = icons[id], icon.frame != frame { icon.frame = frame }
        }
        if let sourceID, let source = icons[sourceID], source.alphaValue != 0 { source.alphaValue = 0 }
        if overlay.frame != bounds { overlay.frame = bounds }
        updateOverlay()
        return moving
    }

    private func frameDistance(_ a: CGRect, _ b: CGRect) -> CGFloat {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.width - b.width), abs(a.height - b.height))
    }

    func open(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), let rect = screenRect(for: id) else { return }
        if item.isGroup || (id.hasPrefix("file:") && item.acceptsFileDrops) { activeGroupID = id }
        if !item.isRunning, !item.isGroup, id.hasPrefix("app:"), visualSettings.animateLaunching { launching[id] = ProcessInfo.processInfo.systemUptime + 1.2 }
        onNeedsFrames?()
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        onOpen?(id, CGPoint(x: rect.midX, y: primaryHeight - rect.midY))
    }

    func releaseActiveGroup() {
        if activeGroupSnapshot != nil { layoutReleasedAt = ProcessInfo.processInfo.systemUptime }
        activeGroupID = nil; activeGroupSnapshot = nil; groupMagnification = nil; onNeedsFrames?()
    }
    /// 展开期间与右键菜单一样停在点击那一刻的放大状态，面板对准放大后的图标（与菜单从同一处弹出）；收起后再跟手。
    func retainGroupAnchor(_ id: String) {
        activeGroupID = id
        // 同一次展开会进来两次（应用栏与应用控制器各一次），只在换了分组时重新记录放大状态。
        if groupMagnification?.id != id {
            let resting = DockMotionLayout.snapshot(items: motion, in: bounds, position: position, metrics: metrics, pointer: nil).frames[id]
            let offset = lastMagnificationPointer.flatMap { point in resting.map { CGPoint(x: point.x - $0.midX, y: point.y - $0.midY) } }
            groupMagnification = (id, isDragging ? 0 : magnifyAmount, offset)
        }
        lockGroupLayout()
        layoutFrames = presented
        onNeedsFrames?()
    }
    /// 按冻结的放大量与指针相对图标的位置重算：应用栏条目或尺寸变了，放大中心仍落在展开的这个图标上。
    private func lockGroupLayout() {
        var locked = metrics
        var pointer: CGPoint?
        if let frozen = groupMagnification, frozen.amount > 0, let offset = frozen.offset,
           let resting = DockMotionLayout.snapshot(items: motion, in: bounds, position: position, metrics: metrics, pointer: nil).frames[frozen.id] {
            locked = magnifiedMetrics(frozen.amount)
            pointer = CGPoint(x: resting.midX + offset.x, y: resting.midY + offset.y)
        }
        activeGroupSnapshot = DockMotionLayout.snapshot(items: motion, in: bounds, position: position, metrics: locked, pointer: pointer)
        activeGroupBounds = bounds
    }
    private func magnifiedMetrics(_ amount: CGFloat) -> DockMotionMetrics {
        let eased = amount * amount * (3 - 2 * amount)
        var magnified = metrics
        magnified.maximumIconSize = metrics.iconSize + (metrics.maximumIconSize - metrics.iconSize) * eased
        return magnified
    }
    func press(_ id: String, point: CGPoint) { pressedID = id; pressedPointer = point; onNeedsFrames?() }
    func releasePress() { pressedID = nil; pressedPointer = nil; onNeedsFrames?() }

    /// 只在栏内拖动期间收到按键：Esc 取消拖动。
    override func keyDown(with event: NSEvent) {
        guard event.keyCode == 53, isDragging else { super.keyDown(with: event); return }
        cancelInteraction()
        onNeedsFrames?()
    }

    func beginDrag(_ icon: DockMotionIcon, event: NSEvent, originalPoint: CGPoint, originalFrame: CGRect) {
        guard sourceID == nil, canMove(icon.item.id), presented[icon.item.id] != nil, let window else { return }
        dragSizes = layoutFrames.mapValues(\.width)
        mergeSnapshot = nil
        sourceID = icon.item.id; isDragging = true; externalDrag = false; settle = nil; ghostHideFrames = 0
        dragGap = items.firstIndex(where: { $0.id == icon.item.id }) ?? 0
        dragGhostSize = originalFrame.size; dragStarted = ProcessInfo.processInfo.systemUptime
        lastDragEvent = dragStarted
        hardwareDragObservedDown = NSEvent.pressedMouseButtons & 1 != 0
        grabOffset = CGPoint(x: originalPoint.x - originalFrame.minX, y: originalPoint.y - originalFrame.minY)
        releasePress()
        dragPoint = convert(event.locationInWindow, from: nil)
        mergeIntent.reset(); outsideForRemoval = false
        makeGhost(icon.item.icon)
        onDragState?(true, true)
        moveGhost(window.convertPoint(toScreen: event.locationInWindow))
        updateIntent(at: dragPoint, time: dragStarted)
    }

    func moveDrag(_ event: NSEvent) {
        guard sourceID != nil, let window else { return }
        lastDragEvent = ProcessInfo.processInfo.systemUptime
        dragPoint = convert(event.locationInWindow, from: nil)
        updateIntent(at: dragPoint, time: ProcessInfo.processInfo.systemUptime)
        moveGhost(window.convertPoint(toScreen: event.locationInWindow))
    }

    private func updateIntent(at point: CGPoint, time: TimeInterval) {
        dragPoint = point
        // 分组面板展开时，把应用拖到面板上即加入该分组；面板在栏上方，不能按“拖离栏”当作移出。
        if let sourceID, sourceID.hasPrefix("app:"), let window, let target = Self.openGroupTarget?() {
            let screenPoint = window.convertPoint(toScreen: convert(point, to: nil))
            if target.frame.contains(screenPoint) {
                panelDropTarget = target.id
                outsideForRemoval = false
                mergeIntent.reset(); mergeSnapshot = nil
                Self.previewGroupIncoming?(screenPoint)
                return
            }
        }
        if panelDropTarget != nil { panelDropTarget = nil; Self.previewGroupIncoming?(nil) }
        outsideForRemoval = sourceID != nil && DockMotionLayout.distanceOutside(point, rect: backdropRect) >= 80 && time - dragStarted >= 0.25
        let targetFrames = mergeSnapshot?.frames ?? presented
        let target = outsideForRemoval || externalDrag && !externalApps ? nil : DockMotionLayout.mergeTarget(point: point, items: motion, frames: targetFrames, excluding: sourceID, previousCandidate: mergeIntent.target)
        let previousCandidate = mergeIntent.target
        mergeIntent.update(target: target, point: point, time: time)
        if mergeIntent.target == nil { mergeSnapshot = nil }
        else if previousCandidate != mergeIntent.target || mergeSnapshot == nil {
            // 进入目标中央时锁住用户实际看见的目标，避免插入占位继续把目标推走。
            mergeSnapshot = currentSnapshot(excluding: sourceID)
        }
        if externalDrag, !externalApps || isOverFileSection(point) {
            // 文件是放进图标里的，图标不让位；App 拖到右侧的收纳栏、文件夹、废纸篓上也一样。
            dragGap = nil
        } else if mergeIntent.target == nil {
            let candidateGap = DockMotionLayout.insertionGap(point: point, items: motion, frames: presented, position: position, excluding: sourceID)
            let firstFile = items.firstIndex(where: { $0.section == .files }) ?? items.count
            let firstMovable = items.first?.id == Self.finderID ? 1 : 0
            if sourceID?.hasPrefix("module:") == true {
                // 小组件可以放到 App 之间，也可以放回分隔线右侧。
                dragGap = max(firstMovable, min(items.count, candidateGap))
            } else if sourceID.flatMap({ id in items.first(where: { $0.id == id }) })?.section == .files {
                dragGap = max(firstFile, min(items.count, candidateGap))
            } else { dragGap = max(firstMovable, min(firstFile, candidateGap)) }
        }
    }

    /// 指针正对着右侧（文件、小组件、废纸篓）的某个图标。
    private func isOverFileSection(_ point: CGPoint) -> Bool {
        guard let id = externalHit(point) else { return false }
        return items.first(where: { $0.id == id })?.section == .files
    }
    /// 从外面拖来的东西正对着哪个图标：图标上下的留白和图标之间的窄缝也算，免得擦着边时时有时无。
    private func externalHit(_ point: CGPoint) -> String? {
        DockMotionLayout.columnHit(point, frames: presented, orderedIDs: items.map(\.id), bar: backdropRect, position: position, gap: metrics.gap)
    }

    func finishDrag(at point: CGPoint, cancelled: Bool) {
        guard let source = sourceID else { return }
        if !cancelled { updateIntent(at: point, time: ProcessInfo.processInfo.systemUptime) }
        let target = mergeIntent.target
        let panelTarget = panelDropTarget
        panelDropTarget = nil
        let gap = dragGap ?? 0
        let remove = outsideForRemoval
        let inside = DockMotionLayout.distanceOutside(point, rect: backdropRect) < 35
        let landing = !cancelled && (panelTarget != nil || (!remove && inside && target != nil))
        // 排到新位置、取消或松在栏外附近（不移出）时，图标从浮动图标所在处滑进它的位置，和原生 Dock 一样落回去。
        var settleFrom: CGRect?
        if !landing, cancelled || !remove, let ghostPanel, ghostPanel.isVisible, let window {
            var frame = convert(window.convertFromScreen(ghostPanel.frame), from: nil)
            frame.origin.x = min(max(frame.minX, bounds.minX), bounds.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, bounds.minY), bounds.maxY - frame.height)
            settleFrom = frame
        }
        sourceID = nil; isDragging = false; outsideForRemoval = false; dragGap = nil
        dragSizes.removeAll()
        mergeIntent.reset()
        if !landing {
            mergeSnapshot = nil
            if settleFrom == nil {
                ghostPanel?.orderOut(nil)
                icons[source]?.alphaValue = 1
            }
        }
        defer {
            if let settleFrom {
                // 新顺序已经装好（重排是同步的）：图标从浮动图标处出发，和其余图标一起滑到新布局。
                var start = layoutFrames
                start[source] = settleFrom
                layoutFrames[source] = settleFrom
                settle = (start, backdropRect, nil, 0)
                ghostHideFrames = 2
                onNeedsFrames?()
            }
        }
        onHint?(nil, .zero)
        onDragState?(true, false)
        onNeedsFrames?()
        guard !cancelled else {
            if panelTarget != nil { Self.previewGroupIncoming?(nil) }
            return
        }
        if let panelTarget { landInGroupPanel(source: source, target: panelTarget) }
        else if remove { onRemove?(source) }
        else if landing, let target { landMerge(source: source, target: target) }
        else if inside { onReorder?(source, gap) }
    }

    /// 正飞进分组面板的图标：到位之前原位保持隐藏。
    private var landingSource: String?

    /// 拖进展开的分组面板：拖动图标飞进面板让出的空位，到位后再加入分组，新成员就出现在这个位置。
    private func landInGroupPanel(source: String, target: String) {
        guard let ghostPanel, ghostPanel.isVisible, let landing = Self.groupIncomingLanding?() else {
            ghostPanel?.orderOut(nil); mergeSnapshot = nil
            onMerge?(source, target)
            return
        }
        landingSource = source
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.22
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)
            ghostPanel.animator().setFrame(landing, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.landingSource = nil
                self.mergeSnapshot = nil
                self.onMerge?(source, target)
                ghostPanel.orderOut(nil)
                self.icons[source]?.alphaValue = 1
                self.onNeedsFrames?()
            }
        })
    }

    /// iPhone 式落入：拖动图标边缩小边飞进目标的空格，到位后再真正合并，新分组图标与动画终点重合。
    /// 飞行期间布局保持进入目标时冻结的快照，源图标保持隐藏，避免它先回到原位又被移除。
    private func landMerge(source: String, target: String) {
        guard let icon = icons[target], let ghostPanel, let window, ghostPanel.isVisible else {
            ghostPanel?.orderOut(nil); mergeSnapshot = nil
            onMerge?(source, target)
            return
        }
        mergeCommit = (source, target)
        icon.setMerge(.landing)
        let landing = window.convertToScreen(icon.convert(icon.mergeLandingRect, to: nil))
        let sourceImage = icons[source]?.bitmap
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.24
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0, 0.2, 1)
            ghostPanel.animator().setFrame(landing, display: true)
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                icon.landSource(sourceImage)
                ghostPanel.orderOut(nil)
                self.mergeCommit = nil
                self.mergeSnapshot = nil
                self.onMerge?(source, target)
                // 合并成功时源图标已随刷新移除；没合并成（例如不允许分组）时把它显示回来。
                self.icons[source]?.alphaValue = 1
                self.onNeedsFrames?()
            }
        })
    }

    func cancelInteraction() {
        if sourceID != nil { finishDrag(at: localPointer, cancelled: true) }
        else if externalDrag { endExternal() }
    }

    override func cancelOperation(_ sender: Any?) { cancelInteraction() }

    private func makeGhost(_ image: NSImage) {
        if ghostPanel == nil {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .popUpMenu; panel.isOpaque = false; panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true; panel.hasShadow = true; panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let view = DockMotionGhost(); panel.contentView = view
            ghostPanel = panel; ghostView = view
        }
        ghostView?.image = image
        ghostPanel?.setContentSize(dragGhostSize)
        if window?.isVisible == true { ghostPanel?.orderFrontRegardless() }
    }

    private func moveGhost(_ screenPoint: CGPoint) {
        ghostView?.removing = outsideForRemoval
        // 各屏独立桌面时，一扇窗口只在一块屏上显示：伸出屏幕边的那部分会被切掉，过半时整个跑到相邻的屏去。
        // 始终整个留在一块屏里；指针只是稍微越过屏幕边、松手仍算放在栏上时，留在应用栏这块屏。
        let origin = CGPoint(x: screenPoint.x - grabOffset.x, y: screenPoint.y - grabOffset.y)
        let own = window?.screen?.frame
        let screen = own.flatMap { DockMotionLayout.distanceOutside(screenPoint, rect: $0) < 35 ? $0 : nil }
            ?? NSScreen.screens.first { NSMouseInRect(screenPoint, $0.frame, false) }?.frame ?? own
        ghostPanel?.setFrameOrigin(DockMotionLayout.dragImageOrigin(origin, size: dragGhostSize, screen: screen))
    }

    /// 栏的空白处（右键、Control 点按）：菜单从点的位置长出来；长不出来时（左右应用栏等）交给系统弹出。
    override func menu(for event: NSEvent) -> NSMenu? {
        let id = "system:settings"
        var sliding = false
        if let open = grownMenu, !menuClosing {
            if open.id == id { closeGrownMenu(); return nil }
            finishGrownSession(open)
            sliding = true
        }
        blankCenter = convert(event.locationInWindow, from: nil).x
        guard let menu = makeMenu(id: id) else { closeGrownMenu(); return nil }
        canGrowCurrent = canGrow(menu)
        if canGrowCurrent { presentGrownMenu(menu, for: id, sliding: sliding); return nil }
        if sliding { menuClosing = true; beginClosingMotion() }
        return menu
    }
    override func rightMouseDragged(with event: NSEvent) { _ = trackMenuPress(at: NSEvent.mouseLocation) }
    override func rightMouseUp(with event: NSEvent) { if !releaseMenuPress(at: NSEvent.mouseLocation) { super.rightMouseUp(with: event) } }
    func makeMenu(id: String) -> NSMenu? {
        canGrowCurrent = false
        let menu = onContext?(id)
        forwardedMenuDelegate = menu?.delegate
        menu?.delegate = self
        return menu
    }
    /// 悬停的条目变了（nil 为离开或正在拖动、开菜单、展开分组），窗口预览据此弹出。由应用控制器设置。
    static var onHoverChanged: ((String?) -> Void)?
    /// 当前展开的分组面板（分组条目 ID 与面板屏幕坐标）；拖到面板上松开即加入该分组。由应用控制器设置。
    static var openGroupTarget: (() -> (id: String, frame: CGRect)?)?
    /// 拖到展开的分组面板上时，让面板按指针位置让出空位（nil 表示离开面板）。由应用控制器设置。
    static var previewGroupIncoming: ((CGPoint?) -> Void)?
    /// 面板里让出的空位（屏幕坐标），松开时拖动图标飞进这里。
    static var groupIncomingLanding: (() -> CGRect?)?
    private var panelDropTarget: String?
    /// 松开建组后拖动图标正飞入目标格；期间布局保持进入目标时冻结的样子。
    private var mergeCommit: (source: String, target: String)?

    /// 右键时直接展开面板、不弹菜单的条目（废纸篓）；返回 true 表示已处理。由应用控制器设置。
    static var opensPanelInsteadOfMenu: ((String) -> Bool)?
    /// 指针停在小组件上滚动（声音调音量）。由应用控制器设置。
    static var scrolledModule: ((String, Double) -> Void)?

    func showMenu(for id: String) { presentMenu(for: id) }

    /// 与原生 Dock 一致：菜单出现在图标外侧（底部 Dock 时在图标上方），带箭头指向图标（见 DockMenuPopover）。
    private func presentMenu(for id: String) {
        if Self.opensPanelInsteadOfMenu?(id) == true { closeGrownMenu(); return }
        // 再次右键同一个图标收起菜单；换一个图标时玻璃直接滑过去。
        var sliding = false
        if let open = grownMenu, !menuClosing {
            if open.id == id { closeGrownMenu(); return }
            finishGrownSession(open)
            sliding = true
        }
        guard let menu = makeMenu(id: id), let icon = icons[id] else { closeGrownMenu(); return }
        canGrowCurrent = canGrow(menu)
        if canGrowCurrent { presentGrownMenu(menu, for: id, sliding: sliding); return }
        if sliding { menuClosing = true; beginClosingMotion() }
        let bounds = icon.bounds
        // 箭头尖端落在矩形边上；向外放 3 点，尖端离图标约 3 点。
        let rect: CGRect, edge: NSRectEdge
        switch position {
        case .bottom: rect = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height + 3); edge = .maxY
        case .left: rect = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width + 3, height: bounds.height); edge = .maxX
        case .right: rect = CGRect(x: bounds.minX - 3, y: bounds.minY, width: bounds.width + 3, height: bounds.height); edge = .minX
        }
        // 本视图是菜单的委托，打开、关闭由 DockMenuPopover 照系统菜单的方式通知。
        let byPress = NSEvent.pressedMouseButtons != 0
        DockMenuPopover.shared.show(menu, from: icon, rect: rect, edge: edge, byPress: byPress, keyboard: false)
    }
    // MARK: 从玻璃里长出的菜单

    private func openMenuContains(_ point: CGPoint) -> Bool { !menuClosing && grownMenu?.contains(point) == true }

    /// 只有底部应用栏的自建玻璃能长出菜单；太高或比应用栏还宽的菜单仍用系统菜单。
    private func canGrow(_ menu: NSMenu) -> Bool {
        guard position == .bottom, backdrop is DockGlassBackdropView, menu.numberOfItems > 0,
              let window, window.isVisible, let screen = window.screen else { return false }
        let probe = DockGrownMenu(id: "", menu: menu), full = probe.fullSize
        return probe.size.width + 8 <= backdropRect.width && full.width + 60 < screen.frame.width && full.height + 120 < screen.frame.height
    }

    private func presentGrownMenu(_ menu: NSMenu, for id: String, sliding: Bool) {
        let previous = grownMenu
        let idle = previous == nil && grownPanel == nil
        evictPanel()
        menuWillOpen(menu)
        if sliding {
            // 指针已在新图标上：放大跟着换过去。
            var restingPointer = pointer
            if let frame = presented[id], !frame.insetBy(dx: -4, dy: -8).contains(pointer) { restingPointer = CGPoint(x: frame.midX, y: frame.midY) }
            menuSnapshot = DockMotionLayout.snapshot(items: motion, in: bounds, position: position, metrics: magnifiedMetrics(magnifyAmount), pointer: magnifyAmount > 0 ? restingPointer : nil)
            menuSettleFraction = 0
        }
        let grown = DockGrownMenu(id: id, menu: menu)
        grown.onActivate = { [weak self, weak grown] item in
            guard let self, let grown, self.grownMenu === grown, !self.menuClosing, !grown.performKeepingOpen(item) else { return }
            self.closeGrownMenu()
            DockGrownMenu.perform(item)
        }
        grown.onResize = { [weak self, weak grown] in
            guard let self, self.grownMenu === grown else { return }
            self.reserveMenuHeadroom(); self.onNeedsFrames?()
        }
        (menu as? ShelfApplicationMenu)?.onItemsChanged = { [weak self, weak grown] in
            guard let self, let grown, self.grownMenu === grown, !self.menuClosing else { return }
            grown.reload(); self.reserveMenuHeadroom(); self.onNeedsFrames?()
        }
        previous?.clip.removeFromSuperview()
        grownMenu = grown; menuClosing = false
        Self.surfaceWithMenu = self
        addSubview(grown.clip)
        openGrowth(from: growthCenter(id) ?? backdropRect.midX, idle: idle)
        motionGrowth.resize(to: grownTarget(grown).height)
        reserveMenuHeadroom()
        installMenuMonitors()
        setAccessibilityChildren(items.compactMap { icons[$0.id] } + [grown.clip.subviews.first].compactMap { $0 })
        onNeedsFrames?()
    }

    /// 玻璃对准的图标中线。图标在玻璃收起途中没了（退出没固定的应用）就用它最后的位置，不往应用栏中间滑。
    private func growthCenter(_ id: String) -> CGFloat? {
        if id == "system:settings" { return blankCenter }
        return presented[id]?.midX ?? departedGrowth.flatMap { $0.id == id ? $0.midX : nil }
    }

    /// 内容正对图标；两端的图标上伸出应用栏端头，免得看着像旁边图标的，应用栏的玻璃跟着加宽，连成一整块。
    /// 离端头 20 点左右以内就与端头对齐，不留小豁口；屏幕边上伸到放得下为止。
    private func growthMinX(_ wanted: CGFloat, width: CGFloat) -> CGFloat {
        let bar = backdrop.frame
        func inset(_ gap: CGFloat, room: CGFloat) -> CGFloat {
            if gap > 20 { return gap }
            return gap > -22 ? 0 : max(-max(0, room), gap)
        }
        let left = wanted - bar.minX, right = bar.maxX - wanted - width
        if left <= right { return bar.minX + inset(left, room: bar.minX - bounds.minX - 8) }
        return bar.maxX - width - inset(right, room: bounds.maxX - bar.maxX - 8)
    }

    /// 面板停稳后伸出端头多出来的那一截；没伸出时为 nil。
    private func endSlot(minX: CGFloat, maxX: CGFloat) -> CGRect? {
        let bar = backdrop.frame, left = bar.minX - minX, right = maxX - bar.maxX
        guard max(left, right) > 0 else { return nil }
        return CGRect(x: left > right ? minX : bar.maxX, y: bar.minY, width: max(left, right), height: bar.height)
    }
    private static func endRoom(_ buttons: [GlassOptionButton]) -> CGFloat { DockEndTray.width(of: buttons) + DockEndTray.margin * 2 - 4 }

    /// 这么宽的面板停稳后，端头外的留白放不放得下这些按钮。
    func hasEndRoom(for buttons: [GlassOptionButton], id: String, width: CGFloat) -> Bool {
        guard !buttons.isEmpty, let center = growthCenter(id) else { return false }
        let width = min(width, backdrop.frame.width), minX = growthMinX(center - width / 2, width: width)
        return (endSlot(minX: minX, maxX: minX + width)?.width ?? 0) >= Self.endRoom(buttons)
    }

    /// 菜单要多宽，端头外才放得下它的按钮；屏幕边上放不下时为 0。
    private func endWidth(_ menu: DockGrownMenu) -> CGFloat {
        let buttons = menu.endButtons
        guard !buttons.isEmpty, let center = growthCenter(menu.id) else { return 0 }
        let bar = backdrop.frame, edge = min(center - bar.minX, bar.maxX - center)
        let width = ceil((edge + Self.endRoom(buttons)) * 2)
        return width <= 420 && hasEndRoom(for: buttons, id: menu.id, width: width) ? width : 0
    }

    /// 每帧把按钮放进加宽的那一截；放不下、没有按钮时撤掉。
    private func placeEndTray(_ buttons: [GlassOptionButton], minX: CGFloat, maxX: CGFloat, column: CGRect) {
        let bar = backdrop.frame, slot = endSlot(minX: minX, maxX: maxX)
        let shown = slot.map { $0.minX < bar.minX ? CGRect(x: column.minX, y: bar.minY, width: max(0, bar.minX - column.minX), height: bar.height)
            : CGRect(x: bar.maxX, y: bar.minY, width: max(0, column.maxX - bar.maxX), height: bar.height) } ?? .zero
        // 悬停出来的预览开着时，指针移到那一截上仍算离开应用栏。
        widened = grownPanel?.growthFollowsHover == true ? .zero : shown
        guard let slot, !buttons.isEmpty, slot.width >= Self.endRoom(buttons) else { removeEndTray(); return }
        if endTray.superview !== self {
            addSubview(endTray)
            setAccessibilityChildren((accessibilityChildren() ?? []) + buttons)
        }
        // 图标四周本来就空着几点，按看得见的留白居中。
        let inset = (bar.height - metrics.iconSize) / 4
        let seen = CGRect(x: slot.minX < bar.minX ? slot.minX : slot.minX - inset, y: slot.minY, width: slot.width + inset, height: slot.height)
        let covered = slot.width > 0 ? min(1, max(0, shown.width / slot.width * 2 - 1)) : 1
        endTray.place(buttons, slot: seen, visible: slot.minX < bar.minX ? CGRect(x: shown.minX, y: shown.minY, width: shown.width + inset, height: shown.height)
                      : CGRect(x: shown.minX - inset, y: shown.minY, width: shown.width + inset, height: shown.height), alpha: growthAlpha * covered)
    }

    private func removeEndTray() {
        guard endTray.superview === self else { return }
        endTray.hover(at: nil); endTray.removeFromSuperview()
    }

    var namesEndButton: Bool { endTray.hovered?.isSymbol == true }

    func hoverEndTray(at screenPoint: CGPoint) {
        guard endTray.superview === self, let window else { return }
        let old = endTray.hovered
        endTray.hover(at: menuClosing ? nil : convert(window.convertPoint(fromScreen: screenPoint), from: nil))
        if old !== endTray.hovered { onNeedsFrames?() }
    }

    /// 停稳后的位置：以图标为中心，见 growthMinX。
    private func grownTarget(_ menu: DockGrownMenu) -> (minX: CGFloat, maxX: CGFloat, height: CGFloat, foot: CGFloat, main: ClosedRange<CGFloat>, side: CGFloat?) {
        if !menuClosing { menu.minimumWidth = endWidth(menu) }
        let bar = backdrop.frame, width = min(menu.size.width, bar.width)
        let center = growthCenter(menu.id) ?? bar.midX, scale = window?.backingScaleFactor ?? 2
        let minX = growthMinX(((center - width / 2) * scale).rounded() / scale, width: width)
        // 放大的图标会高出应用栏上沿，菜单最后一行从图标上方开始。
        let icons = presented.values.filter { $0.maxX > minX && $0.minX < minX + width }.map(\.maxY).max() ?? bar.maxY
        let foot = max(DockGrownMenu.padding, (icons - bar.maxY + 6).rounded())
        let maxX = minX + width, side = menu.sideWidth
        guard side > 0 else { return (minX, maxX, menu.size.height + DockGrownMenu.padding + foot, foot, minX...maxX, nil) }
        // 子项向右展开，菜单本身不动；右边屏幕放不下才向左。离端头很近时加宽到与端头对齐（同 growthMinX）。
        func extra(_ gap: CGFloat) -> CGFloat { gap >= 0 && gap < 20 ? gap : 0 }
        let rightExtra = extra(bar.maxX - maxX - side), leftExtra = extra(minX - side - bar.minX)
        let left = maxX + side + rightExtra > bounds.maxX - 8 && minX - side - leftExtra >= bounds.minX + 8
        let added = left ? leftExtra : rightExtra
        let from = left ? minX - side - added : minX, to = left ? maxX : maxX + side + added
        menu.placeSide(left: left, extra: added)
        return (from, to, menu.fullColumnHeight + DockGrownMenu.padding + foot, foot, minX...maxX, menu.sideHeight.map { $0 + foot })
    }

    private func reserveMenuHeadroom() {
        guard let menu = grownMenu else { return }
        reserveHeadroom(menu.fullColumnHeight + 60)
    }

    /// 多留一点给弹簧过冲；按 40 点一档取整，内容增减一两行时不用再改窗口。开着时只加不减：玻璃正从更高处滑下来，窗口先变矮会切掉它。
    private func reserveHeadroom(_ height: CGFloat) {
        let top = backdropRect.maxY + height * DockGlassMotion.headroom
        reservedHeadroom = max(reservedHeadroom, ceil(max(0, top - bounds.height) / 40) * 40)
        onMenuHeadroom?(reservedHeadroom)
    }

    /// 玻璃从图标上方鼓起；已经有一块时从它现在的位置接着变。
    private func openGrowth(from center: CGFloat, idle: Bool, fresh: Bool = true) {
        // 换成别的菜单或面板时，台阶往上补齐，不突然消失。
        if idle { sideStep = nil } else { sideStep?.height.stiffness = 700; sideStep?.height.damping = 53 }
        settleLanding()
        motionGrowth.open(center: center, idle: idle, fresh: fresh)
    }

    private func settleLanding() {
        guard landing != nil else { return }
        landing = nil
        (backdrop as? DockGlassBackdropView)?.dent = nil
    }

    /// 收到底后栏边弹的那一下。返回还在不在动。
    private func advanceLanding(delta: TimeInterval) -> Bool {
        guard landing != nil, let glass = backdrop as? DockGlassBackdropView else { return false }
        guard landing?.step(delta) == true else { settleLanding(); return true }
        glass.dent = landing
        return true
    }

    /// 推进一帧玻璃，返回此刻长出的部分；收完时返回 nil。
    private func stepGrowth(minX: CGFloat, maxX: CGFloat, height: CGFloat, glass: DockGlassBackdropView,
                            main: ClosedRange<CGFloat>? = nil, side: CGFloat? = nil,
                            delta: TimeInterval, reduceMotion: Bool) -> (column: CGRect, radius: CGFloat)? {
        let bar = glass.frame
        guard motionGrowth.step(minX: minX, maxX: maxX, height: height, closing: menuClosing, straight: side != nil || sideStep != nil,
                                delta: delta, reduceMotion: reduceMotion) else {
            if !reduceMotion {
                landing = DockGlassDent(minX: max(0, minX - bar.minX), maxX: min(bar.width, maxX - bar.minX), barWidth: bar.width,
                                        corner: glass.cornerRadius * 1.6, speed: -motionGrowth.height.velocity)
            }
            return nil
        }
        let current = max(0, motionGrowth.height.value)
        // 从伸出端头的样子收回来时也一路滑回，不跳。
        let left = minX < bar.minX || motionGrowth.left.value < bar.minX - 8
            ? max(bounds.minX, bar.minX - DockGlassMotion.overhang(bar.minX - motionGrowth.left.value, height: current, full: height)) : max(bar.minX, motionGrowth.left.value)
        let far = max(left + 20, motionGrowth.right.value)
        let right = maxX > bar.maxX || motionGrowth.right.value > bar.maxX + 8
            ? min(bounds.maxX, bar.maxX + DockGlassMotion.overhang(far - bar.maxX, height: current, full: height)) : min(bar.maxX, far)
        var growth = DockGlassGrowth(minX: left - bar.minX, maxX: right - bar.minX, height: current)
        stepSide(main: main, target: side, height: height, left: left, right: right, delta: delta, reduceMotion: reduceMotion)
        if let step = sideStep {
            let from = max(left, step.minX), to = min(right, step.maxX), low = min(current, max(1, step.height.value))
            if to - from > 44, current - low > 0.75 {
                growth.height = low
                growth.tower = .init(minX: from - bar.minX, maxX: to - bar.minX, height: current, opensRight: step.opensRight)
            }
        }
        if sideStep == nil { (growth.waistLeft, growth.waistRight) = motionGrowth.waist(in: bar.minX...bar.maxX) }
        glass.growth = growth
        let shape = DockGlassGrownShape(bar: glass.bounds, growth: growth)
        return (CGRect(x: left, y: bar.maxY, width: right - left, height: current), shape.towerRadius)
    }

    /// 子项那一段的高度：刚展开时直接就位（宽度还是零，看不出），换一组子项时滑过去；菜单换成别的内容时往上补齐。
    private func stepSide(main: ClosedRange<CGFloat>?, target: CGFloat?, height: CGFloat, left: CGFloat, right: CGFloat, delta: TimeInterval, reduceMotion: Bool) {
        if let main, let target {
            if sideStep == nil { sideStep = (.init(value: target, target: target), main.lowerBound, main.upperBound, motionGrowth.right.target > main.upperBound + 1) }
            sideStep?.height.target = target; sideStep?.height.stiffness = 462; sideStep?.height.damping = 34
            sideStep?.minX = main.lowerBound; sideStep?.maxX = main.upperBound; sideStep?.opensRight = motionGrowth.right.target > main.upperBound + 1
        }
        guard let step = sideStep else { return }
        let replaced = main.map { abs($0.lowerBound - step.minX) > 1 || abs($0.upperBound - step.maxX) > 1 } ?? true
        if target == nil, !menuClosing, replaced { sideStep?.height.target = height + 8 }
        if reduceMotion { sideStep?.height.jump(to: step.height.target) } else { sideStep?.height.step(delta) }
        guard target == nil, !menuClosing else { return }
        let folded = left >= step.minX - 0.5 && right <= step.maxX + 0.5
        if replaced ? (sideStep?.height.value ?? 0) >= motionGrowth.height.value : folded { sideStep = nil }
    }
    /// 内容此刻的不透明度。
    private var growthAlpha: CGFloat {
        let waist = sideStep == nil ? motionGrowth.waist(in: backdrop.frame.minX...backdrop.frame.maxX) : (0, 0)
        return motionGrowth.contentAlpha(waist: max(waist.0, waist.1))
    }
    private var growthSettled: Bool { motionGrowth.settled && motionGrowth.reveal >= 1 && sideStep?.height.settled != false }

    // MARK: 从玻璃里长出的面板

    /// 只有底部应用栏的自建玻璃能长出面板；比应用栏还宽的单独弹出。
    func canGrowPanel(width: CGFloat) -> Bool {
        position == .bottom && backdrop is DockGlassBackdropView && window?.isVisible == true && width + 8 <= backdropRect.width
    }

    /// 应用栏上方放得下多高的内容。
    var maximumGrowthHeight: CGFloat {
        guard let window, let screen = window.screen else { return 560 }
        let top = window.convertToScreen(convert(backdropRect, to: nil)).maxY
        return max(160, screen.visibleFrame.maxY - top - 40)
    }

    /// 长出面板；rides 表示接在已展开的分组上面。已经是它时只重新定位。
    func growPanel(_ panel: DockGrownOccupant, rides: Bool) {
        if rides, let base = grownPanel, base !== panel, !menuClosing {
            if let previous = grownRider, previous !== panel { previous.growthEnded(evicted: true) }
            if grownRider !== panel { riderReveal = 0 }
            grownRider = panel
            motionGrowth.rise()
        } else {
            let fresh = grownMenu != nil || grownPanel !== panel
            let idle = grownMenu == nil && grownPanel == nil
            if let open = grownMenu {
                if !menuClosing { finishGrownSession(open) }
                open.clip.removeFromSuperview(); grownMenu = nil
                setAccessibilityChildren(items.compactMap { icons[$0.id] })
            }
            if grownPanel !== panel { evictPanel() }
            grownPanel = panel; menuClosing = false
            openGrowth(from: presented[panel.growthID]?.midX ?? backdropRect.midX, idle: idle, fresh: fresh)
            if panel.growthFollowsHover { onHold?("preview", true) }
        }
        panelChanged(panel)
    }

    /// 内容的尺寸或对准的图标变了。
    func panelChanged(_ panel: DockGrownOccupant) {
        guard let base = grownPanel, panel === base || panel === grownRider else { return }
        if panel === base { panelPlace = base.growthFollowsHover ? measurePlace(base) : nil }
        if !menuClosing {
            let height = panelTarget(base).height
            motionGrowth.resize(to: height)
            reserveHeadroom(height + 8)
        }
        _ = advanceGrownPanel(delta: 0, reduceMotion: false)
        onNeedsFrames?()
    }

    /// 收起面板：玻璃缩回应用栏；接在分组上的预览只收自己那一截。
    func releasePanel(_ panel: DockGrownOccupant, animated: Bool) {
        if panel === grownRider { grownRider = nil; panel.growthEnded(evicted: true); onNeedsFrames?(); return }
        guard panel === grownPanel, !menuClosing || !animated else { return }
        dropRider()
        if panel.growthFollowsHover { onHold?("preview", false) }
        menuClosing = true
        if animated { beginClosingMotion() } else { removeGrownMenu() }
    }

    /// 应用栏要藏起来、换窗口或让开：菜单和面板都立即收掉。
    func dropGrowth() {
        closeGrownMenu(immediate: true)
        guard grownPanel != nil else { return }
        evictPanel(); removeGrownMenu()
    }

    private func dropRider() {
        guard let rider = grownRider else { return }
        grownRider = nil; rider.growthEnded(evicted: true)
    }

    private func evictPanel() {
        dropRider()
        guard let panel = grownPanel else { return }
        grownPanel = nil; panelPlace = nil
        if panel.growthFollowsHover, !menuClosing { onHold?("preview", false) }
        panel.growthEnded(evicted: true)
    }

    private func measurePlace(_ panel: DockGrownOccupant) -> PanelPlace {
        let bar = backdrop.frame, width = min(panel.growthSize.width, bar.width)
        let center = growthCenter(panel.growthID) ?? bar.midX, scale = window?.backingScaleFactor ?? 2
        let minX = growthMinX(((center - width / 2) * scale).rounded() / scale, width: width)
        let side: PanelPlace.Side = minX == bar.minX ? .left : (minX + width == bar.maxX ? .right : .free)
        // 放大的图标会高出应用栏上沿，内容从图标上方开始；预览出现后指针还会在图标上移动，多留一点。
        let icons = presented.values.filter { $0.maxX > minX && $0.minX < minX + width }.map(\.maxY).max() ?? bar.maxY
        return PanelPlace(side: side, minX: minX, foot: max(0, (icons - bar.maxY).rounded(.up)) + (panel.growthFollowsHover ? 3 : 0))
    }

    /// 停稳后的位置（本视图坐标）：玻璃的左右边与高度、内容和上面那截预览各自的矩形。
    private func panelTarget(_ panel: DockGrownOccupant) -> (minX: CGFloat, maxX: CGFloat, height: CGFloat, base: CGRect, rider: CGRect?) {
        let bar = backdrop.frame, place = panelPlace ?? measurePlace(panel)
        let width = min(panel.growthSize.width, bar.width)
        let x: CGFloat
        switch place.side {
        case .left: x = bar.minX
        case .right: x = bar.maxX - width
        case .free: x = place.minX
        }
        let base = CGRect(x: x, y: bar.maxY + place.foot, width: width, height: panel.growthSize.height)
        guard let grownRider else { return (base.minX, base.maxX, place.foot + base.height, base, nil) }
        let wide = min(grownRider.growthSize.width, bar.width)
        let left = wide > width ? min(base.minX, max(base.maxX - wide, growthMinX(base.midX - wide / 2, width: wide))) : base.midX - wide / 2
        let rider = CGRect(x: left, y: base.maxY, width: wide, height: grownRider.growthSize.height)
        return (min(base.minX, left), max(base.maxX, left + wide), place.foot + base.height + rider.height, base, rider)
    }

    private func advanceGrownPanel(delta: TimeInterval, reduceMotion: Bool) -> Bool {
        guard let panel = grownPanel, let window, let glass = backdrop as? DockGlassBackdropView else { return false }
        let target = panelTarget(panel)
        guard let (local, radius) = stepGrowth(minX: target.minX, maxX: target.maxX, height: target.height,
                                               glass: glass, delta: delta, reduceMotion: reduceMotion) else { removeGrownMenu(); return true }
        placeEndTray(panel.growthButtons, minX: target.minX, maxX: target.maxX, column: local)
        func onScreen(_ rect: CGRect) -> CGRect { window.convertToScreen(convert(rect, to: nil)) }
        let column = onScreen(local), settled = growthSettled && !menuClosing
        panelScreenRect = onScreen(CGRect(x: target.minX, y: local.minY, width: target.maxX - target.minX, height: target.height))
        var moving = panel.growthLayout(content: onScreen(target.base), column: column, radius: radius, closing: menuClosing, settled: settled, reveal: growthAlpha, delta: delta, reduceMotion: reduceMotion)
        if let grownRider, let rect = target.rider {
            // 玻璃长过它的一大半才显出来；收起时与下面的分组一起淡。
            let covered = (local.maxY - rect.minY) / max(1, rect.height)
            if reduceMotion { riderReveal = 1 } else if menuClosing { riderReveal = min(riderReveal, motionGrowth.reveal) }
            else if covered > 0.62 || riderReveal > 0 { riderReveal = min(1, riderReveal + CGFloat(delta / 0.16)) }
            moving = grownRider.growthLayout(content: onScreen(rect), column: column, radius: radius, closing: menuClosing, settled: settled, reveal: riderReveal, delta: delta, reduceMotion: reduceMotion) || moving || riderReveal < 1
        }
        return moving || !settled
    }

    private func advanceGrownMenu(delta: TimeInterval, reduceMotion: Bool) -> Bool {
        guard let menu = grownMenu, let glass = backdrop as? DockGlassBackdropView else { return advanceGrownPanel(delta: delta, reduceMotion: reduceMotion) }
        let target = grownTarget(menu)
        guard let (column, radius) = stepGrowth(minX: target.minX, maxX: target.maxX, height: target.height,
                                                glass: glass, main: target.main, side: target.side, delta: delta, reduceMotion: reduceMotion) else { removeGrownMenu(); return true }
        placeEndTray(menu.endButtons, minX: target.minX, maxX: target.maxX, column: column)
        let contentMoving = menu.place(column: column,
                                       target: CGRect(x: target.minX, y: column.minY, width: target.maxX - target.minX, height: target.height),
                                       foot: target.foot, sideReach: sideStep?.height.value, closing: menuClosing, reveal: growthAlpha, radius: radius, reduceMotion: reduceMotion)
        return contentMoving || menuClosing || !growthSettled
    }

    func hoverMenu(at screenPoint: CGPoint) {
        guard let menu = grownMenu, !menuClosing else { return }
        menu.hover(atScreenPoint: screenPoint)
    }

    /// 收起菜单：玻璃缩回应用栏。immediate 用于应用栏自己要藏起来或换窗口时。
    func closeGrownMenu(immediate: Bool = false) {
        guard let menu = grownMenu else { return }
        if !menuClosing {
            menuClosing = true
            finishGrownSession(menu)
            beginClosingMotion()
        }
        if immediate { removeGrownMenu() }
    }
    static func closeOpenMenu() { surfaceWithMenu?.closeGrownMenu() }

    private func beginClosingMotion() {
        motionGrowth.beginClosing()
        onNeedsFrames?()
    }

    /// 菜单不再接收操作：撤掉监听，按系统菜单的方式通知委托，放开冻结的布局。
    private func finishGrownSession(_ menu: DockGrownMenu) {
        for monitor in menuMonitors { NSEvent.removeMonitor(monitor) }
        menuMonitors = []
        menuKeyTap?.stop(); menuKeyTap = nil
        menuSettleFraction = nil
        (menu.menu as? ShelfApplicationMenu)?.onItemsChanged = nil
        menuDidClose(menu.menu)
    }

    private func removeGrownMenu() {
        removeEndTray(); widened = .zero
        grownMenu?.clip.removeFromSuperview()
        let panel = grownPanel
        grownMenu = nil; grownPanel = nil; panelPlace = nil; menuClosing = false; sideStep = nil
        (backdrop as? DockGlassBackdropView)?.growth = nil
        setAccessibilityChildren(items.compactMap { icons[$0.id] })
        reservedHeadroom = 0; panelScreenRect = .zero; departedGrowth = nil
        onMenuHeadroom?(0)
        panel?.growthEnded(evicted: false)
    }

    private func installMenuMonitors() {
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: clicks, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.closeGrownMenu() }
        }) { menuMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: clicks, handler: { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.grownMenu != nil, !self.menuClosing else { return false }
                guard event.window === self.window else { self.closeGrownMenu(); return false }
                let point = self.convert(event.locationInWindow, from: nil)
                if self.openMenuContains(point) { return false }
                // 留白里的按钮：收起菜单再执行，与菜单项相同。
                if event.type == .leftMouseDown, let button = self.endButton(at: point) {
                    self.closeGrownMenu(); button.sendAction(button.action, to: button.target); return true
                }
                // 右键点别的图标：玻璃滑过去。其余点击只收起菜单，不触发底下的图标。
                let opensMenu = event.type == .rightMouseDown || event.modifierFlags.contains(.control)
                if opensMenu, self.backdropRect.contains(point)
                    || DockMotionLayout.hitTest(point, frames: self.presented, orderedIDs: self.items.map(\.id)) != nil { return false }
                self.closeGrownMenu()
                return true
            }
            return consumed ? nil : event
        }) { menuMonitors.append(local) }
        menuKeyTap = DockMenuKeyTap(onKey: { [weak self] code, flags in
            guard let self, let menu = self.grownMenu, !self.menuClosing else { return false }
            switch menu.handleKey(code: code, command: flags.contains(.maskCommand) || flags.contains(.maskControl)) {
            case .handled: return true
            case .close: self.closeGrownMenu(); return true
            case .pass: self.closeGrownMenu(); return false
            }
        }, onFlags: { [weak self] flags in
            guard let self, let menu = self.grownMenu, !self.menuClosing else { return }
            menu.reload(option: flags.contains(.maskAlternate)); self.onNeedsFrames?()
        })
    }

    /// 按住右键（或长按）拖到菜单项上：跟随高亮，松开即选中。返回是否由长出的菜单处理。
    func trackMenuPress(at screenPoint: CGPoint) -> Bool {
        guard let menu = grownMenu, !menuClosing else { return false }
        menu.highlight(atScreenPoint: screenPoint); hoverEndTray(at: screenPoint); return true
    }
    func releaseMenuPress(at screenPoint: CGPoint) -> Bool {
        guard let menu = grownMenu, !menuClosing else { return false }
        if let window, let button = endButton(at: convert(window.convertPoint(fromScreen: screenPoint), from: nil)) {
            closeGrownMenu(); button.sendAction(button.action, to: button.target); return true
        }
        menu.release(atScreenPoint: screenPoint); return true
    }
    private func endButton(at point: CGPoint) -> GlassOptionButton? { endTray.superview === self ? endTray.button(at: point) : nil }
    /// 启动后先备好长出用的图和图层，第一次右键不用现做。
    func warmUpMenu() {
        AppLoginItems.refresh()
        if position == .bottom { (backdrop as? DockGlassBackdropView)?.warmUpGrowth() }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if !canGrowCurrent { MenuAppearance.animateOpeningMenu() }
        observedMenu = menu
        menuSnapshot = currentSnapshot()
        layoutFrames = presented
        for icon in icons.values { icon.cancelPressForMenu() }
        releasePress()
        onHold?("menu", true); onHint?(nil, .zero)
        forwardedMenuDelegate?.menuWillOpen?(menu)
    }
    func menuDidClose(_ menu: NSMenu) {
        forwardedMenuDelegate?.menuDidClose?(menu)
        forwardedMenuDelegate = nil
        observedMenu = nil; menuSnapshot = nil
        layoutReleasedAt = ProcessInfo.processInfo.systemUptime
        onHold?("menu", false)
        onNeedsFrames?()
    }

    private func currentSnapshot(excluding source: String? = nil) -> DockMotionSnapshot {
        DockMotionSnapshot(frames: presented.filter { $0.key != source }, background: backdropRect,
                           placeholder: placeholder, separators: separators,
                           orderedIDs: items.map(\.id).filter { $0 != source })
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { externalUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { externalUpdated(sender) }
    override func wantsPeriodicDraggingUpdates() -> Bool { true }
    private func externalUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = fileURLs(sender.draggingPasteboard)
        if loggedDragSequence != sender.draggingSequenceNumber {
            loggedDragSequence = sender.draggingSequenceNumber
            let types = (sender.draggingPasteboard.types ?? []).map(\.rawValue).joined(separator: ", ")
            Self.logDrop?("外部拖入：类型 [\(types)]，来源允许操作 \(sender.draggingSourceOperationMask.rawValue)，文件 \(urls.count) 个")
        }
        guard !urls.isEmpty else { return [] }
        let point = convert(sender.draggingLocation, from: nil)
        let target = externalHit(point)
        if let target, items.first(where: { $0.id == target })?.acceptsFileDrops == false { endExternal(); return [] }
        if isInternalReference(sender.draggingPasteboard), isFileOperationTarget(target) { endExternal(); return [] }
        if !externalDrag {
            dragSizes = layoutFrames.mapValues(\.width)
            mergeSnapshot = nil
            externalDrag = true; isDragging = true; mergeIntent.reset(); onDragState?(false, true)
        }
        externalApps = urls.allSatisfy { $0.pathExtension.lowercased() == "app" }
        externalTargetID = target
        dragPoint = point
        updateIntent(at: dragPoint, time: ProcessInfo.processInfo.systemUptime)
        let allowed = sender.draggingSourceOperationMask
        if isInternalReference(sender.draggingPasteboard) { return allowed.contains(.move) ? .move : .copy }
        if isFileOperationTarget(target) {
            if isModuleDropTarget(target) { return Self.referenceOperation(allowed) }
            if target == "system:trash" { return allowed.contains(.move) ? .move : [] }
            guard copiesFiles(urls, to: target, allowed: allowed) else { return .move }
            return allowed.contains(.copy) ? .copy : []
        }
        return Self.referenceOperation(allowed)
    }
    /// 拖到文件夹入口时拷贝还是移动，规则见 FileDropOperation。
    private func copiesFiles(_ urls: [URL], to target: String?, allowed: NSDragOperation) -> Bool {
        let modifiers = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        guard let target, target.hasPrefix("file:") else { return modifiers.contains(.option) || !allowed.contains(.move) }
        return FileDropOperation.copies(urls, into: URL(fileURLWithPath: String(target.dropFirst(5))),
                                        option: modifiers.contains(.option), command: modifiers.contains(.command),
                                        moveAllowed: allowed.contains(.move))
    }
    /// 加到应用栏只记引用、不动文件：在来源允许的操作里依次选拷贝、链接、通用。来源只允许链接时
    /// （如系统 App 启动器）一律回“拷贝”会被系统判为不可放下。
    static func referenceOperation(_ allowed: NSDragOperation) -> NSDragOperation {
        [NSDragOperation.copy, .link, .generic, .move].first { allowed.contains($0) } ?? []
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let point = convert(sender.draggingLocation, from: nil)
        let target = externalHit(point)
        return !fileURLs(sender.draggingPasteboard).isEmpty
            && !(isInternalReference(sender.draggingPasteboard) && isFileOperationTarget(target))
            && (target.flatMap { id in items.first(where: { $0.id == id })?.acceptsFileDrops } ?? true)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dragPoint = convert(sender.draggingLocation, from: nil)
        updateIntent(at: dragPoint, time: ProcessInfo.processInfo.systemUptime)
        let urls = fileURLs(sender.draggingPasteboard)
        let hit = externalHit(dragPoint)
        let internalReference = isInternalReference(sender.draggingPasteboard)
        let gap = dragGap
        let target: String?
        if isFileOperationTarget(hit) { target = hit }
        else if urls.allSatisfy({ $0.pathExtension.lowercased() == "app" }) { target = mergeIntent.target }
        else { target = hit }
        endExternal()
        guard !urls.isEmpty, !(internalReference && isFileOperationTarget(target)) else { return false }
        let drop = DockExternalDrop(urls: urls, targetID: target, isApplicationReference: internalReference,
                                    copyFiles: copiesFiles(urls, to: target, allowed: sender.draggingSourceOperationMask),
                                    insertionIndex: target == nil ? gap : nil)
        DispatchQueue.main.async { [weak self] in self?.onExternalDrop?(drop) }
        return true
    }
    /// 分组面板里拖出的应用：不走系统拖放，面板按屏幕坐标驱动与外部拖入相同的让位与拖叠建组。
    /// 返回指针是否在应用栏上；传 nil 或指针不在栏上时结束预览。
    @discardableResult
    func updateReferenceDrag(at screenPoint: CGPoint?) -> Bool {
        guard let screenPoint, let window, contentScreenFrame.contains(screenPoint) else { endExternal(); return false }
        let point = convert(window.convertPoint(fromScreen: screenPoint), from: nil)
        let target = DockMotionLayout.hitTest(point, frames: presented, orderedIDs: items.map(\.id), expansion: 0)
        if isFileOperationTarget(target) || target.flatMap({ id in items.first(where: { $0.id == id })?.acceptsFileDrops }) == false {
            endExternal(); return false
        }
        if !externalDrag {
            dragSizes = layoutFrames.mapValues(\.width)
            mergeSnapshot = nil
            externalDrag = true; isDragging = true; mergeIntent.reset(); onDragState?(false, true)
        }
        externalApps = true
        externalTargetID = target
        dragPoint = point
        updateIntent(at: point, time: ProcessInfo.processInfo.systemUptime)
        onNeedsFrames?()
        return true
    }

    /// 松开：在应用栏上就移出分组、放到拖叠建组的目标或让出的空位，返回 true；不在栏上返回 false。
    func dropReference(_ url: URL, at screenPoint: CGPoint) -> Bool {
        guard updateReferenceDrag(at: screenPoint) else { return false }
        let target = mergeIntent.target, gap = dragGap
        endExternal()
        onExternalDrop?(DockExternalDrop(urls: [url], targetID: target, isApplicationReference: true,
                                         copyFiles: false, insertionIndex: target == nil ? gap : nil))
        return true
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { endExternal() }
    override func draggingEnded(_ sender: NSDraggingInfo) { endExternal() }
    private func endExternal() {
        guard externalDrag else { return }
        externalDrag = false; externalTargetID = nil; isDragging = false; mergeIntent.reset(); dragGap = nil
        dragSizes.removeAll(); mergeSnapshot = nil
        onHint?(nil, .zero); onDragState?(false, false)
        onNeedsFrames?()
    }
    private func fileURLs(_ pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [])
            .filter(\.isFileURL)
    }
    private func isInternalReference(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains(NSPasteboard.PasteboardType("io.daliang.dockfolders.application-reference")) == true
    }
    private func isFileOperationTarget(_ id: String?) -> Bool {
        id?.hasPrefix("file:") == true || id == "system:trash" || id == "system:downloads" || isModuleDropTarget(id)
    }
    /// 接收文件的小组件（收纳栏）：只记引用，不拷贝也不移动文件。
    private func isModuleDropTarget(_ id: String?) -> Bool {
        guard let id, id.hasPrefix("module:") else { return false }
        return items.first(where: { $0.id == id })?.acceptsFileDrops == true
    }

    private func updateOverlay() {
        var state = DockMotionOverlayState(separators: separators,
                                           placeholder: sourceID == nil ? nil : placeholder)
        if visualSettings.showRunningIndicators {
            for item in items where item.isRunning && item.id != sourceID {
                guard let rect = presented[item.id] else { continue }
                let dot: CGRect
                // 原生指示点约 2.4 点，圆心距屏幕边缘约 11.3 点（与图标画布底边留白重叠）。
                let inset = metrics.edgeInset - 1.9, size: CGFloat = 2.4
                switch position {
                case .bottom: dot = CGRect(x: rect.midX - size / 2, y: inset, width: size, height: size)
                case .left: dot = CGRect(x: inset, y: rect.midY - size / 2, width: size, height: size)
                case .right: dot = CGRect(x: bounds.width - inset - size, y: rect.midY - size / 2, width: size, height: size)
                }
                state.runningDots.append(dot)
            }
        }
        guard state != overlayState else { return }
        overlayState = state
        overlay.apply(state)
    }
}

@MainActor
final class DockMotionIcon: NSView {
    /// 最近一次鼠标单击打开的条目与点击在条目内的相对位置；键盘、辅助功能打开时没有这条记录。
    static var lastActivation: (id: String, unit: CGPoint)?
    private(set) var item: DockDisplayItem
    weak var surface: DockMotionSurface?
    private let mergePreview = DockMergePreview()
    private var iconBitmap: CGImage?
    private var pressedBitmap: CGImage?
    private var liveLayer: CALayer?
    private var liveSource: PondSource?
    private var rasterizedIcon: NSImage?
    /// iconBitmap 是按哪个外观键画的（DockIconProvider.appearanceKey）。
    private var rasterizedAppearance: String?
    private let badgeView = DockBadgeView()
    var badgeSuppressed = false {
        didSet {
            guard oldValue != badgeSuppressed else { return }
            let badgeView = badgeView, alpha: CGFloat = badgeSuppressed ? 0 : 1
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                badgeView.animator().alphaValue = alpha
            }
        }
    }
    private var pressed = false { didSet { if oldValue != pressed { needsDisplay = true } } }
    private var downPoint: CGPoint?
    private var downFrame = CGRect.zero
    private var dragged = false
    private var longPressTimer: Timer?
    private var longPressTriggered = false

    init(item: DockDisplayItem) {
        self.item = item
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        mergePreview.setAccessibilityElement(false)
        mergePreview.onActiveChange = { [weak self] in self?.needsDisplay = true }
        addSubview(mergePreview)
        badgeView.setAccessibilityElement(false)
        addSubview(badgeView)
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityIdentifier(item.id)
        update(item)
    }
    required init?(coder: NSCoder) { nil }
    func update(_ item: DockDisplayItem) {
        let badgeChanged = self.item.badge != item.badge
        self.item = item
        if liveSource !== item.liveSource {
            liveLayer?.removeFromSuperlayer()
            liveSource = item.liveSource
            liveLayer = liveSource?.makeLayer()
            // 放在本视图内容之上、角标等子视图之下。
            if let liveLayer { layer?.insertSublayer(liveLayer, at: 0) }
            needsLayout = true
        }
        if rasterizedIcon !== item.icon || iconBitmap == nil {
            // 仅图像或外观改变时解析表示；悬停放大直接缩放已有纹理。按本视图的外观画（分组底板、App 的深色图标）。
            // 宽小组件按自己的长宽比取位图（高 128 像素），图标仍是 128 见方。
            let aspect = item.icon.size.height > 0 ? max(1, item.icon.size.width / item.icon.size.height) : 1
            var proposed = CGRect(x: 0, y: 0, width: (128 * aspect).rounded(), height: 128)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                iconBitmap = item.icon.cgImage(forProposedRect: &proposed, context: nil,
                    hints: [.interpolation: NSImageInterpolation.high])
            }
            rasterizedIcon = item.icon
            rasterizedAppearance = DockIconProvider.appearanceKey(effectiveAppearance)
            pressedBitmap = nil
            mergePreview.targetImage = iconBitmap
            needsDisplay = true
        }
        setAccessibilityLabel(item.name + (item.isGroup ? "，应用文件夹" : "") + (item.isRunning ? "，正在运行" : "") + (item.badge.map { "，\($0) 条提醒" } ?? ""))
        setAccessibilityHelp("单击打开；拖到边缘排序；拖到其他图标中央松开以分组。")
        badgeView.text = item.badge
        if badgeChanged { needsLayout = true }
        mergePreview.targetIsGroup = item.isGroup
        mergePreview.memberCount = item.memberCount
    }

    var bitmap: CGImage? { iconBitmap }

    /// 系统切换深浅色或图标样式：位图是按旧外观画的，重画一次。菜单栏外观随壁纸明暗变化时 AppKit 也会通知这里，
    /// 但应用栏的外观没变，不用重画（10-24 16:39 那次所有图标连着重取，卡了 0.86 秒）。
    /// 重画前先让图标服务在后台按新外观生成好，期间保留旧位图。
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard DockIconProvider.appearanceKey(effectiveAppearance) != rasterizedAppearance else { return }
        let icon = item.icon
        DockIconProvider.shared.whenWarm(icon, appearance: effectiveAppearance) { [weak self] in
            guard let self, self.item.icon === icon else { return }
            self.iconBitmap = nil
            self.update(self.item)
        }
    }
    /// 拖动图标落入的位置（图标坐标）。
    var mergeLandingRect: CGRect { mergePreview.landingRect }
    func setMerge(_ state: DockMergePreview.State) { mergePreview.setState(state) }
    func landSource(_ image: CGImage?) { mergePreview.landSource(image) }
    override func accessibilityPerformPress() -> Bool { surface?.open(item.id); return true }
    /// 与原生 Dock 的格子一致，辅助功能可直接弹出右键菜单（VoiceOver 的“显示菜单”）。
    override func accessibilityPerformShowMenu() -> Bool { surface?.showMenu(for: item.id); return true }
    override func mouseDown(with event: NSEvent) {
        guard let surface else { return }
        if event.modifierFlags.contains(.control) { surface.showMenu(for: item.id); return }
        cancelLongPress()
        downPoint = surface.convert(event.locationInWindow, from: nil)
        downFrame = frame
        if let downPoint { surface.press(item.id, point: downPoint) }
        dragged = false; pressed = true; longPressTriggered = false
        let timer = Timer(timeInterval: 0.55, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.downPoint != nil, !self.dragged, !self.longPressTriggered,
                      let surface = self.surface, !surface.isDragging else { return }
                self.longPressTimer = nil
                self.longPressTriggered = true
                self.pressed = false
                surface.releasePress()
                // 与右键、键盘菜单使用同一份 NSMenu，菜单关闭后不再触发单击。
                surface.showMenu(for: self.item.id)
            }
        }
        longPressTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    override func mouseDragged(with event: NSEvent) {
        // 长按弹出菜单后不松手，拖到菜单项上松开即选中。
        if surface?.trackMenuPress(at: NSEvent.mouseLocation) == true || DockMenuPopover.shared.trackPress(at: NSEvent.mouseLocation) { return }
        guard let downPoint, let surface, !longPressTriggered else { return }
        let point = surface.convert(event.locationInWindow, from: nil)
        if !dragged, hypot(point.x - downPoint.x, point.y - downPoint.y) > 5 {
            cancelLongPress()
            dragged = true; pressed = false
            surface.beginDrag(self, event: event, originalPoint: downPoint, originalFrame: downFrame)
        } else if dragged { surface.moveDrag(event) }
    }
    override func mouseUp(with event: NSEvent) {
        cancelLongPress()
        if surface?.releaseMenuPress(at: NSEvent.mouseLocation) == true || DockMenuPopover.shared.releasePress(at: NSEvent.mouseLocation) { return }
        guard downPoint != nil, let surface else { return }
        let point = surface.convert(event.locationInWindow, from: nil)
        let wasDragged = dragged
        let wasLongPress = longPressTriggered
        surface.releasePress()
        downPoint = nil; dragged = false; pressed = false; longPressTriggered = false
        if wasDragged { surface.finishDrag(at: point, cancelled: false) }
        else if !wasLongPress, frame.contains(point) {
            // 小组件按点在哪里决定动作（如快捷指令的第几个按钮）：记下点击在条目内的相对位置（左下为 0,0）。
            Self.lastActivation = (item.id, CGPoint(x: (point.x - frame.minX) / max(1, frame.width),
                                                    y: (point.y - frame.minY) / max(1, frame.height)))
            surface.open(item.id)
        }
    }
    func cancelPressForMenu() {
        cancelLongPress()
        downPoint = nil; dragged = false; pressed = false; longPressTriggered = true
    }
    private func cancelLongPress() {
        longPressTimer?.invalidate(); longPressTimer = nil
    }
    override func menu(for event: NSEvent) -> NSMenu? { surface?.makeMenu(id: item.id) }
    override func scrollWheel(with event: NSEvent) {
        // 松手后的惯性不算，免得音量自己跑。
        guard item.id.hasPrefix("module:"), event.momentumPhase.isEmpty, event.scrollingDeltaY != 0 else { super.scrollWheel(with: event); return }
        DockMotionSurface.scrolledModule?(item.id, VolumeScroll.step(deltaY: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas, inverted: event.isDirectionInvertedFromDevice))
    }
    override func rightMouseDown(with event: NSEvent) {
        guard let surface else { return }
        cancelLongPress()
        surface.showMenu(for: item.id)
    }
    override func rightMouseDragged(with event: NSEvent) {
        if surface?.trackMenuPress(at: NSEvent.mouseLocation) != true { DockMenuPopover.shared.trackPress(at: NSEvent.mouseLocation) }
    }
    override func rightMouseUp(with event: NSEvent) {
        if surface?.releaseMenuPress(at: NSEvent.mouseLocation) != true { DockMenuPopover.shared.releasePress(at: NSEvent.mouseLocation) }
    }
    // 图像直接作为图层内容并按框缩放：悬停放大时由 Core Animation 缩放，不依赖重绘。
    // 之前在 draw 里绘制、依赖 AppKit 缩放旧内容，实际画面不随放大变大（框变大、图标不变）。
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        layer.contentsGravity = .resize
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .linear
        // 合并预览接管图标画面（目标图标改由预览里的图层显示，才能缩进格子、垫上底板）。
        // 按下照系统 Dock：换成颜色乘 0.4 的图，透明度不变，玻璃不会透上来。
        if pressed, pressedBitmap == nil, let iconBitmap { pressedBitmap = DockPressDarkening.darkened(iconBitmap) }
        layer.contents = mergePreview.isActive ? nil : pressed ? pressedBitmap ?? iconBitmap : iconBitmap
        liveLayer?.isHidden = mergePreview.isActive
    }
    /// 动画图层按图像的点尺寸搭建，这里整体缩放到条目此刻的大小（悬停放大时也跟着），不触发隐式动画。
    private func layoutLiveLayer() {
        guard let liveLayer, liveLayer.bounds.width > 0, liveLayer.bounds.height > 0 else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        liveLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        liveLayer.setAffineTransform(CGAffineTransform(scaleX: bounds.width / liveLayer.bounds.width, y: bounds.height / liveLayer.bounds.height))
        CATransaction.commit()
    }

    override func layout() {
        layoutLiveLayer()
        super.layout()
        if mergePreview.frame != bounds { mergePreview.frame = bounds }
        let badgeFrame = badgeView.frame(inIcon: bounds)
        if badgeView.frame != badgeFrame { badgeView.frame = badgeFrame }
    }
}

/// iPhone 式拖叠建组预览，全部是图层：
/// - 可松开（拖到目标中央）：底板弹性放大，目标图标缩进左上格（与分组图标的第一格重合）；拖到已有分组上时分组图标放大。
/// - 落入：底板回到正常大小，拖动图标落进下一格后显示在格内，随后真实分组图标接替。
/// - 拖离：弹回原样，动画结束后隐藏，图标画面交还给图标视图。
@MainActor
final class DockMergePreview: NSView {
    enum State: Equatable { case none, armed, landing }

    private let folder = CALayer()
    private let plate = CALayer()
    private let target = CALayer()
    private let source = CALayer()
    private var state = State.none
    private var hideWork: DispatchWorkItem?
    private(set) var isActive = false { didSet { if oldValue != isActive { onActiveChange?() } } }
    var onActiveChange: (() -> Void)?
    var targetImage: CGImage? { didSet { target.contents = targetImage } }
    var targetIsGroup = false
    var memberCount = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let still: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull(),
                                             "transform": NSNull(), "opacity": NSNull(), "hidden": NSNull()]
        for sublayer in [folder, plate, target, source] { sublayer.actions = still }
        target.contentsGravity = .resize; target.minificationFilter = .trilinear
        source.contentsGravity = .resize; source.minificationFilter = .trilinear
        plate.contentsGravity = .resize; plate.minificationFilter = .trilinear
        folder.addSublayer(plate); folder.addSublayer(target); folder.addSublayer(source)
        layer?.addSublayer(folder)
        isHidden = true
        plate.opacity = 0; source.opacity = 0
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); if plate.contents != nil { drawPlate() } }

    /// 拖动图标落入的格子：新分组为右上格；加入已有分组为下一个空格。
    var landingRect: CGRect {
        guard targetIsGroup else { return GroupIconGeometry.slot(1, memberCount: 2, in: bounds) }
        return GroupIconGeometry.slot(min(memberCount, 8), memberCount: memberCount + 1, in: bounds)
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        folder.bounds = bounds; folder.position = CGPoint(x: bounds.midX, y: bounds.midY)
        plate.bounds = bounds; plate.position = CGPoint(x: bounds.midX, y: bounds.midY)
        target.bounds = bounds; target.position = CGPoint(x: bounds.midX, y: bounds.midY)
        let landing = landingRect
        source.bounds = CGRect(origin: .zero, size: landing.size)
        source.position = CGPoint(x: landing.midX, y: landing.midY)
        apply(animated: false)
        CATransaction.commit()
    }

    func setState(_ next: State) {
        guard next != state else { return }
        state = next
        hideWork?.cancel(); hideWork = nil
        if next != .none {
            isActive = true; isHidden = false
            if !targetIsGroup, plate.contents == nil { drawPlate() }
        }
        if next != .landing, source.opacity != 0 { source.opacity = 0 }
        apply(animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard next == .none else { return }
        // 弹回动画结束后再隐藏，画面交还给图标视图。
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.state == .none else { return }
            self.isHidden = true; self.isActive = false
            self.plate.contents = nil
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    /// 拖动图标到位：在落入格里显示它，直到真实分组图标接替。
    func landSource(_ image: CGImage?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        source.contents = image
        source.opacity = image == nil ? 0 : 1
        CATransaction.commit()
    }

    private func apply(animated: Bool) {
        guard bounds.width > 0 else { return }
        var folderScale: CGFloat = 1, plateOpacity: Float = 0, plateScale: CGFloat = 1
        var targetTransform = CATransform3DIdentity
        let slot = GroupIconGeometry.slot(0, memberCount: 2, in: bounds)
        let slotScale = slot.width / bounds.width
        let toFirstSlot = CATransform3DScale(CATransform3DMakeTranslation(slot.midX - bounds.midX, slot.midY - bounds.midY, 0), slotScale, slotScale, 1)
        switch state {
        case .none:
            plateScale = 0.92
        case .armed:
            folderScale = targetIsGroup ? 1.15 : 1.1
            if !targetIsGroup { plateOpacity = 1; targetTransform = toFirstSlot }
        case .landing:
            if !targetIsGroup { plateOpacity = 1; targetTransform = toFirstSlot }
        }
        set(folder, transform: CATransform3DMakeScale(folderScale, folderScale, 1), animated: animated)
        set(plate, transform: CATransform3DMakeScale(plateScale, plateScale, 1), animated: animated)
        set(target, transform: targetTransform, animated: animated)
        guard plate.opacity != plateOpacity else { return }
        if animated {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = plate.presentation()?.opacity ?? plate.opacity
            fade.toValue = plateOpacity
            fade.duration = 0.2
            plate.add(fade, forKey: "opacity")
        }
        plate.opacity = plateOpacity
    }

    private func set(_ layer: CALayer, transform: CATransform3D, animated: Bool) {
        guard !CATransform3DEqualToTransform(layer.transform, transform) else { return }
        let from = layer.presentation()?.transform ?? layer.transform
        layer.transform = transform
        guard animated else { layer.removeAnimation(forKey: "transform"); return }
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: from)
        spring.toValue = NSValue(caTransform3D: transform)
        spring.mass = 1; spring.stiffness = 260; spring.damping = 20
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "transform")
    }

    /// 与分组图标同一张底板。每个图标都有一层这样的预览，要合并时才画，收起就丢掉。
    private func drawPlate() {
        let appearance = effectiveAppearance
        let image = DockIconProvider.bitmapImage(size: NSSize(width: 128, height: 128), appearance: appearance) { DockIconProvider.drawGroupPlate(in: $0, appearance: appearance) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        plate.contents = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        CATransaction.commit()
    }
}

/// 系统菜单出场没有动画。实测菜单即将打开（menuWillOpen）时，它的窗口 NSPopupMenuWindow 已建好但未上屏，
/// 约 25ms 后以完全不透明的状态出现。这里先把窗口设为透明，上屏后 0.16 秒淡入并上浮 6 点；找不到窗口时不做任何事。
@MainActor
final class MenuAppearance: NSObject, NSMenuDelegate {
    static let shared = MenuAppearance()
    func menuWillOpen(_ menu: NSMenu) { Self.animateOpeningMenu() }

    static func animateOpeningMenu() {
        // 图标右键菜单由 DockMenuPopover 让它从箭尖长出，这里不再叠淡入。
        guard !DockMenuPopover.shared.isShown, let window = NSApp.windows.last(where: { !$0.isVisible && String(describing: type(of: $0)) == "NSPopupMenuWindow" }) else { return }
        window.alphaValue = 0
        MenuFadeIn(window: window).start()
    }
}

@MainActor
private final class MenuFadeIn {
    private let window: NSWindow
    private let created = ProcessInfo.processInfo.systemUptime
    private var shownAt: TimeInterval?
    private var origin = CGPoint.zero
    private var timer: Timer?

    init(window: NSWindow) { self.window = window }

    /// 计时器持有自己直到动画结束；放在 common 模式，菜单跟踪期间照常运行。
    func start() {
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [self] _ in MainActor.assumeIsolated { step() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func step() {
        let now = ProcessInfo.processInfo.systemUptime
        guard window.isVisible else {
            // 菜单被取消或已收起：恢复不透明，免得复用的窗口下次仍是透明的。
            if shownAt != nil || now - created > 1 { window.alphaValue = 1; finish() }
            return
        }
        if shownAt == nil { shownAt = now; origin = window.frame.origin }
        let progress = min(1, (now - (shownAt ?? now)) / 0.16)
        let eased = 1 - pow(1 - progress, 3)
        window.alphaValue = eased
        window.setFrameOrigin(CGPoint(x: origin.x, y: origin.y - 6 * (1 - eased)))
        if progress >= 1 { finish() }
    }

    private func finish() { timer?.invalidate(); timer = nil }
}

/// 未读角标：独立小视图，按图标尺寸等比定位与缩放。放大、收回时只改框不重画，始终贴在图标右上角。
/// 原先画在随图标拉伸的叠层里，叠层只在状态变化时重画，放大过程中角标会先被拉伸、重画时再跳位。
@MainActor
private final class DockBadgeView: NSView {
    /// 37 点图标上的参考尺寸，按原生 Dock 同尺寸截图实测：高 14 点；1～2 位数是直径 14 的正圆，
    /// 3 位数宽 16、4 位数宽 21（完整显示数字）；7 点常规字重；右缘、顶边与图标齐平。
    private static let referenceIcon: CGFloat = 37
    private static let height: CGFloat = 14
    /// 文字左右合计留白：按原生 3 位数宽 16、4 位数宽 21 与 7 点字宽反推。
    private static let horizontalPadding: CGFloat = 3.6
    /// 按最大放大尺寸的 2 倍像素渲染，缩小时三线性采样。
    private static let renderScale: CGFloat = 2 * 64 / 37
    private var image: CGImage?
    private var referenceSize = CGSize.zero
    var text: String? { didSet { if oldValue != text { rebuild() } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        isHidden = true
    }
    required init?(coder: NSCoder) { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer else { return }
        layer.contentsGravity = .resize
        layer.minificationFilter = .trilinear
        layer.contents = image
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); rebuild() }

    func frame(inIcon icon: CGRect) -> CGRect {
        let scale = icon.width / Self.referenceIcon
        let size = CGSize(width: referenceSize.width * scale, height: referenceSize.height * scale)
        return CGRect(x: icon.maxX - size.width, y: icon.maxY - size.height, width: size.width, height: size.height)
    }

    private func rebuild() {
        guard let text, !text.isEmpty else { image = nil; isHidden = true; return }
        let font = NSFont.systemFont(ofSize: 7, weight: .regular)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let textSize = (text as NSString).size(withAttributes: attributes)
        // 宽度就近取到半点，2 倍屏上边缘落在整像素。
        let size = CGSize(width: max(Self.height, ((textSize.width + Self.horizontalPadding) * 2).rounded() / 2), height: Self.height)
        referenceSize = size
        let pixels = (width: Int(ceil(size.width * Self.renderScale)), height: Int(ceil(size.height * Self.renderScale)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pixels.width, height: pixels.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        // 按取整后的像素铺满：位图会被拉伸到角标框，按固定倍率画会让图形比框小约半像素。
        context.scaleBy(x: CGFloat(pixels.width) / size.width, y: CGFloat(pixels.height) / size.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.systemRed.setFill()
            NSBezierPath(roundedRect: CGRect(origin: .zero, size: size), xRadius: size.height / 2, yRadius: size.height / 2).fill()
            // 按数字高度（大写字母高）上下居中：绘制原点在行底，基线在其上方 |descender| 处。
            (text as NSString).draw(at: CGPoint(x: (size.width - textSize.width) / 2, y: (size.height - font.capHeight) / 2 + font.descender), withAttributes: attributes)
        }
        NSGraphicsContext.restoreGraphicsState()
        image = context.makeImage()
        isHidden = false
        needsDisplay = true
    }
}

/// 原生 Dock 名称标签样式：玻璃胶囊 + 指向图标的小尖角。
@MainActor
final class HintBubbleView: NSView {
    static let bodyHeight: CGFloat = 23
    static let tailHeight: CGFloat = 4

    /// 名称提示窗口：浮在应用栏和分组面板之上，不接收鼠标。
    static func makePanel(title: String) -> (NSPanel, NSTextField) {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = title
        panel.level = .popUpMenu; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        // 原生 Dock 标签：液态玻璃胶囊（高约 23 点）加底部约 4 点的小尖角。
        let container = HintBubbleView()
        let label = NSTextField(labelWithString: ""); label.font = .systemFont(ofSize: 13); label.alignment = .center
        container.label = label
        panel.contentView = container
        return (panel, label)
    }
    var label: NSTextField? { didSet { oldValue?.removeFromSuperview(); if let label { glassContent.addSubview(label) } } }
    var tailX: CGFloat? { didSet { if oldValue != tailX { needsLayout = true } } }
    private let glass: NSView
    private let glassContent = NSView()
    private let shape = CAShapeLayer()

    init() {
        if #available(macOS 26.0, *) {
            let effect = NSGlassEffectView(); effect.style = .regular; effect.contentView = glassContent; glass = effect
        } else {
            let effect = NSVisualEffectView(); effect.material = .toolTip; effect.blendingMode = .behindWindow; effect.state = .active
            effect.addSubview(glassContent); glass = effect
        }
        super.init(frame: .zero)
        wantsLayer = true
        addSubview(glass)
        layer?.mask = shape
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        glass.frame = bounds
        glassContent.frame = bounds
        let body = CGRect(x: 0, y: Self.tailHeight, width: bounds.width, height: Self.bodyHeight)
        label?.frame = CGRect(x: 8, y: body.minY + 3, width: bounds.width - 16, height: 17)
        let path = CGMutablePath()
        path.addRoundedRect(in: body, cornerWidth: body.height / 2, cornerHeight: body.height / 2)
        let tip = min(max(tailX ?? bounds.midX, body.height / 2 + 4), bounds.width - body.height / 2 - 4)
        path.move(to: CGPoint(x: tip - 5, y: body.minY + 0.5))
        path.addLine(to: CGPoint(x: tip, y: 0))
        path.addLine(to: CGPoint(x: tip + 5, y: body.minY + 0.5))
        path.closeSubpath()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shape.frame = bounds; shape.path = path
        if #available(macOS 26.0, *) { (glass as? NSGlassEffectView)?.cornerRadius = 0 }
        CATransaction.commit()
    }
}

private struct DockMotionOverlayState: Equatable {
    var separators: [CGRect] = []
    var placeholder: CGRect?
    var runningDots: [CGRect] = []
}

/// 分隔线、拖动占位和运行指示点：每个元素一个小图层，放大时只移动图层。
/// 原先整层用 CPU 重画，图标每帧移动都要重绘整条画布并等待上一帧缓冲释放。
@MainActor
private final class DockMotionOverlay: NSView {
    private var separatorLayers: [CALayer] = []
    private var dotLayers: [CALayer] = []
    private let placeholderLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        placeholderLayer.cornerRadius = 8
        placeholderLayer.isHidden = true
        layer?.addSublayer(placeholderLayer)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func apply(_ state: DockMotionOverlayState) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let addedSeparators = sync(&separatorLayers, count: state.separators.count)
        let addedDots = sync(&dotLayers, count: state.runningDots.count)
        if addedSeparators || addedDots { recolor() }
        for (layer, rect) in zip(separatorLayers, state.separators) { layer.frame = rect }
        for (layer, rect) in zip(dotLayers, state.runningDots) { layer.frame = rect; layer.cornerRadius = rect.width / 2 }
        placeholderLayer.isHidden = state.placeholder == nil
        if let placeholder = state.placeholder { placeholderLayer.frame = placeholder.insetBy(dx: 2, dy: 2) }
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        recolor()
        CATransaction.commit()
    }

    /// 返回是否新建了图层（新图层需要上色）。
    private func sync(_ layers: inout [CALayer], count: Int) -> Bool {
        while layers.count > count { layers.removeLast().removeFromSuperlayer() }
        guard layers.count < count else { return false }
        while layers.count < count {
            let sublayer = CALayer()
            sublayer.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
            layer?.addSublayer(sublayer)
            layers.append(sublayer)
        }
        return true
    }

    private func recolor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for sublayer in separatorLayers { sublayer.backgroundColor = NSColor.separatorColor.cgColor }
            for sublayer in dotLayers { sublayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.85).cgColor }
            placeholderLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(0.08).cgColor
        }
    }
}

@MainActor
private final class DockMotionGhost: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }
    var removing = false { didSet { if oldValue != removing { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        image?.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: removing ? 0.45 : 0.9)
    }
}
