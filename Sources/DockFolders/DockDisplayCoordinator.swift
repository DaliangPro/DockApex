import AppKit
import CoreGraphics

struct DockDisplayDescriptor: Equatable, Sendable {
    var uuid: String
    var name: String
    var isPrimary: Bool
    var displayID: UInt32
    var frame: CGRect

    @MainActor
    init(screen: NSScreen, primary: NSScreen?) {
        let currentID = Self.identifier(for: screen)
        uuid = Self.uuid(for: screen)
        name = screen.localizedName
        displayID = currentID
        isPrimary = primary.map { Self.identifier(for: $0) == currentID } ?? false
        frame = screen.frame
    }

    @MainActor
    static func uuid(for screen: NSScreen) -> String {
        let identifier = identifier(for: screen)
        if let value = CGDisplayCreateUUIDFromDisplayID(identifier)?.takeRetainedValue() {
            return CFUUIDCreateString(nil, value) as String
        }
        // 极少数虚拟显示器没有系统 UUID。保留可识别的屏幕名称作为降级身份，不能伪装成稳定硬件 UUID。
        return "virtual:" + screen.localizedName + ":" + String(identifier)
    }

    @MainActor
    private static func identifier(for screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

/// 保留整个屏幕边缘的基础厚度，悬停放大不应使其他应用窗口跟着跳动。
struct DockReservedArea: Equatable, Sendable {
    var displayUUID: String
    var screenFrame: CGRect
    var reservedFrame: CGRect
    var position: DockPosition
}

/// 多条应用栏共用数据和操作回调，但各自管理鼠标、放大、自动隐藏与拖放状态。
@MainActor
final class DockDisplayCoordinator {
    var onGeometryChanged: (() -> Void)?
    var onPresentationChanged: (() -> Void)?
    /// 拖分隔线调大小：开始时，以及松手后的新尺寸。
    var onResizeBegan: (() -> Void)?
    var onResizeEnded: ((CGFloat) -> Void)?
    var isAnyBarHovered: Bool { bars.values.contains(where: \.isHovering) }
    private let onOpen: (String, CGPoint) -> Void
    private let onMerge: (String, String) -> Void
    private let onReorder: (String, Int) -> Void
    private let onExternalDrop: (DockExternalDrop) -> Void
    private let onContext: (String) -> NSMenu
    private let onRemove: (String) -> Void
    private let onFocus: (Bool) -> Void
    private var bars: [String: DockBarController] = [:]
    private var activeKey: String?
    private var anchorOwners: [String: String] = [:]
    private var holdOwners: [String: String] = [:]
    private var screenObserver: NSObjectProtocol?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var items: [DockDisplayItem] = []
    private var position = DockPosition.bottom
    private var autoHide = false
    private var appearance = DockBarAppearance.nativeDefaults
    private var mode = DockDisplayMode.followPointer
    private var requestedUUID: String?
    private var fullscreenDisplays = Set<UInt32>()
    private var missionControlActive = false
    private(set) var isSuspended = false
    private var enabled = false
    private var isReconcilingDisplays = false
    private var lastReservedAreas: [DockReservedArea] = []
    private var lastRestingAreas: [DockReservedArea] = []
    private var lastActiveDisplayUUID: String?
    private static let followingKey = "follow-pointer"

    init(onOpen: @escaping (String, CGPoint) -> Void,
         onMerge: @escaping (String, String) -> Void,
         onReorder: @escaping (String, Int) -> Void,
         onExternalDrop: @escaping (DockExternalDrop) -> Void,
         onContext: @escaping (String) -> NSMenu,
         onRemove: @escaping (String) -> Void = { _ in },
         onFocus: @escaping (Bool) -> Void = { _ in }) {
        self.onOpen = onOpen; self.onMerge = onMerge; self.onReorder = onReorder
        self.onExternalDrop = onExternalDrop; self.onContext = onContext
        self.onRemove = onRemove; self.onFocus = onFocus
    }

    static var availableDisplays: [DockDisplayDescriptor] {
        let screens = NSScreen.screens
        return screens.map { DockDisplayDescriptor(screen: $0, primary: screens.first) }
    }

    var activeDisplayUUID: String? { activeBar?.displayUUID }
    /// 用户指定的屏暂时不在（刚唤醒、拔掉了），应用栏临时放在别的屏。
    var isOnFallbackDisplay: Bool { mode == .specific && requestedUUID != nil && activeDisplayUUID != requestedUUID }
    var visibleDockAreas: [DockReservedArea] {
        bars.values.compactMap(\.reservedArea).sorted { $0.displayUUID < $1.displayUUID }
    }
    /// 平时的占位，不计全屏时的临时隐藏。
    var restingDockAreas: [DockReservedArea] {
        bars.values.compactMap(\.restingArea).sorted { $0.displayUUID < $1.displayUUID }
    }
    var frameTimingSummaries: [String: Any] { bars.mapValues { $0.frameTimingSummary } }
    var itemFramesForDiagnostics: [[String: Any]] { orderedBars.flatMap { $0.itemFramesForDiagnostics } }
    var hoveredItemID: String? { bars.values.first(where: { $0.isHovering })?.hoveredItemID }

    /// 分组面板拖出的应用：交给指针所在的那条应用栏，其余结束预览。
    @discardableResult
    func updateReferenceDrag(at point: CGPoint?) -> Bool {
        var over = false
        for bar in bars.values where bar.updateReferenceDrag(at: over ? nil : point) { over = true }
        return over
    }

    func dropReference(_ url: URL, at point: CGPoint) -> Bool {
        var accepted = false
        for bar in bars.values {
            if !accepted, bar.dropReference(url, at: point) { accepted = true } else { bar.updateReferenceDrag(at: nil) }
        }
        return accepted
    }

    func pointerNudged(at point: CGPoint) {
        for bar in bars.values { bar.pointerNudged(at: point) }
    }

    func runSweepBenchmark(duration: TimeInterval) {
        orderedBars.first?.runSweepBenchmark(duration: duration)
    }

    func show(items: [DockDisplayItem], position: DockPosition, autoHide: Bool,
              appearance: DockBarAppearance = .nativeDefaults,
              displayMode: DockDisplayMode = .followPointer, displayUUID: String? = nil) {
        self.items = items; self.position = position; self.autoHide = autoHide
        self.appearance = appearance; mode = displayMode; requestedUUID = displayUUID
        enabled = true
        installObservers()
        reconcileDisplays()
    }

    /// 小组件内容更新：每块屏幕上的应用栏原地换图。
    func updateRuntime(_ updates: [DockDisplayItem]) {
        let map = Dictionary(updates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        items = items.map { map[$0.id] ?? $0 }
        for bar in bars.values { bar.updateRuntime(updates) }
    }

    /// 默认使用最近发生点击、右键、拖放或键盘操作的应用栏，防止展开面板跳到另一屏。
    func anchorRect(for id: String, nearAppKitPoint point: CGPoint? = nil) -> CGRect? {
        if let point, let match = nearestBar(to: point), let rect = match.anchorRect(for: id) { return rect }
        if let owner = anchorOwners[id], let rect = bars[owner]?.anchorRect(for: id) { return rect }
        return activeBar?.anchorRect(for: id) ?? orderedBars.compactMap { $0.anchorRect(for: id) }.first
    }

    /// 指针所在的应用栏上这个条目的预览弹出位置。
    func previewAnchor(for id: String, nearAppKitPoint point: CGPoint) -> WindowPreviewController.Anchor? {
        (nearestBar(to: point) ?? activeBar)?.previewAnchor(for: id)
    }

    /// 面板从哪条应用栏的哪个图标上长出来，选栏的规则与 anchorRect 相同。
    func growthSite(for id: String) -> DockGrowthSite? {
        if let owner = anchorOwners[id], let bar = bars[owner], bar.anchorRect(for: id) != nil { return bar.growthSite(for: id) }
        return ([activeBar].compactMap { $0 } + orderedBars).first { $0.anchorRect(for: id) != nil }?.growthSite(for: id)
    }

    /// 拖着文件的指针在哪条应用栏附近、这条栏此刻的样子。
    func dropZoneSpot(for id: String, at point: CGPoint) -> DockDropZoneSpot? { nearestBar(to: point)?.dropZoneSpot(for: id, at: point) }
    /// 提示从用户正在用的那块屏（指针所在）的应用栏上长出来。
    func noticeSpot(for id: String) -> DockNoticeSpot { nearestBar(to: NSEvent.mouseLocation)?.noticeSpot(for: id) ?? .blocked }
    func claimNotice(for id: String) { claimDropZone(for: id, at: NSEvent.mouseLocation) }
    /// 投放区要在这条应用栏上弹出：之后的保持显示、收起都算在它头上。
    func claimDropZone(for id: String, at point: CGPoint) {
        guard let bar = nearestBar(to: point), let key = bars.first(where: { $0.value === bar })?.key else { return }
        recordInteraction(key: key, anchorID: id)
    }

    /// 当前应用栏上未放大时的位置。
    func restingRect(for id: String) -> CGRect? { activeBar?.restingRect(for: id) }
    /// 链接、管理窗口等不经应用栏单击的展开，也像单击一样锁定静止布局，面板对准静止的图标。
    func retainGroupAnchor(_ id: String) { (anchorOwners[id].flatMap { bars[$0] } ?? activeBar)?.retainGroupAnchor(id) }
    func containsScreenPoint(_ point: CGPoint) -> Bool { bars.values.contains { $0.containsScreenPoint(point) } }
    func anticipateMinimization(nearAppKitPoint point: CGPoint?) {
        let target = point.flatMap { nearestBar(to: $0) } ?? activeBar ?? orderedBars.first
        target?.anticipateMinimization()
    }

    func setMissionControlActive(_ active: Bool) {
        missionControlActive = active
        for bar in bars.values { bar.setMissionControlActive(active) }
    }

    func setInteractionHold(_ reason: String, active: Bool) {
        if active {
            guard let key = selectedKey, let bar = bars[key] else { return }
            if let previous = holdOwners[reason], previous != key { bars[previous]?.setInteractionHold(reason, active: false) }
            holdOwners[reason] = key
            bar.setInteractionHold(reason, active: true)
        } else if let key = holdOwners.removeValue(forKey: reason) {
            bars[key]?.setInteractionHold(reason, active: false)
        }
    }


    var isInteracting: Bool { bars.values.contains(where: \.isInteracting) }
    /// 系统 Dock 露出来挪屏时整条让开，挪完再滑出来；之后新建的应用栏也照此处理。
    func setSuspended(_ suspended: Bool) {
        isSuspended = suspended
        for bar in bars.values { bar.setSuspended(suspended) }
    }

    func setFullscreenDisplays(_ displays: Set<UInt32>) {
        fullscreenDisplays = displays
        isReconcilingDisplays = true
        for bar in bars.values { bar.setFullscreenDisplays(displays) }
        isReconcilingDisplays = false
        geometryChanged()
    }

    func hide() {
        enabled = false
        isReconcilingDisplays = true
        for bar in bars.values { bar.hide() }
        bars.removeAll(); holdOwners.removeAll(); anchorOwners.removeAll(); activeKey = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        isReconcilingDisplays = false
        geometryChanged()
    }

    private var orderedBars: [DockBarController] { bars.keys.sorted().compactMap { bars[$0] } }
    func hideNameHints() { for bar in bars.values { bar.hideNameHint() } }
    private var selectedKey: String? { activeKey.flatMap { bars[$0] != nil ? $0 : nil } ?? bars.keys.sorted().first }
    private var activeBar: DockBarController? { selectedKey.flatMap { bars[$0] } }

    private func nearestBar(to point: CGPoint) -> DockBarController? {
        if let contained = orderedBars.first(where: { $0.displayFrame?.contains(point) == true }) { return contained }
        return orderedBars.min { lhs, rhs in
            guard let a = lhs.displayFrame, let b = rhs.displayFrame else { return lhs.displayFrame != nil }
            return hypot(point.x - a.midX, point.y - a.midY) < hypot(point.x - b.midX, point.y - b.midY)
        }
    }

    private func reconcileDisplays() {
        guard enabled else { return }
        isReconcilingDisplays = true
        defer { isReconcilingDisplays = false; geometryChanged() }
        let displays = Self.availableDisplays
        let resolved = DockDisplayRouting.resolvedUUIDs(mode: mode, requestedUUID: requestedUUID,
                                                       availableUUIDs: displays.map(\.uuid),
                                                       primaryUUID: displays.first(where: \.isPrimary)?.uuid)
        let keys = mode == .followPointer && !resolved.isEmpty ? [Self.followingKey] : resolved
        let wanted = Set(keys)
        for key in Array(bars.keys) where !wanted.contains(key) {
            bars.removeValue(forKey: key)?.hide()
            holdOwners = holdOwners.filter { $0.value != key }
            anchorOwners = anchorOwners.filter { $0.value != key }
        }
        for key in keys {
            let bar: DockBarController
            if let existing = bars[key] { bar = existing }
            else { bar = makeBar(key: key); bars[key] = bar }
            bar.setDisplay(uuid: mode == .followPointer ? nil : key)
            bar.setFullscreenDisplays(fullscreenDisplays)
            bar.setSuspended(isSuspended)
            bar.show(items: items, position: position, autoHide: autoHide, appearance: appearance)
            bar.setMissionControlActive(missionControlActive)
        }
        if activeKey.flatMap({ bars[$0] }) == nil { activeKey = keys.first }
        let itemIDs = Set(items.map(\.id))
        anchorOwners = anchorOwners.filter { itemIDs.contains($0.key) }
    }

    private func makeBar(key: String) -> DockBarController {
        let bar = DockBarController(
            onOpen: { [weak self] id, point in
                self?.recordInteraction(key: key, anchorID: id)
                self?.onOpen(id, point)
            },
            onMerge: { [weak self] source, target in self?.recordInteraction(key: key); self?.onMerge(source, target) },
            onReorder: { [weak self] id, index in self?.recordInteraction(key: key); self?.onReorder(id, index) },
            onExternalDrop: { [weak self] drop in self?.recordInteraction(key: key); self?.onExternalDrop(drop) },
            onContext: { [weak self] id in self?.recordInteraction(key: key); return self?.onContext(id) ?? NSMenu() },
            onRemove: { [weak self] id in self?.recordInteraction(key: key); self?.onRemove(id) },
            onFocus: { [weak self] focused in if focused { self?.recordInteraction(key: key) }; self?.onFocus(focused) })
        bar.onGeometryChanged = { [weak self] in self?.geometryChanged() }
        bar.onPresentationChanged = { [weak self] _ in self?.onPresentationChanged?() }
        bar.onResizeBegan = { [weak self] in self?.recordInteraction(key: key); self?.onResizeBegan?() }
        bar.onResizeEnded = { [weak self] size in self?.onResizeEnded?(size) }
        return bar
    }

    private func recordInteraction(key: String, anchorID: String? = nil) {
        guard bars[key] != nil else { return }
        if let anchorID { anchorOwners[anchorID] = key }
        guard activeKey != key else { return }
        activeKey = key
        geometryChanged()
    }

    private func geometryChanged() {
        guard !isReconcilingDisplays else { return }
        let areas = visibleDockAreas
        let resting = restingDockAreas
        let activeDisplay = activeDisplayUUID
        guard lastReservedAreas != areas || lastRestingAreas != resting || lastActiveDisplayUUID != activeDisplay else { return }
        // 先提交去重状态，再通知外部；回调同步刷新应用栏时不会重复进入同一变更。
        lastReservedAreas = areas
        lastRestingAreas = resting
        lastActiveDisplayUUID = activeDisplay
        onGeometryChanged?()
    }

    private func installObservers() {
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.reconcileDisplays() }
            }
        }
        if workspaceObservers.isEmpty {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.reconcileDisplays() }
            })
        }
    }
}
