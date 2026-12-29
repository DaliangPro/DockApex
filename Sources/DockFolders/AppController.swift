import AppKit
import Carbon
import CoreGraphics
import Foundation

@main
struct DockFoldersMain {
    @MainActor static func main() {
        if WindowFeed.runIfRequested() { return }
        if DockCalibrationCapture.runIfRequested() { return }
        if DockAutomation.runIfRequested() { return }
        let application = NSApplication.shared
        let controller = AppController()
        application.delegate = controller
        application.setActivationPolicy(.accessory)
        application.run()
        withExtendedLifetime(controller) {}
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var store: ShelfStore!
    private var nativeDock: NativeDockCoordinator!
    private var log: ActivityLog!
    private var statusItem: NSStatusItem!
    private var runtimeTimer: Timer?
    private var trashTimer: Timer?
    private var lastTrashIsEmpty: Bool?
    private var emptyingTrash = false
    private var runtimeObservers: [NSObjectProtocol] = []
    private var dockSettings: NativeDockSettingsWatcher?
    private lazy var fullscreenTracker = FullscreenTracker { [weak self] displays in
        self?.bar.setFullscreenDisplays(displays)
        self?.resumeHiddenDockAfterFullscreen()
        self?.notices.interrupt()
    }
    private var nativeStatuses: [String: NativeDockItemStatus] = [:]
    private lazy var nativeStatusSource = NativeDockStatusSource { [weak self] statuses in
        self?.nativeStatuses = statuses
        self?.panel.updateBadges(statuses.compactMapValues(\.badge))
        self?.refreshBar()
    }
    private var displayItems: [ShelfItem] = []
    private var barItemIDs: [String] = []
    /// barItemIDs 里分隔线右侧（小组件、最小化窗口、文件、废纸篓）从第几个开始。
    private var barFileStart = 0
    private var minimizedWindows: [String: (application: AppReference, window: AppWindowInfo)] = [:]
    private var restoringMinimizedWindows: [String: TimeInterval] = [:]
    private var minimizationTriggerMonitors: [Any] = []
    private static let minimizationTriggerQueue = DispatchQueue(label: "io.daliang.dockfolders.minimize-trigger", qos: .userInteractive)
    private var lastHoveredWindowRefresh: [String: TimeInterval] = [:]
    private let finderPath = "/System/Library/CoreServices/Finder.app"
    private let installedApplications = InstalledApplicationsMonitor()
    /// 引用的应用第一次发现不在原处的时间。更新程序替换应用包时路径会短暂消失：过了短宽限才去找装到别处的同一应用，
    /// 过了移除宽限仍不在就当作卸载移除（用户卸载后图标要尽快消失，原先等 10 分钟被当成 bug）。
    private var missingApplications: [String: TimeInterval] = [:]
    /// 自动移除的应用和它原来的位置。pkg 安装、大型更新可能先删旧包、几分钟后才放新包：30 分钟内同一应用装回来
    /// （原路径或按包名找到），就放回原来的固定位置或分组，不丢位置。
    private var removedApplications: [String: (app: AppReference, placement: ShelfPlacement, removedAt: TimeInterval)] = [:]
    private var applicationCheck: DispatchWorkItem?
    private var dragDeferredApplicationChecks = 0
    private var dragDeferredRuntimeRefreshes = 0
    private static let missingApplicationGrace: TimeInterval = 5
    private static let missingApplicationRemoval: TimeInterval = 10
    private static let removedApplicationMemory: TimeInterval = 1800
    private var isEnding = false
    private var hasEnteredDock = false
    private var terminationTask: Task<Void, Never>?
    private let workArea = DockWorkAreaService()
    /// 悬浮条避让：每个 App 只在第一次挪动时记一条日志，免得语音条每次出现都记。
    private var floatingLogged = Set<String>()
    private lazy var floatingAvoidance = DockFloatingAvoidance(onMove: { [weak self] name, distance in
        Task { @MainActor [weak self] in
            guard let self, self.floatingLogged.insert(name).inserted else { return }
            self.log?.record(String(format: "悬浮窗避让：%@ 的浮窗伸进应用栏，挪开 %.0f 点", name, distance))
        }
    })
    private lazy var classicEdgeGuard = DockEdgeGuard(onDockMove: { [weak self] in
        DispatchQueue.main.async { MainActor.assumeIsolated { self?.deliverClassicEdgePointer() } }
    })
    private var relocatingHiddenDock = false
    /// 经典模式下藏着的系统 Dock 已确认所在的屏（显示器 UUID）。只有它就是应用栏所在屏时才读原生菜单：
    /// 菜单会弹在那块屏的底边上，遮盖也盖在那里。
    private var hiddenDockScreenUUID: String?
    private var hiddenDockAlignment: DispatchWorkItem?
    /// 最近一次对齐量过的布局，以及这个布局下量过的 图标尺寸 → 废纸篓横向差。布局不变就不再对齐；
    /// 量过且不比现在准的尺寸不再回去：尺寸只能取整数，理想值落在两个整数之间时会在两边来回改（10-23 实测累计 1069 次）。
    private var hiddenDockAlignedLayout = ""
    /// 本应用最后一次给藏着的系统 Dock 设的图标尺寸；读到别的值就是用户在系统设置里拖了“大小”滑块。
    private var hiddenTileSizeSet: Double?
    /// 上次读到的系统 Dock 图标尺寸（启动后第一次读到的只作基准，不当作用户改动）。
    private var lastSeenDockTileSize: Double?
    /// 用户最近一次拖“大小”滑块的时刻：停手 1.5 秒内不对齐，免得和滑块抢；跟随记录也等停手后再写一条。
    private var userTileSizeChangedAt: TimeInterval?
    private var nativeSettingsLog: DispatchWorkItem?
    private var hiddenDockErrors: [Double: Double] = [:]
    private var hiddenDockAlignGeneration = 0
    private var hiddenDockAlignmentPending = false
    /// 对齐时最近一次量到的隐藏系统 Dock（仅诊断用；诊断在主线程上写，不现读辅助功能）。
    private var hiddenDockSummary = ""
    private var systemRegion: DockSystemRegionController?
    private var regionWatchdog: URL?
    private var lastDockZeroBroadcastDate = Date()
    private var nativeRegionSettledAt: Date?
    private var tilingHelperSyncTask: Task<Void, Never>?
    private var lastTilingSyncSignature = ""
    private var syncedInputMethodBundles = Set<String>()
    /// 语音条被推过、等着重启的输入法，和最近一次推的时刻；重启后就清掉。
    private var lostInputMethods: [pid_t: TimeInterval] = [:]
    private var lostInputMethodQueuedAt: TimeInterval = 0
    private var inputMethodSyncedAt: [String: TimeInterval] = [:]
    /// 正在退出重开的分屏工具：重开完之前不再同步，它启动时也不当成用户新开的。
    private var relaunchingHelpers: Set<String> = []
    private lazy var missionControlMonitor = DockMissionControlMonitor(onStrayReveal: { [weak self] in self?.hideStrayDock(on: $0) }) { [weak self] active in
        guard let self, !self.isEnding else { return }
        if active {
            self.panel.hide(reason: "mission-control")
            self.filesPanel.hide(reason: "mission-control"); self.widgets.hidePanel()
            self.dropZone.hide(animated: false); self.notices.interrupt()
            WindowPreviewController.shared.hide()
            DockMenuPopover.shared.close()
        }
        self.bar.setMissionControlActive(active)
    }
    private static let backgroundTilingHelperIDs: Set<String> = [
        "com.knollsoft.Rectangle", "com.knollsoft.Hookshot", "com.crowdcafe.windowmagnet"
    ]

    private func markDockZeroBroadcast() {
        lastDockZeroBroadcastDate = Date()
        syncedInputMethodBundles.removeAll()
        if nativeRegionSettledAt != nil {
            nativeRegionSettledAt = nil
            updateCompatibleWorkArea()
        }
    }

    nonisolated private static func isThirdPartyInputMethod(_ app: NSRunningApplication) -> Bool {
        guard app.activationPolicy != .regular, !app.isTerminated,
              let bid = app.bundleIdentifier, !bid.hasPrefix("com.apple."),
              let url = app.bundleURL, url.pathExtension == "app" else { return false }
        let path = url.standardizedFileURL.path
        guard !path.contains(".app/Contents/") else { return false }
        if path.hasPrefix("/Library/Input Methods/")
            || path.hasPrefix(NSHomeDirectory() + "/Library/Input Methods/") {
            return true
        }
        return bid.contains(".inputmethod.")
    }

    private static func currentKeyboardInputSourceID() -> String? {
        guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return nil }
        return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
    }

    @discardableResult
    private static func selectFallbackASCIIInputSource(excluding excludedID: String) -> Bool {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return false }
        var candidate: TISInputSource?
        for src in list {
            guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
            let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
            guard id != excludedID else { continue }
            if id == "com.apple.keylayout.ABC" || id == "com.apple.keylayout.US" {
                return TISSelectInputSource(src) == noErr
            }
            if candidate == nil, id.hasPrefix("com.apple.keylayout.") { candidate = src }
        }
        if let candidate { return TISSelectInputSource(candidate) == noErr }
        return false
    }

    @discardableResult
    private static func selectKeyboardInputSource(id targetID: String) -> Bool {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return false }
        for src in list {
            guard let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
            let id = Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
            if id == targetID {
                return TISSelectInputSource(src) == noErr
            }
        }
        return false
    }

    private static func firstSelectableInputSourceID(forBundleID bundleID: String) -> String? {
        guard let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] else { return nil }
        for src in list {
            guard let idPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { continue }
            let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
            let bundleMatch: Bool
            if let bPtr = TISGetInputSourceProperty(src, kTISPropertyBundleID) {
                let bid = Unmanaged<CFString>.fromOpaque(bPtr).takeUnretainedValue() as String
                bundleMatch = (bid == bundleID)
            } else {
                bundleMatch = (id == bundleID || id.hasPrefix(bundleID + "."))
            }
            guard bundleMatch else { continue }
            if let catPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceCategory) {
                let cat = Unmanaged<CFString>.fromOpaque(catPtr).takeUnretainedValue() as String
                if cat != (kTISCategoryKeyboardInputSource as String) { continue }
            }
            if let selPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsSelectCapable),
               !CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(selPtr).takeUnretainedValue()) {
                continue
            }
            if let enPtr = TISGetInputSourceProperty(src, kTISPropertyInputSourceIsEnabled),
               !CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(enPtr).takeUnretainedValue()) {
                continue
            }
            return id
        }
        return nil
    }
    private lazy var bar = DockDisplayCoordinator(
        onOpen: { [weak self] id, point in self?.openItem(id, point: point) },
        onMerge: { [weak self] source, target in self?.merge(source, into: target) },
        onReorder: { [weak self] id, index in self?.reorder(id, insertion: index) },
        onExternalDrop: { [weak self] drop in self?.handleDrop(drop.urls, target: drop.targetID, applicationReference: drop.isApplicationReference, copyFiles: drop.copyFiles, insertion: drop.insertionIndex) },
        onContext: { [weak self] id in self?.contextMenu(id) ?? NSMenu() },
        onRemove: { [weak self] id in self?.removeItem(id) }
    )
    private lazy var panel: GroupPanelController = GroupPanelController(onChanged: { [weak self] group in self?.updateGroup(group) },
        onVisibility: { [weak self] visible in
            guard let self else { return }
            self.bar.setInteractionHold("group", active: visible)
            if !visible { self.log?.record("收起分组：\(self.panel.lastDismissalReason)") }
        })
    private lazy var filesPanel: FileStackController = FileStackController(onVisibility: { [weak self] visible in
        guard let self else { return }
        self.bar.setInteractionHold("files", active: visible)
        if !visible { self.log?.record("收起文件夹：\(self.filesPanel.lastDismissalReason)") }
    })
    private lazy var widgets: DockWidgetController = {
        let controller = DockWidgetController()
        controller.onRuntimeChange = { [weak self] items in self?.bar.updateRuntime(items); self?.settings.widgetsChanged() }
        controller.onItemsChange = { [weak self] in self?.refreshBar() }
        controller.onModuleChange = { [weak self] module, message in self?.updateModule(module, message: message) }
        controller.onAutomaticChange = { [weak self] module, message in
            guard let self else { return }
            do { try self.store.saveAutomaticChange(module) } catch { self.showError(error); return }
            self.log?.record(message); self.refreshBar()
        }
        controller.onDaysChange = { [weak self] days, message in
            guard let self else { return }
            var next = self.store.configuration; next.days = days.isEmpty ? nil : days
            self.apply(next, message: message)
        }
        controller.onOpenRequest = { [weak self] id in
            guard let self else { return }
            if self.widgets.actsOnClick(id) { self.openWidget(id, byMenu: true) } else { self.openItem(id, point: .zero) }
        }
        controller.onSettingsRequest = { [weak self] id in self?.showSettings(.widgets, widgetID: id) }
        controller.onPanelVisibility = { [weak self] visible in
            guard let self else { return }
            self.bar.setInteractionHold("widget", active: visible)
            if visible { self.panel.hide(reason: "widget"); self.filesPanel.hide(reason: "widget") }
        }
        controller.onDownloads = { [weak self] id, files in self?.notices.add(.download(files, anchorID: id)) }
        controller.onRing = { [weak self] id, length in
            if let length { self?.notices.add(.timer(length: length, anchorID: id)) } else { self?.notices.remove("timer:" + id) }
        }
        return controller
    }()
    private lazy var dropZone = DockDropZoneController(host: .init(
        shelfID: { [weak self] in self?.store.configuration.modules?.first { $0.kind == ShelfModule.fileShelf }?.id },
        spot: { [weak self] id, point in self?.bar.dropZoneSpot(for: id, at: point) },
        claim: { [weak self] id, point in self?.bar.claimDropZone(for: id, at: point) },
        visibility: { [weak self] visible in self?.bar.setInteractionHold("drop-zone", active: visible) },
        drop: { [weak self] action, urls in
            guard let self, let id = self.store.configuration.modules?.first(where: { $0.kind == ShelfModule.fileShelf })?.id,
                  let shelf = self.widgets.widget(for: id) as? FileShelfWidget else { return }
            self.log?.record("投放区：\(action.name)，\(urls.count) 个文件")
            if action == .shelf { shelf.drop(urls) } else { shelf.airDrop(urls) }
        }))
    private lazy var notices = DockNoticeController(host: .init(
        spot: { [weak self] id in
            guard let self, !self.filesPanel.isVisible, !self.widgets.isPanelVisible, !self.dropZone.isVisible, self.panel.currentGroupID == nil else { return .blocked }
            return self.bar.noticeSpot(for: id)
        },
        claim: { [weak self] id in self?.bar.claimNotice(for: id) },
        visibility: { [weak self] visible in self?.bar.setInteractionHold("notice", active: visible) },
        open: { [weak self] notice in self?.openNotice(notice) }))
    private var showsAgentNotices: Bool { store.configuration.options?.agentNotices != false }
    private lazy var hadAgentNotices = showsAgentNotices
    private lazy var settings = SettingsWindowController(widgets: widgets, actions: .init(
        change: { [weak self] message, change in
            guard let self else { return }
            var next = self.store.configuration
            change(&next)
            self.panel.hide()
            self.apply(next, message: message)
        },
        size: { [weak self] value, finished in self?.sizeChanged(value, finished: finished) },
        magnification: { [weak self] value, finished in self?.magnificationSliderChanged(value, finished: finished) },
        glass: { [weak self] value, finished in self?.glassSliderChanged(value, finished: finished) },
        display: { [weak self] mode, uuid in self?.selectDisplay(mode: mode, uuid: uuid) },
        groups: { [weak self] in self?.updateGroups($0) },
        dissolve: { [weak self] in self?.dissolveGroup($0) },
        createGroup: { [weak self] in self?.createGroup($0) },
        addWidget: { [weak self] in self?.addModule($0, span: $1) },
        updateWidget: { [weak self] in self?.updateModule($0, message: $1) },
        removeWidget: { [weak self] in self?.removeItem($0) },
        toggleLogin: { [weak self] in
            do { try LoginItemService.toggle(); self?.log.record("登录时打开：\(LoginItemService.statusText)") }
            catch { self?.showError(error) }
        },
        testAgentNotice: { [weak self] in self?.testAgentNotice($0) }))

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let data = AppDataLocation.dataDirectory
            // 安装版第一次运行时“应用支持”里还没有这个目录；先建好，日志才写得进去。
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            log = ActivityLog(root: data)
            // 同一时间只能有一份在管系统 Dock。会话互斥只看本 Data 目录，另一份构建（例如公开仓库的克隆）的 Data 在别处：
            // 两份同时运行会把对方改过的自动隐藏、图标尺寸记成原值，都退出后系统 Dock 停在隐藏状态。
            if let other = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
                .first(where: { $0.processIdentifier != getpid() }) {
                log.record("另一份 DockApex 正在运行（\(other.bundleURL?.path ?? "pid \(other.processIdentifier)")），本份不启动。")
                isEnding = true
                NSApp.terminate(nil)
                return
            }
            MainThreadStallMonitor.shared.start { [weak self] message in self?.log.record(message) }
            // 先恢复没有主进程的旧会话；即便布局文件损坏，也不会让旧的隐藏状态遗留。
            let recovery = NativeDockRecovery.Location(dataDirectory: data)
            if FileManager.default.fileExists(atPath: recovery.state.path) {
                try NativeDockRecovery.withLock(at: recovery) {
                    let session = try NativeDockRecovery.loadCurrent(at: recovery).session
                    if session.phase != .inactive && !NativeDockRecovery.ownerIsAlive(session) {
                        try NativeDockRecovery.restoreLocked(at: recovery, expectedID: session.id)
                    }
                }
            }
            TilingHelperGapRecovery.recoverOrphanedSessionIfNeeded(dataDirectory: data)
            store = try ShelfStore(root: data, initial: importNativeApplications())
            lastTrashIsEmpty = trashIsEmpty
            var migrated = store.configuration
            if migrated.options == nil { migrated.options = nativeOptions() }
            if migrated.files == nil { migrated.files = nativeFiles() }
            if migrated.recentApplications == nil { migrated.recentApplications = [] }
            try store.save(migrated, recordUndo: false)
            guard let watchdog = Bundle.main.url(forResource: "DockRestoreAgent", withExtension: nil) else {
                throw DockFoldersError.message("缺少系统 Dock 恢复程序，请重新构建。")
            }
            nativeDock = NativeDockCoordinator(dataDirectory: data, watchdogExecutable: watchdog)
            makeMenus()
            workArea.onEvent = { [weak self] event in
                let name = NSRunningApplication(processIdentifier: event.pid)?.localizedName ?? "pid \(event.pid)"
                self?.log.record("窗口避让：\(name) \(event.text)")
            }
            bar.onGeometryChanged = { [weak self] in self?.updateWorkArea() }
            dropZone.start()
            startAgentNotices()
            bar.onResizeBegan = { [weak self] in self?.panel.hide(); self?.filesPanel.hide(); self?.widgets.hidePanel() }
            bar.onResizeEnded = { [weak self] size in self?.sizeChanged(Double(size), finished: true) }
            bar.onPresentationChanged = { [weak self] in
                guard let self else { return }
                if self.bar.isAnyBarHovered { self.refreshHoveredWindowCaches() }
            }
            if let host = Bundle.main.url(forResource: "DockTileHost", withExtension: nil) {
                DockTilePluginService.shared.configure(directory: data.appendingPathComponent("DockTiles", isDirectory: true), helper: host)
                DockTilePluginService.shared.onChange = { [weak self] path in self?.dockTileChanged(path) }
            }
            // 先不显示应用栏：系统 Dock 此刻还露着，稍后还可能露出来挪屏，等它藏好再滑出来。
            holdBar(for: Self.startupBarHold)
            startupHoldDeadline = ProcessInfo.processInfo.systemUptime + Self.startupBarHold
            refreshBar()
            if let store, let group = store.configuration.groups.first { panel.prewarm(group) }
            regionWatchdog = watchdog
            do { try enterNativeMode() } catch { releaseBar(); throw error }
            hasEnteredDock = true
            if !mayRelocateAfterDockRestart { DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.releaseBar() } }
            updateWorkArea()
            workArea.start()
            floatingAvoidance.onWindowEvent = { [weak self] pids in self?.workArea.requestWindowUpdate(priorityPIDs: pids) }
            floatingAvoidance.onInputBarLift = { [weak self] pid in self?.inputBarLifted(pid) }
            floatingAvoidance.startObserving()
            // 窗口让位和浮窗避让按需向子进程读取窗口列表，主程序退出时它跟着退出。
            WindowListFeed.shared.start()
            WindowSwitcher.shared.log = { [weak self] message in self?.log.record(message) }
            WindowSwitcher.shared.setEnabled(store.configuration.options?.windowSwitcher != false)
            installRuntimeObservers()
            dockSettings = NativeDockSettingsWatcher { [weak self] values in
                Task { @MainActor [weak self] in self?.followNativeSettings(values) }
            }
            dockSettings?.start()
            // 系统设置在前台时直接向系统 Dock 实时读，拖滑块时应用栏跟着变；离开系统设置就停。
            let settingsID = "com.apple.systempreferences"
            dockSettings?.setLive(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == settingsID)
            runtimeObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let active = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == settingsID
                MainActor.assumeIsolated { self?.dockSettings?.setLive(active) }
            })
            ShelfRunningApplications.shared.onRegularTerminated = { [weak self] app in self?.rememberRecentApplication(app) }
            ShelfRunningApplications.shared.onChange = { [weak self] in
                guard let self, !self.isEnding, self.terminationTask == nil else { return }
                self.pruneRecentApplications()
                self.refreshBar()
                self.refreshWindowCaches()
                BackgroundApplications.shared.refresh()
            }
            BackgroundApplications.shared.onChange = { [weak self] in
                guard let self, !self.isEnding, self.terminationTask == nil else { return }
                self.refreshBar()
            }
            BackgroundApplications.shared.refresh()
            pruneRecentApplications()
            DockMotionSurface.onHoverChanged = { [weak self] id in self?.barHoverChanged(id) }
            WindowPreviewController.shared.onShown = { [weak self] in self?.bar.hideNameHints(); self?.panel.hideMemberNameHint() }
            MinimizedWindowThumbnails.shared.onChange = { [weak self] id in self?.minimizedThumbnailChanged(id) }
            // 等启动时的换屏和首次布局过去再预热。
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated { MinimizedWindowThumbnails.shared.warmUp() } }
            DockMotionSurface.opensPanelInsteadOfMenu = { [weak self] id in
                guard let self else { return false }
                if id == "system:trash" { self.filesPanel.whenTrashReady { [weak self] in self?.showTrashPanel() }; return true }
                return false
            }
            DockMotionSurface.scrolledModule = { [weak self] id, step in self?.widgets.scroll(id, step: step) }
            filesPanel.onEmptyTrash = { [weak self] in self?.emptyTrash() }
            DockMotionSurface.openGroupTarget = { [weak self] in
                guard let self, let id = self.panel.currentGroupID, let frame = self.panel.presentedFrame else { return nil }
                return (ShelfItem.group(id).id, frame)
            }
            GroupPanelController.log = { [weak self] message in self?.log.record(message) }
            DockMotionSurface.logDrop = { [weak self] message in self?.log.record(message) }
            DockMotionSurface.previewGroupIncoming = { [weak self] point in self?.panel.previewIncoming(at: point) }
            DockMotionSurface.groupIncomingLanding = { [weak self] in self?.panel.incomingLandingRect() }
            GroupPanelController.referenceDragMoved = { [weak self] point in self?.bar.updateReferenceDrag(at: point) }
            GroupPanelController.referenceDropped = { [weak self] url, point in self?.bar.dropReference(url, at: point) ?? false }
            nativeStatusSource.start()
            fullscreenTracker.start()
            AppWindowService.shared.log = { [weak self] message in self?.log.record(message) }
            AppWindowService.shared.onChange = { [weak self] minimizedChanged in
                if minimizedChanged { self?.refreshBar() }
                self?.workArea.requestWindowUpdate()
            }
            refreshWindowCaches()
            log.record("独立应用栏启动；布局 \(store.configuration.items.count) 个入口；\(store.configuration.groups.count) 个分组")
            if let message = LoginItemService.registerOnFirstLaunch() { log.record(message) }
            LoginItemService.refresh()
            UpdateChecker.shared.onChange = { [weak self] release in
                if let release { self?.log.record("有新版本 \(release.version)") }
            }
            UpdateChecker.shared.start()
            runtimeTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if CGEventSource.buttonState(.combinedSessionState, button: .left) {
                        self.dragDeferredRuntimeRefreshes += 1
                        return
                    }
                    self.refreshWindowCaches(); self.refreshBar()
                    self.resumeHiddenDockAfterFullscreen()
                }
            }
            // 访达改变废纸篓状态时只改系统 Dock 的偏好、不发通知；每 0.5 秒在后台看一次（同步偏好要等 cfprefsd），
            // 变了才回主线程重画。
            trashTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                DispatchQueue.global(qos: .utility).async {
                    let empty = AppController.readTrashIsEmpty()
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, empty != self.lastTrashIsEmpty else { return }
                            self.lastTrashIsEmpty = empty
                            self.filesPanel.reloadTrash()
                            self.log.record("废纸篓变为\(empty == true ? "空" : empty == false ? "满" : "未知")")
                            self.refreshBar()
                        }
                    }
                }
            }
            installedApplications.onChange = { [weak self] paths in self?.installedApplicationsChanged(paths) }
            // 启动时也核对一次：应用没运行期间卸载、移动的应用同样要处理。
            scheduleApplicationCheck(after: 1)
        } catch {
            classicEdgeGuard.setZones([])
            _ = systemRegion?.stopAndRestore()
            try? nativeDock?.restore()
            bar.hide()
            showError(error)
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationTask != nil { return .terminateLater }
        guard !isEnding else { return .terminateNow }
        NativeDockGeometry.cancelPush()
        terminationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.missionControlMonitor.stop()
            self.classicEdgeGuard.setZones([])
            self.floatingAvoidance.stop()
            await self.workArea.stopAndRestore()
            _ = self.systemRegion?.stopAndRestore()
            do {
                try self.nativeDock?.restore()
                self.isEnding = true
                self.terminationTask = nil
                sender.reply(toApplicationShouldTerminate: true)
            } catch {
                self.terminationTask = nil
                _ = self.systemRegion?.start(areas: self.bar.restingDockAreas, preferredDisplayUUID: self.bar.activeDisplayUUID)
                self.updateWorkArea()
                self.workArea.start()
                if self.hasEnteredDock { self.missionControlMonitor.start() }
                self.showError(error)
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        tilingHelperSyncTask?.cancel(); tilingHelperSyncTask = nil
        for monitor in minimizationTriggerMonitors { NSEvent.removeMonitor(monitor) }
        minimizationTriggerMonitors.removeAll()
        // 没启动起来（例如另一份已在运行）就什么都不碰，免得为收尾现建面板、记一条误导的“已恢复”。
        guard store != nil else { return }
        ShelfRunningApplications.shared.onChange = nil
        ShelfRunningApplications.shared.stop()
        BackgroundApplications.shared.stop()
        WindowSwitcher.shared.setEnabled(false)
        WindowListFeed.shared.stop()
        runtimeTimer?.invalidate(); trashTimer?.invalidate()
        missionControlMonitor.stop()
        nativeStatusSource.stop()
        fullscreenTracker.stop()
        AppWindowService.shared.stopObserving()
        panel.hide(animated: false)
        filesPanel.hide(animated: false)
        widgets.hidePanel(animated: false)
        dropZone.stop(); notices.stop()
        bar.hide()
        log?.record("正常退出，系统 Dock 已恢复")
    }

    private func importNativeApplications() -> ShelfConfiguration {
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        let tiles = CFPreferencesCopyAppValue("persistent-apps" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] ?? []
        var apps = tiles.compactMap { tile -> AppReference? in
            guard let url = DockLayout.appURL(in: tile), var app = AppReference(url: url) else { return nil }
            if let label = (tile["tile-data"] as? [String: Any])?["file-label"] as? String, !label.isEmpty { app.name = label }
            return app
        }
        apps.removeAll { $0.path.contains("/Data/Entries/") || $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        if let finder = AppReference(url: URL(fileURLWithPath: finderPath)) {
            apps.removeAll { $0.path == finder.path }
            apps.insert(finder, at: 0)
        }
        let orientation = CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String
        var configuration = ShelfConfiguration(items: apps.map(ShelfItem.app), position: DockPosition(rawValue: orientation ?? "bottom") ?? .bottom)
        // 新装默认只放收纳栏：拖入拖出不要权限；要日历权限的“今天”由用户自己添加。
        if let shelf = DockWidgetController.kind(ShelfModule.fileShelf) {
            configuration.modules = [ShelfModule(kind: shelf.kind, span: shelf.defaultSpan)]
        }
        return configuration
    }

    private func nativeOptions() -> ShelfOptions {
        func preference(_ key: String) -> Any? { CFPreferencesCopyAppValue(key as CFString, "com.apple.dock" as CFString) }
        return ShelfOptions(iconSize: min(96, max(24, (preference("tilesize") as? Double) ?? 48)),
                            maximumIconSize: min(128, max(32, (preference("largesize") as? Double) ?? 64)),
                            magnification: (preference("magnification") as? Bool) ?? false,
                            showRunningIndicators: (preference("show-process-indicators") as? Bool) ?? true,
                            showRecentApplications: (preference("show-recents") as? Bool) ?? true,
                            animateLaunching: (preference("launchanim") as? Bool) ?? true,
                            minimizeToApplication: (preference("minimize-to-application") as? Bool) ?? false)
    }

    /// 系统设置里改了程序坞的大小、放大、运行指示、启动动画或最小化方式：经典模式下应用栏跟着变。
    /// 退出过程中不跟随设置变化，不算一步可撤销的布局更改。
    private func followNativeSettings(_ values: NativeDockSettingsWatcher.Values) {
        guard let store, canAdjustHiddenDock else { return }
        var next = store.configuration
        var options = next.options ?? nativeOptions()
        let before = options
        // “大小”：系统 Dock 的图标尺寸平时由本应用调来对准最小化落点。读到的既不是上次的值、也不是本应用设的值，
        // 就是用户拖了滑块：应用栏图标跟着变，停手后再把系统 Dock 调回对准落点的尺寸，滑块随之跳回（10-25 用户选定）。
        // 启动后第一次读到的只作基准。
        if let tile = values.tileSize {
            let previous = lastSeenDockTileSize
            lastSeenDockTileSize = tile
            if let previous, abs(tile - previous) >= 1, hiddenTileSizeSet.map({ abs(tile - $0) >= 1.5 }) ?? true {
                options.iconSize = min(max(tile, 16), 128)
                userTileSizeChangedAt = ProcessInfo.processInfo.systemUptime
                missionControlMonitor.suppressInternalDockReveal(for: 2.2)
                do { try nativeDock.updateOriginal("tilesize", to: tile) } catch { log?.record("未更新系统 Dock 图标尺寸的原值：\(error.localizedDescription)") }
            }
        }
        options.magnification = values.magnification
        options.maximumIconSize = max(values.largeSize, options.iconSize)
        options.showRunningIndicators = values.showRunningIndicators
        options.animateLaunching = values.animateLaunching
        // 没存过（nil）与关等价，不为它多存一次。
        if (before.minimizeToApplication == true) != values.minimizeToApplication { options.minimizeToApplication = values.minimizeToApplication }
        guard options != before else { return }
        next.options = options
        do { try store.save(next, recordUndo: false) } catch { log?.record("跟随系统设置失败：\(error.localizedDescription)"); return }
        refreshBar()
        // 拖滑块时每 0.2 秒都可能变一次，记录等停下 1 秒后写一条。
        nativeSettingsLog?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let options = self.store?.configuration.options else { return }
            func onOff(_ value: Bool) -> String { value ? "开" : "关" }
            self.log?.record("系统设置里的程序坞选项变了，应用栏已跟随：大小 \(Int(options.iconSize)) 点、放大 \(onOff(options.magnification))"
                + "（\(Int(options.maximumIconSize)) 点）、运行指示 \(onOff(options.showRunningIndicators))、启动动画 \(onOff(options.animateLaunching))、"
                + "最小化到应用程序图标 \(onOff(options.minimizeToApplication == true))")
        }
        nativeSettingsLog = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    private func nativeFiles() -> [ShelfFile] {
        let tiles = CFPreferencesCopyAppValue("persistent-others" as CFString, "com.apple.dock" as CFString) as? [[String: Any]] ?? []
        return tiles.compactMap { tile in
            guard let data = tile["tile-data"] as? [String: Any], let file = data["file-data"] as? [String: Any],
                  let value = file["_CFURLString"] as? String,
                  let url = value.hasPrefix("file:") ? URL(string: value) : (value.hasPrefix("/") ? URL(fileURLWithPath: value) : nil) else { return nil }
            return ShelfFile(url: url)
        }
    }

    private func installRuntimeObservers() {
        installMinimizationTriggerMonitors()
        let center = NSWorkspace.shared.notificationCenter
        // 本机诊断入口：只把几何、帧时序和交互状态写入项目 Data/Diagnostics，不读取窗口内容。
        runtimeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("io.daliang.dockfolders.write-diagnostics"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.writeRuntimeDiagnostics() }
        })
        // 本机帧率自测：应用栏沿虚拟指针扫动 3 秒，不移动真实鼠标；结束后用诊断入口读帧时序。
        runtimeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("io.daliang.dockfolders.sweep-benchmark"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.bar.runSweepBenchmark(duration: 3) }
        })
        // 本机验收：收起应用栏弹出的右键菜单。测试脚本弹出菜单后用它关掉，不用发按键、也不用点别处
        // （10-25 点应用栏空白处收菜单时，图标正在放大，点到了访达）。
        runtimeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("io.daliang.dockfolders.close-menus"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DockMenuPopover.shared.close() }
        })
        // 分组图标先用了旧图（成员还没按当前外观预取好）时，预取完再刷新一次，换上新图。
        DockIconProvider.shared.onGroupIconsWarmed = { [weak self] in self?.refreshBar() }
        // 分组图标是按外观画好的位图，切换深浅色后重新取一次（通知早于外观生效，稍等再刷新）。
        runtimeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                DockLook.syncSystemOwners()
                self?.refreshBar()
            }
        })
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.didWakeNotification] {
            runtimeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let launchedApp = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let appURL = launchedApp?.bundleURL
                let launchedID = launchedApp?.bundleIdentifier
                let isLaunch = note.name == NSWorkspace.didLaunchApplicationNotification
                let invalidatesIcon = isLaunch || note.name == NSWorkspace.didTerminateApplicationNotification
                let changesRunningCache = note.name != NSWorkspace.activeSpaceDidChangeNotification && note.name != NSWorkspace.didWakeNotification
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if invalidatesIcon, let appURL {
                        DockIconProvider.shared.invalidate(appPath: appURL.standardizedFileURL.resolvingSymlinksInPath().path)
                    }
                    if launchedID == "com.apple.dock" {
                        self.missionControlMonitor.notifyDockProcessMayHaveChanged()
                    }
                    if isLaunch, let launchedID, Self.backgroundTilingHelperIDs.contains(launchedID),
                       !self.relaunchingHelpers.contains(launchedID),
                       self.hiddenDockScreenUUID != nil, !self.relocatingHiddenDock {
                        self.scheduleTilingHelperSync()
                    }
                    // 应用事件已由共享缓存合并刷新；此处只保留空间／唤醒事件的补充更新。
                    if !changesRunningCache {
                        self.refreshBar()
                        self.refreshWindowCaches()
                    }
                }
            })
        }
        runtimeObservers.append(NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.panel.hide(reason: "screen-parameters"); self?.filesPanel.hide(reason: "screen-parameters"); self?.widgets.hidePanel(); self?.refreshBar()
            }
        })
        // 只听真正的显示器重新配置：系统 Dock 显隐、预留区变化也会发屏幕参数通知，听那个会被自己挪屏触发。
        CGDisplayRegisterReconfigurationCallback({ _, flags, info in
            guard let info, !flags.contains(.beginConfigurationFlag) else { return }
            let controller = Unmanaged<AppController>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { controller.scheduleHiddenDockRecheck() } }
        }, Unmanaged.passUnretained(self).toOpaque())
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            runtimeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleHiddenDockRecheck() }
            })
        }
        runtimeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSelectedKeyboardInputSourceChanged() }
        })
        // 系统 Dock 重启（崩溃或被系统重启）后也回到内建屏；刚启动的头两秒不响应开关与推边，等 3 秒。
        // 系统 Dock 由 launchd 拉起，不发应用启动通知（实测），只能看运行中应用列表的增项。
        dockPID = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        dockLaunchObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
                    guard let pid, pid != self.dockPID else { return }
                    self.dockPID = pid
                    self.missionControlMonitor.notifyDockProcessMayHaveChanged()
                    self.scheduleHiddenDockRecheck(after: 3)
                }
            }
        }
    }
    private var dockLaunchObservation: NSKeyValueObservation?
    private var dockPID: pid_t?

    private func handleSelectedKeyboardInputSourceChanged() {
        guard canAdjustHiddenDock, !relocatingHiddenDock, !hiddenDockAlignmentPending,
              !bar.restingDockAreas.isEmpty,
              let sourceID = Self.currentKeyboardInputSourceID() else { return }
        let settledThreshold = nativeRegionSettledAt ?? lastDockZeroBroadcastDate.addingTimeInterval(0.3)
        let hasUnsyncedActiveIM = NSWorkspace.shared.runningApplications.contains { app in
            // 先比包名，只对当前这个输入法查安装位置：逐个应用都查时，每次切换输入法主线程要卡几十毫秒。
            guard let bid = app.bundleIdentifier,
                  sourceID == bid || sourceID.hasPrefix(bid + "."),
                  !syncedInputMethodBundles.contains(bid),
                  Self.isThirdPartyInputMethod(app) else { return false }
            guard let launched = app.launchDate else { return true }
            return launched <= settledThreshold
        }
        if hasUnsyncedActiveIM {
            scheduleTilingHelperSync()
        }
    }

    /// 语音条要靠我们推，说话时它每换一次文字就压回底部一次，看着一直在闪；让输入法重启一次才能重新知道占位（12-27 实测）。
    private func inputBarLifted(_ pid: pid_t) {
        let now = ProcessInfo.processInfo.systemUptime
        let isNew = lostInputMethods.updateValue(now, forKey: pid) == nil
        guard isNew || now - lostInputMethodQueuedAt >= 60 else { return }
        lostInputMethodQueuedAt = now
        if isNew, let app = NSRunningApplication(processIdentifier: pid), Self.isThirdPartyInputMethod(app) {
            let held = app.launchDate.map { String(format: "，启动 %.0f 秒后", Date().timeIntervalSince($0)) } ?? ""
            log?.record("输入法 \(app.localizedName ?? "") 丢了屏幕占位\(held)，空闲时重新同步")
        }
        scheduleTilingHelperSync()
    }

    /// 被动监听黄色最小化按钮按下、双击标题栏最小化与 ⌘M：不在主线程调辅助功能，也不拦截系统事件，
    /// 只在用户发起最小化的瞬间让应用栏提前滑开右侧空位迎接缩放落入的窗口。
    private func installMinimizationTriggerMonitors() {
        guard minimizationTriggerMonitors.isEmpty else { return }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .keyDown, .flagsChanged], handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handlePotentialMinimizationTrigger(event) }
        }) {
            minimizationTriggerMonitors.append(monitor)
        }
    }

    private func handlePotentialMinimizationTrigger(_ event: NSEvent) {
        guard !isEnding, terminationTask == nil else { return }
        if event.type == .flagsChanged {
            floatingAvoidance.nudgeSoon()
            return
        }
        if event.type == .keyDown, !event.modifierFlags.intersection([.command, .option, .control, .function]).isEmpty {
            floatingAvoidance.nudgeSoon()
        }
        guard store?.configuration.options?.minimizeToApplication != true else { return }
        if event.type == .keyDown {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard event.keyCode == 46, flags == .command || flags == [.command, .option],
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.processIdentifier != getpid(), front.bundleIdentifier != "com.apple.dock" else { return }
            let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
            let targetPoint: CGPoint? = AppWindowService.shared.cachedSnapshots
                .first(where: { $0.snapshot.processIdentifier == front.processIdentifier })?
                .snapshot.windows.first(where: { !$0.isMinimized && ($0.isFocused || $0.isMain) })?
                .quartzFrame.map { CGPoint(x: $0.midX, y: primaryHeight - $0.midY) } ?? NSEvent.mouseLocation
            bar.anticipateMinimization(nearAppKitPoint: targetPoint)
            return
        }
        guard event.type == .leftMouseDown, AXIsProcessTrusted() else { return }
        let appKitPoint = NSEvent.mouseLocation
        guard !bar.containsScreenPoint(appKitPoint) else { return }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let quartzPoint = CGPoint(x: appKitPoint.x, y: primaryHeight - appKitPoint.y)
        let clickCount = event.clickCount
        let eventWindow = event.cgEvent.map {
            CGWindowID(truncatingIfNeeded: $0.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent))
        } ?? 0
        Self.minimizationTriggerQueue.async { [weak self] in
            guard Self.isMinimizationClickTarget(atQuartzPoint: quartzPoint, clickCount: clickCount, eventWindow: eventWindow) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, !self.isEnding,
                          self.store?.configuration.options?.minimizeToApplication != true else { return }
                    self.bar.anticipateMinimization(nearAppKitPoint: appKitPoint)
                }
            }
        }
    }

    /// 只向被点窗口所属的应用查询，不用全系统查询：全系统查询命中本应用自己的界面（菜单栏图标、应用栏）时，
    /// 系统会在当前后台线程直接调用本应用的界面对象，12-19 至 12-21 因此闪退 7 次。
    nonisolated private static func isMinimizationClickTarget(atQuartzPoint point: CGPoint, clickCount: Int, eventWindow: CGWindowID) -> Bool {
        guard let owner = MinimizationClickTarget.owner(at: point, eventWindow: eventWindow,
                                                        windows: WindowListFeed.shared.windows(), ownPID: getpid()) else { return false }
        let application = AXUIElementCreateApplication(owner)
        AXUIElementSetMessagingTimeout(application, 0.05)
        var target: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &target) == .success,
              let element = target else { return false }
        AXUIElementSetMessagingTimeout(element, 0.05)
        var subroleValue: CFTypeRef?
        let subrole = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleValue) == .success
            ? (subroleValue as? String) : nil
        if subrole == (kAXMinimizeButtonSubrole as String) { return true }
        guard clickCount == 2 else { return false }
        if let subrole, [kAXCloseButtonSubrole as String, kAXZoomButtonSubrole as String, kAXFullScreenButtonSubrole as String].contains(subrole) {
            return false
        }
        let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
        let doubleClickMinimizes = (global?["AppleActionOnDoubleClick"] as? String) == "Minimize"
            || (global?["AppleMiniaturizeOnDoubleClick"] as? Bool) == true
        guard doubleClickMinimizes else { return false }
        var roleValue: CFTypeRef?
        let role = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue) == .success
            ? (roleValue as? String) : nil
        return role == (kAXWindowRole as String) || role == (kAXToolbarRole as String) || role == (kAXStaticTextRole as String)
    }

    /// 经典模式：显示器重新配置（睡眠唤醒、插拔、改分辨率）或系统 Dock 重启后，它会回到内建屏；运行中改过它的
    /// 图标尺寸留下的强制显示还会让它露出来（10-19 实测：19:22 回到内建屏，22:42 唤醒后露出）。停稳后重新开启
    /// 自动隐藏（实测立即收起），不在应用栏所在屏就再挪过去。
    private var hiddenDockRecheck: DispatchWorkItem?
    private var lastDisplayChange: TimeInterval = 0
    private func scheduleHiddenDockRecheck(after delay: TimeInterval = 1.5) {
        guard hasEnteredDock else { return }
        lastDisplayChange = ProcessInfo.processInfo.systemUptime
        // 显示器重新配置或系统 Dock 重启后它会回到内建屏，挪回来之前不读原生菜单。
        hiddenDockScreenUUID = nil; updateClassicEdgeGuard()
        hiddenDockRecheck?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, hasEnteredDock, nativeDock.isActive, !relocatingHiddenDock,
                  terminationTask == nil, !isEnding else { return }
            missionControlMonitor.suppressInternalDockReveal(for: 1.4)
            dockAutoHide.hide()
            markDockZeroBroadcast()
            relocateHiddenDock()
        }
        hiddenDockRecheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 悬停到某个图标时只刷新它的窗口缓存；最小化窗口不必等 10 秒兜底。
    private func refreshHoveredWindowCaches() {
        guard let store, let id = bar.hoveredItemID else { return }
        let apps: [AppReference]
        if let item = store.configuration.items.first(where: { $0.id == id }), case .app(let app) = item {
            apps = [app]
        } else {
            apps = store.configuration.apps(for: id)
        }
        let now = ProcessInfo.processInfo.systemUptime
        for app in apps where now - (lastHoveredWindowRefresh[app.path] ?? 0) > 2 {
            lastHoveredWindowRefresh[app.path] = now
            AppWindowService.shared.refresh(app)
        }
    }

    private func refreshWindowCaches() {
        let apps = ShelfRunningApplications.shared.regularReferences.filter { $0.bundleIdentifier != Bundle.main.bundleIdentifier }
        AppWindowService.shared.refreshRunningApplications(apps)
    }

    private func enterNativeMode() throws {
        try nativeDock.enter()
        lastDockZeroBroadcastDate = Date()
        nativeRegionSettledAt = nil
        syncedInputMethodBundles.removeAll()
        missionControlMonitor.suppressInternalDockReveal(for: 2.6)
        missionControlMonitor.start()
        guard let regionWatchdog, let store else { return }
        let region = DockSystemRegionController(dataDirectory: store.root, watchdogExecutable: regionWatchdog)
        systemRegion = region
        region.onStateChanged = { [weak self, weak region] in
            guard let self, let region, self.systemRegion === region,
                  self.terminationTask == nil, !self.isEnding else { return }
            self.updateCompatibleWorkArea()
        }
        region.start(areas: bar.restingDockAreas, preferredDisplayUUID: bar.activeDisplayUUID)
        // 系统 Dock 重启后回到内建屏；藏着时最小化会缩向它所在的屏，挪到应用栏所在屏。
        // 进入经典模式时系统 Dock 刚重启，头一两秒不响应开关与推边（实测 1 秒时约一半失败），等 2.5 秒再挪。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.relocateHiddenDock() }
    }

    /// 经典模式：藏着的系统 Dock 不响应推边换屏（实测推两次不动）。临时关掉自动隐藏（CoreDock 即时开关，
    /// 不重启 Dock）让它露出来，在应用栏所在屏底边露在外面的一段推指针 1.2 秒（推完放回），再恢复隐藏。约 2 秒。
    /// 没挪成就隔 1.5 秒再试，最多 3 次；按着鼠标或指针 1 秒内动过时顺延，免得和用户抢指针。
    /// 推边要压满约一个弹出延迟才换屏（延迟 3600 秒时推不动），所以经典模式延迟只设 1 秒。
    /// 推之前还要放开目标屏的边缘拦截、交还预留区：我们登记在目标屏的预留区会让系统认定 Dock 已在那块屏，
    /// 推边不再换屏（实测登记后推不动、撤掉一推就过去）。推完恢复。
    /// 经典模式下还能改系统 Dock：挪屏、对齐尺寸的回调都有延迟，期间可能已开始退出。
    /// 退出流程会把自动隐藏和图标尺寸恢复成用户原值，之后再改会让系统 Dock 停在隐藏状态或尺寸不对。
    private var canAdjustHiddenDock: Bool {
        nativeDock.isActive && terminationTask == nil && !isEnding
    }

    /// 系统 Dock 藏好之前应用栏让开。到点一定放出来，任何一步没走完都不会让应用栏一直不见。
    private static let startupBarHold: TimeInterval = 8
    private var barHold: DispatchWorkItem?
    /// 应用栏让开期间系统 Dock 还没放稳，这时同步输入法和分屏工具，放稳后又得再重启它们一次。先记下，放出来再做。
    private var tilingSyncWaitsForBar = false
    private var startupHoldDeadline: TimeInterval = 0
    private func holdBar(for timeout: TimeInterval) {
        barHold?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.releaseBar() }
        barHold = work
        bar.setSuspended(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: work)
    }
    private func releaseBar() {
        barHold?.cancel(); barHold = nil
        startupHoldDeadline = 0
        bar.setSuspended(false)
        guard tilingSyncWaitsForBar else { return }
        tilingSyncWaitsForBar = false
        // 放到下一拍：挪好屏的调用方接着会对齐尺寸，那时由对齐结束后同步，这里就不重复。
        DispatchQueue.main.async { [weak self] in self?.scheduleTilingHelperSync() }
    }
    /// 系统 Dock 重启后回到内建屏；只有一块屏或应用栏就在内建屏时不用挪，应用栏不必多等。
    private var mayRelocateAfterDockRestart: Bool {
        guard NSScreen.screens.count > 1, let uuid = bar.activeDisplayUUID,
              let id = DockDisplayCoordinator.availableDisplays.first(where: { $0.uuid == uuid })?.displayID else { return false }
        return CGDisplayIsBuiltin(id) == 0
    }

    private lazy var dockAutoHide = DockAutoHideKeeper(
        isBlocked: { [weak self] in self?.isBarScreenFullscreen == true },
        isAllowed: { [weak self] in self?.canAdjustHiddenDock == true && self?.relocatingHiddenDock == false },
        onRetry: { [weak self] in self?.log?.record($0) })
    /// 应用栏所在屏此刻是全屏页面。直接问窗口服务，不等跟踪器的下一次采样。
    private var isBarScreenFullscreen: Bool {
        guard let uuid = bar.activeDisplayUUID,
              let id = DockDisplayCoordinator.availableDisplays.first(where: { $0.uuid == uuid })?.displayID else { return false }
        return FullscreenSpaceReader.fullscreenDisplays([id])?.contains(id) ?? fullscreenTracker.activeDisplayIDs.contains(id)
    }
    /// 全屏里挪屏、改尺寸会让系统 Dock 露出来又收不回去：先记下，退出全屏后从挪屏那一步接着做。
    private var hiddenDockWaitsForDesktop = false
    private func resumeHiddenDockAfterFullscreen() {
        guard hasEnteredDock, !isBarScreenFullscreen else { return }
        dockAutoHide.retryIfPending()
        if strayDockWaitsForDesktop {
            strayDockWaitsForDesktop = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, missionControlMonitor.isDockShown else { return }
                hideStrayDock(on: bar.activeDisplayUUID.flatMap { uuid in NSScreen.screens.first { DockDisplayDescriptor.uuid(for: $0) == uuid } })
            }
        }
        guard hiddenDockWaitsForDesktop else { return }
        hiddenDockWaitsForDesktop = false
        // 等退出全屏的动画走完。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.relocateHiddenDock() }
    }

    private var strayDockWaitsForDesktop = false
    private var strayDockHides: [TimeInterval] = []
    private var checkingStrayDock = false
    /// 藏着的系统 Dock 窗口自己上了屏（见 StrayDockReveal）：在后台读它那一条的位置，真的露出来了才收。
    private func hideStrayDock(on screen: NSScreen?) {
        guard hasEnteredDock, canAdjustHiddenDock, !relocatingHiddenDock, !checkingStrayDock, let store, let screenFrame = screen?.frame else { return }
        guard !isBarScreenFullscreen else { strayDockWaitsForDesktop = true; return }
        let position = store.configuration.position
        checkingStrayDock = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let frame = NativeDockGeometry.readNativeDock(includesTiles: false)?.frame
            await MainActor.run { [weak self] in
                guard let self else { return }
                checkingStrayDock = false
                guard let frame, StrayDockReveal.isBarVisible(frame, on: screenFrame, position: position) else { return }
                hideVisibleStrayDock()
            }
        }
    }
    /// 自动隐藏本来就开着，再设一次“开”会被系统 Dock 当成重复设置跳过，要先关再开（12-24 实测约 16 毫秒收好，
    /// 不影响其他 App 的占位）。用户自己关掉自动隐藏时不干预；10 秒内收了 3 次还不听就停。
    private func hideVisibleStrayDock() {
        guard hasEnteredDock, canAdjustHiddenDock, !relocatingHiddenDock, !isBarScreenFullscreen,
              CoreDockAutoHide.get() == true else { return }
        let now = ProcessInfo.processInfo.systemUptime
        strayDockHides.removeAll { now - $0 > 10 }
        guard strayDockHides.count < 3 else { return }
        strayDockHides.append(now)
        missionControlMonitor.suppressInternalDockReveal(for: 0.6)
        guard dockAutoHide.reveal() else { return }
        dockAutoHide.hide()
        log?.record("藏着的系统 Dock 自己露了出来，已收回；当前前台：\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "未知")")
    }

    private func relocateHiddenDock(attempt: Int = 1) {
        // 查系统 Dock 在哪块屏要取全系统窗口列表，放到后台线程，取到后回主线程接着判断。
        Task.detached(priority: .userInitiated) { [weak self] in
            let center = NativeDockGeometry.dockWindowCenter()
            await MainActor.run { [weak self] in self?.relocateHiddenDock(attempt: attempt, dockCenter: center) }
        }
    }

    private func relocateHiddenDock(attempt: Int, dockCenter: CGPoint?) {
        guard !relocatingHiddenDock else { return }
        guard hasEnteredDock, canAdjustHiddenDock, let store, let uuid = bar.activeDisplayUUID,
              let target = NSScreen.screens.first(where: { DockDisplayDescriptor.uuid(for: $0) == uuid }),
              let current = NativeDockGeometry.screen(containing: dockCenter) else { releaseBar(); return }
        guard !isBarScreenFullscreen else {
            hiddenDockWaitsForDesktop = true
            releaseBar(); return
        }
        guard current != target else {
            releaseBar()
            hiddenDockScreenUUID = uuid; updateClassicEdgeGuard()
            hiddenDockAlignmentPending = true
            alignHiddenDock(); return
        }
        hiddenDockScreenUUID = nil
        hiddenDockAlignmentPending = false
        guard NSEvent.pressedMouseButtons == 0, !bar.isInteracting,
              CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved) > 1 else {
            // 启动时应用栏还没出来，勤看几次、鼠标一停就挪；等满时限或平时就先把应用栏放出来，稍后再挪。
            let starting = ProcessInfo.processInfo.systemUptime < startupHoldDeadline
            if !starting { releaseBar() }
            DispatchQueue.main.asyncAfter(deadline: .now() + (starting ? 0.3 : 1.5)) { [weak self] in self?.relocateHiddenDock(attempt: attempt) }
            return
        }
        let orientation = store.configuration.position
        guard let point = NativeDockGeometry.exposedEdgePoint(on: target, orientation: orientation) else {
            log?.record("应用栏所在屏没有露在外面的底边，隐藏的系统 Dock 无法挪过去。")
            releaseBar()
            return
        }
        // 应用栏先滑出屏外，再让系统 Dock 露出来；一次约 2.2 秒，时限只作兜底。
        let slideOut = bar.isSuspended ? 0 : 0.3
        startupHoldDeadline = 0
        holdBar(for: 6)
        let region = systemRegion
        region?.stopAndRestore(restoreTilingHelpers: false)
        relocatingHiddenDock = true
        missionControlMonitor.setRelocatingNativeDock(true)
        updateClassicEdgeGuard()
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            relocatingHiddenDock = false
            missionControlMonitor.setRelocatingNativeDock(false)
            updateClassicEdgeGuard()
            if let region, systemRegion === region, terminationTask == nil, !isEnding {
                region.start(areas: bar.restingDockAreas, preferredDisplayUUID: bar.activeDisplayUUID)
            }
        }
        let abandon: (String) -> Void = { [weak self] message in
            self?.log?.record(message)
            finish()
            self?.releaseBar()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + slideOut) { [weak self] in
            guard let self else { return }
            guard canAdjustHiddenDock else { abandon("已开始退出或换了模式，不再挪动隐藏的系统 Dock。"); return }
            guard dockAutoHide.reveal() else { abandon("找不到系统 Dock 自动隐藏开关，未挪动隐藏的系统 Dock。"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                guard canAdjustHiddenDock else { abandon("已开始退出或换了模式，不再挪动隐藏的系统 Dock。"); return }
                Task.detached(priority: .userInitiated) { NativeDockGeometry.push(at: point, orientation: orientation, restorePointer: true, count: 100) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    guard let self else { return }
                    guard canAdjustHiddenDock else { abandon("已开始退出或换了模式，不再挪动隐藏的系统 Dock。"); return }
                    missionControlMonitor.suppressInternalDockReveal(for: 1.4)
                    dockAutoHide.hide()
                    markDockZeroBroadcast()
                    finish()
                    Task.detached(priority: .userInitiated) { [weak self] in
                        let center = NativeDockGeometry.dockWindowCenter()
                        await MainActor.run { [weak self] in self?.finishHiddenDockRelocation(attempt: attempt, targetUUID: uuid, dockCenter: center) }
                    }
                }
            }
        }
    }

    private func finishHiddenDockRelocation(attempt: Int, targetUUID: String, dockCenter: CGPoint?) {
        let moved = NativeDockGeometry.screen(containing: dockCenter).flatMap { DockDisplayDescriptor.uuid(for: $0) } == targetUUID
        hiddenDockScreenUUID = moved ? targetUUID : nil
        updateClassicEdgeGuard()
        if !moved, attempt < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.relocateHiddenDock(attempt: attempt + 1) }
            return
        }
        releaseBar()
        log?.record(moved ? "隐藏的系统 Dock 已挪到应用栏所在屏（第 \(attempt) 次），最小化会缩向这里。"
                          : "隐藏的系统 Dock 试了 \(attempt) 次仍未挪到应用栏所在屏，最小化会缩向它所在的屏。")
        // 等收起动画走完再对齐，免得露着的系统 Dock 在收起途中跟着变小；对齐完成前暂缓同步输入法与分屏工具，避免启动期重复同步两次。
        if moved {
            hiddenDockAlignmentPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.alignHiddenDock() }
        }
    }

    /// 插件画出新图标：清掉该 App 与分组的图标缓存，合并到下一轮刷新应用栏与展开的分组。
    private var dockTileRefresh: DispatchWorkItem?
    private func dockTileChanged(_ path: String) {
        DockIconProvider.shared.invalidate(appPath: path)
        dockTileRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refreshBar() }
        dockTileRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    /// 决定两个废纸篓位置的布局：应用栏条目（含最小化窗口、文件）、图标尺寸、运行中 App（系统 Dock 里都有）和所在屏。
    private var hiddenDockLayout: String {
        ([bar.activeDisplayUUID ?? "", String(store?.configuration.options?.iconSize ?? 0)] + barItemIDs
            + ShelfRunningApplications.shared.regularReferences.map(\.path).sorted()).joined(separator: "\n")
    }

    /// 应用栏或运行中 App 变化后合并成 1 秒后对齐一次；布局没变（如 10 秒定时刷新）就不再对齐。
    private func scheduleHiddenDockAlignment() {
        guard hasEnteredDock, hiddenDockLayout != hiddenDockAlignedLayout else { return }
        hiddenDockAlignment?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.alignHiddenDock() }
        hiddenDockAlignment = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// 经典模式：最小化终点是隐藏的系统 Dock 里新窗口格的位置（废纸篓前一格）。系统 Dock 装着全部固定项和运行中 App，
    /// 比应用栏宽，终点会偏出几十点。按“即将落入的新最小化窗口格中心”等比调整它的图标尺寸（节距 = 尺寸 + 2），让落点对准应用栏。
    /// 改尺寸会把系统 Dock 弹出来，随即重新开启自动隐藏就不会露出（实测每 20ms 采样始终在屏外）。
    /// 系统 Dock 缩放布局动画需约 0.6s 停稳，复测须等停稳后再读，避免读到过渡中间态导致反向过冲。尺寸退出或崩溃时由恢复会话写回原值。
    private func alignHiddenDock(round: Int = 0, generation existingGeneration: Int? = nil) {
        if round == 0 {
            hiddenDockAlignment?.cancel()
            hiddenDockAlignment = nil
        }
        let generation: Int
        if let existingGeneration {
            guard existingGeneration == hiddenDockAlignGeneration else { return }
            generation = existingGeneration
        } else {
            hiddenDockAlignGeneration += 1
            generation = hiddenDockAlignGeneration
        }
        // 用户正在系统设置里拖“大小”滑块（停手不到 1.5 秒）或处于调度中心期间：先不对齐，停稳后再对齐。
        if missionControlMonitor.isActive {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.alignHiddenDock(round: round, generation: generation)
            }
            return
        }
        if let changed = userTileSizeChangedAt, case let elapsed = ProcessInfo.processInfo.systemUptime - changed, elapsed < 1.5 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6 - elapsed) { [weak self] in
                self?.alignHiddenDock(round: round, generation: generation)
            }
            return
        }
        // 指定的屏刚唤醒时会晚几秒才出现，应用栏暂时落在内建屏。按内建屏对齐会把尺寸调错、随后再调回来
        // （12-21 实测 30 → 16 → 31），先等 10 秒，那块屏确实不在了再对齐。
        let sinceDisplayChange = ProcessInfo.processInfo.systemUptime - lastDisplayChange
        if bar.isOnFallbackDisplay, sinceDisplayChange < 10 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.1 - sinceDisplayChange) { [weak self] in
                self?.alignHiddenDock(round: round, generation: generation)
            }
            return
        }
        // 只在确认系统 Dock 就藏在应用栏所在屏之后对齐；还没确认时，挪屏结束会再来一次。
        guard hasEnteredDock, !relocatingHiddenDock, let store,
              let uuid = bar.activeDisplayUUID, hiddenDockScreenUUID == uuid,
              let ours = bar.restingRect(for: "system:trash") else {
            finishHiddenDockAlignmentSettled()
            return
        }
        guard !isBarScreenFullscreen else {
            hiddenDockWaitsForDesktop = true
            finishHiddenDockAlignmentSettled(); return
        }
        let position = store.configuration.position
        let ourIconSize = Double(store.configuration.options?.iconSize ?? 37)
        let ourPitch = ourIconSize + 2 * max(12, ourIconSize) / 37
        let filesCount = Double(store.configuration.files?.count ?? 0)
        let minimizeToApp = store.configuration.options?.minimizeToApplication == true
        Task.detached(priority: .utility) { [weak self] in
            let dockCenter = NativeDockGeometry.dockWindowCenter()
            guard let native = NativeDockGeometry.readNativeDock(), let trash = native.tiles.last else {
                await MainActor.run { [weak self] in
                    guard let self, self.hiddenDockAlignGeneration == generation else { return }
                    self.finishHiddenDockAlignmentSettled()
                }
                return
            }
            await MainActor.run { [weak self] in
                // 系统 Dock 不在应用栏所在屏时不对齐（换屏成功后会再调用）。
                guard let self, self.hiddenDockAlignGeneration == generation,
                      !self.relocatingHiddenDock, self.canAdjustHiddenDock else { return }
                guard NativeDockGeometry.screen(containing: dockCenter).flatMap({ DockDisplayDescriptor.uuid(for: $0) }) == uuid,
                      let size = CoreDockTileSize.get() else {
                    self.finishHiddenDockAlignmentSettled()
                    return
                }
                let center = position == .bottom ? native.frame.midX : native.frame.midY
                let oursTrashCoord = position == .bottom ? ours.midX : ours.midY
                let nativeTrashCoord = position == .bottom ? trash.frame.midX : trash.frame.midY
                self.hiddenDockSummary = String(format: "%@ 尺寸 %.0f 废纸篓 %.1f 应用栏废纸篓 %.1f",
                                                NSStringFromRect(native.frame), size, nativeTrashCoord, oursTrashCoord)
                let oursTrashSpan = position == .bottom ? (oursTrashCoord - center) : (center - oursTrashCoord)
                let actualTrashSpan = position == .bottom ? (nativeTrashCoord - center) : (center - nativeTrashCoord)
                let wanted = minimizeToApp ? oursTrashSpan : (oursTrashSpan - (0.5 + filesCount) * ourPitch)
                let actual = minimizeToApp ? actualTrashSpan : (actualTrashSpan - 0.5 * (size + 2))
                guard wanted > 20, actual > 20 else {
                    self.finishHiddenDockAlignmentSettled()
                    return
                }
                let layout = self.hiddenDockLayout
                if layout != self.hiddenDockAlignedLayout { self.hiddenDockAlignedLayout = layout; self.hiddenDockErrors = [:] }
                self.hiddenDockErrors[size.rounded()] = actual - wanted
                // 首次对齐容差半个图标；已对齐过则放宽到约一个图标的迟滞，避免最小化/还原单个窗口或启停一两个应用时
                // 反复调 CoreDockTileSize 触发系统 Dock 广播 0 点占位、导致输入法等后台辅助进程被频繁同步重启。
                let tolerance = self.hiddenTileSizeSet == nil ? max(18, ourIconSize * 0.5) : max(34, ourIconSize * 0.95)
                if round == 0, abs(actual - wanted) <= tolerance {
                    self.finishHiddenDockAlignmentSettled()
                    return
                }
                let maxAllowedTileSize = max(16, min(128, ourIconSize.rounded()))
                let next = min(max(((size + 2) * wanted / actual - 2).rounded(), 16), maxAllowedTileSize)
                guard abs(next - size.rounded()) >= 1 else {
                    self.finishHiddenDockAlignmentSettled()
                    return
                }
                if let known = self.hiddenDockErrors[next], abs(known) >= abs(actual - wanted) {
                    self.finishHiddenDockAlignmentSettled()
                    return
                }
                do { try self.nativeDock.beginManaging("tilesize") } catch {
                    self.log?.record("未调整隐藏系统 Dock 的图标尺寸：\(error.localizedDescription)")
                    self.finishHiddenDockAlignmentSettled()
                    return
                }
                self.hiddenTileSizeSet = next
                self.missionControlMonitor.suppressInternalDockReveal(for: 1.4)
                CoreDockTileSize.set(next)
                dockAutoHide.hide()
                self.markDockZeroBroadcast()
                _ = self.systemRegion?.reassertNow()
                self.log?.record(String(format: "隐藏的系统 Dock 图标尺寸 %.0f → %.0f，对齐前最小化落点差 %.0f 点", size, next, actual - wanted))
                // 等隐藏 Dock 尺寸变化动画停稳后再量一次微调，最多 2 轮。
                if round < 2 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                        self?.alignHiddenDock(round: round + 1, generation: generation)
                    }
                } else {
                    self.finishHiddenDockAlignmentSettled()
                }
            }
        }
    }

    /// 隐藏系统 Dock 全部开关与尺寸对齐彻底停稳后，立即复核 WindowServer 预留区，并在后台无感同步
    /// 分屏辅助工具（Rectangle / Hookshot 同步底部或侧边留白偏好；Magnet 刷新原生 visibleFrame）。
    private func finishHiddenDockAlignmentSettled() {
        hiddenDockAlignmentPending = false
        guard canAdjustHiddenDock else { return }
        _ = systemRegion?.reassertNow()
        scheduleTilingHelperSync()
    }

    private var currentTilingSyncSignature: String {
        bar.restingDockAreas.map { area in
            "\(area.displayUUID):\(area.position.rawValue):\(Int(area.reservedFrame.width.rounded()))x\(Int(area.reservedFrame.height.rounded()))"
        }.joined(separator: "|")
    }

    private func scheduleTilingHelperSync() {
        guard canAdjustHiddenDock, !relocatingHiddenDock, !hiddenDockAlignmentPending else { return }
        guard barHold == nil else { tilingSyncWaitsForBar = true; return }
        lastTilingSyncSignature = currentTilingSyncSignature
        tilingHelperSyncTask?.cancel()
        let cutoff = lastDockZeroBroadcastDate
        tilingHelperSyncTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard let self, !Task.isCancelled, self.canAdjustHiddenDock, !self.relocatingHiddenDock else { return }
            let areas = self.bar.restingDockAreas
            if !areas.isEmpty {
                guard self.systemRegion?.reassertNow() == true,
                      self.systemRegion?.verifyApplied() == true else { return }
                if self.nativeRegionSettledAt == nil { self.nativeRegionSettledAt = Date() }
            } else {
                self.nativeRegionSettledAt = nil
            }
            self.updateCompatibleWorkArea()
            let settledThreshold = self.nativeRegionSettledAt ?? cutoff.addingTimeInterval(0.3)

            // 上一轮让工具退出重开时也等它回来：这时它不在运行，会被当成用户关掉了而还原留白。
            while NSEvent.pressedMouseButtons != 0 || !self.relaunchingHelpers.isEmpty {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                guard !Task.isCancelled, self.canAdjustHiddenDock, !self.relocatingHiddenDock else { return }
            }
            let runningHelpers = NSWorkspace.shared.runningApplications.filter { app in
                guard let bid = app.bundleIdentifier, Self.backgroundTilingHelperIDs.contains(bid),
                      app.activationPolicy != .regular, !app.isTerminated else { return false }
                return true
            }
            let runningDomains = Set(runningHelpers.compactMap(\.bundleIdentifier))
            let outcome = self.systemRegion?.syncTilingHelperGaps(areas: areas, runningDomains: runningDomains)
                ?? TilingHelperGapRecovery.SyncOutcome(changedDomains: [], appliedAt: nil)

            let candidates = runningHelpers.filter { app in
                guard let bid = app.bundleIdentifier else { return false }
                if TilingHelperGapRecovery.managedDomains.contains(bid) {
                    if outcome.changedDomains.contains(bid) { return true }
                    if let appliedAt = outcome.appliedAt, let launched = app.launchDate {
                        return launched < appliedAt
                    }
                    return false
                }
                guard !areas.isEmpty else { return false }
                guard let launched = app.launchDate else { return true }
                return launched <= settledThreshold
            }
            if !candidates.isEmpty {
                let visibleLayer0Owners = await Task.detached(priority: .utility) {
                    Set(WindowListFeed.shared.windows().filter {
                        $0.layer == 0 && $0.alpha > 0.01 && $0.bounds.width >= 120 && $0.bounds.height >= 80
                    }.map(\.owner))
                }.value
                for app in candidates where !visibleLayer0Owners.contains(app.processIdentifier) {
                    guard let url = app.bundleURL, let bid = app.bundleIdentifier,
                          !Task.isCancelled, self.canAdjustHiddenDock else { continue }
                    let name = app.localizedName ?? url.deletingPathExtension().lastPathComponent
                    if !areas.isEmpty { _ = self.systemRegion?.reassertNow() }
                    // 这一步之后不再受本任务取消影响：工具一旦退出就一定会被重新打开。
                    self.relaunchingHelpers.insert(bid)
                    let started = TilingHelperGapRecovery.relaunch(app) { [weak self] reopened in
                        Task { @MainActor [weak self] in
                            self?.relaunchingHelpers.remove(bid)
                            self?.log?.record(reopened ? "已同步分屏工具 \(name) 的屏幕占位留白" : "分屏工具 \(name) 退出后没能重新打开")
                        }
                    }
                    if !started { self.relaunchingHelpers.remove(bid) }
                }
            }

            // 第三方输入法（如微信输入法）内部直接按 [NSScreen visibleFrame] 定位语音浮窗，但开机早于应用栏启动或收到
            // 系统 Dock 隐藏清零广播后会一直缓存 0 点底边。严禁直接对 /Library/Input Methods/*.app 调用
            // NSWorkspace.openApplication（会导致进程脱离 HIToolbox IMKServer Mach 会话而无法打字）：统一经由
            // Carbon HIToolbox 的 TISSelectInputSource 让系统原生拉起新 IMKServer 并恢复用户原本选中的输入源。
            guard !areas.isEmpty else { return }
            let staleInputMethods = NSWorkspace.shared.runningApplications.filter { app in
                guard Self.isThirdPartyInputMethod(app), let bid = app.bundleIdentifier,
                      Self.firstSelectableInputSourceID(forBundleID: bid) != nil else { return false }
                if self.lostInputMethods[app.processIdentifier] != nil { return true }
                guard !self.syncedInputMethodBundles.contains(bid) else { return false }
                guard let launched = app.launchDate else { return true }
                return launched <= settledThreshold
            }
            for app in staleInputMethods {
                guard let url = app.bundleURL, let bid = app.bundleIdentifier,
                      let imSourceID = Self.firstSelectableInputSourceID(forBundleID: bid),
                      !Task.isCancelled, self.canAdjustHiddenDock, !self.relocatingHiddenDock else { continue }
                var ready = false
                // 丢了占位的不急：最多等 10 分钟，等到真正空下来。
                for _ in 0..<(self.lostInputMethods[app.processIdentifier] == nil ? 120 : 2000) {
                    guard !Task.isCancelled, self.canAdjustHiddenDock, !self.relocatingHiddenDock, !app.isTerminated else { break }
                    let keyIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) >= 2.5
                        && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .flagsChanged) >= 2.5
                    let now = ProcessInfo.processInfo.systemUptime
                    let canRecover = self.lostInputMethods[app.processIdentifier].map { lifted in
                        DockWorkAreaGeometry.canRecoverInputMethod(
                            sinceKey: CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown),
                            sinceLift: now - lifted, sinceSync: self.inputMethodSyncedAt[bid].map { now - $0 })
                    } ?? true
                    if NSEvent.pressedMouseButtons == 0, keyIdle, canRecover {
                        let pid = app.processIdentifier
                        let hasVisibleWindow = await Task.detached(priority: .utility) {
                            WindowListFeed.shared.windows().contains {
                                guard $0.owner == pid, $0.alpha > 0.01, $0.bounds.width > 2, $0.bounds.height > 2 else { return false }
                                if $0.layer == 25 && $0.bounds.height <= 40 && $0.bounds.minY <= 40 { return false }
                                return true
                            }
                        }.value
                        let hasChildSettingsOpen = NSWorkspace.shared.runningApplications.contains {
                            guard !$0.isTerminated, $0.activationPolicy == .regular,
                                  let childURL = $0.bundleURL?.standardizedFileURL,
                                  childURL.pathExtension == "app" else { return false }
                            return childURL.path.hasPrefix(url.standardizedFileURL.path + "/Contents/")
                        }
                        if !hasVisibleWindow, !hasChildSettingsOpen {
                            ready = true
                            break
                        }
                    }
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                }
                guard ready, !app.isTerminated, !Task.isCancelled, self.canAdjustHiddenDock,
                      let savedSourceID = Self.currentKeyboardInputSourceID() else { continue }
                let wasActiveIM = (savedSourceID == bid || savedSourceID.hasPrefix(bid + ".") || savedSourceID == imSourceID)
                let reopenSourceID = wasActiveIM ? savedSourceID : imSourceID
                let pid = app.processIdentifier
                let name = app.localizedName ?? url.deletingPathExtension().lastPathComponent
                _ = self.systemRegion?.reassertNow()
                if wasActiveIM {
                    // 先临时切到系统内置 ASCII 键盘布局再优雅退出旧输入法，避免 HIToolbox 因当前活跃输入法退出而永久切走到别的第三方输入法。
                    _ = Self.selectFallbackASCIIInputSource(excluding: savedSourceID)
                    do { try await Task.sleep(for: .milliseconds(80)) } catch {
                        _ = Self.selectKeyboardInputSource(id: savedSourceID)
                        return
                    }
                }
                _ = app.terminate()
                for _ in 0..<10 where !app.isTerminated && kill(pid, 0) == 0 {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch {
                        _ = Self.selectKeyboardInputSource(id: savedSourceID)
                        return
                    }
                }
                if !app.isTerminated && kill(pid, 0) == 0 {
                    _ = app.forceTerminate()
                    for _ in 0..<16 where !app.isTerminated && kill(pid, 0) == 0 {
                        do { try await Task.sleep(for: .milliseconds(50)) } catch {
                            _ = Self.selectKeyboardInputSource(id: savedSourceID)
                            return
                        }
                    }
                }
                guard app.isTerminated || kill(pid, 0) != 0 else {
                    if Self.currentKeyboardInputSourceID() != savedSourceID {
                        _ = Self.selectKeyboardInputSource(id: savedSourceID)
                    }
                    continue
                }
                _ = self.systemRegion?.reassertNow()
                do { try await Task.sleep(for: .milliseconds(120)) } catch {
                    _ = Self.selectKeyboardInputSource(id: savedSourceID)
                    return
                }
                // 由 HIToolbox 原生选中该输入法以按 IMKServer Mach 通道拉起新进程并继承 57pt 预留区；若用户原本在 ABC 等其他键盘布局，拉起后立即恢复。
                _ = Self.selectKeyboardInputSource(id: reopenSourceID)
                for _ in 0..<12 {
                    do { try await Task.sleep(for: .milliseconds(120)) } catch { break }
                    let alive = NSRunningApplication.runningApplications(withBundleIdentifier: bid).contains {
                        !$0.isTerminated && $0.processIdentifier != pid
                    }
                    if alive { break }
                    if Self.currentKeyboardInputSourceID() != reopenSourceID {
                        _ = Self.selectKeyboardInputSource(id: reopenSourceID)
                    }
                }
                if Self.currentKeyboardInputSourceID() != savedSourceID {
                    _ = Self.selectKeyboardInputSource(id: savedSourceID)
                }
                self.syncedInputMethodBundles.insert(bid)
                self.lostInputMethods.removeValue(forKey: pid)
                self.inputMethodSyncedAt[bid] = ProcessInfo.processInfo.systemUptime
                self.log?.record("已同步输入法 \(name) 的原生屏幕占位")
            }
        }
    }

    /// 经典模式：系统 Dock 自动隐藏（弹出延迟 1 秒），指针压到任一屏的 Dock 所在边就会把它弹出来或挪过去，
    /// 之后最小化就缩向那块屏。各屏这条边都拦下鼠标移动（实测拦 4 像素即碰不出来），真实位置转交应用栏，
    /// 应用栏的推边换屏和自动隐藏照常。挪动隐藏的系统 Dock 时放开目标屏。
    private func updateClassicEdgeGuard() {
        guard hasEnteredDock, nativeDock.isActive, let store else {
            classicEdgeGuard.setZones([])
            return
        }
        let target = relocatingHiddenDock
            ? bar.activeDisplayUUID.flatMap { uuid in NSScreen.screens.first { DockDisplayDescriptor.uuid(for: $0) == uuid } } : nil
        classicEdgeGuard.setZones(DockEdgeGuard.zones(excluding: target, orientation: store.configuration.position))
    }

    private func deliverClassicEdgePointer() {
        guard let location = classicEdgeGuard.takeDockLocation() else { return }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        bar.pointerNudged(at: CGPoint(x: location.x, y: primaryHeight - location.y))
    }

    private func refreshBar() {
        guard let store, !isEnding else { return }
        if hasEnteredDock && !nativeDock.isActive { quit(); return }
        let configuration = store.configuration
        // 换深浅色要在取图标之前；小组件的位图等各视图都换好外观再重画。
        if DockLook.apply(configuration.options) { DispatchQueue.main.async { [weak self] in self?.widgets.redrawAll() } }
        // 刚关掉提醒：正挂着的收起来。只在关掉的那一下做，关着时“测试”仍能弹。
        if hadAgentNotices != showsAgentNotices {
            hadAgentNotices = showsAgentNotices
            if !hadAgentNotices { notices.remove { $0.kind == .agent && !$0.isPreview } }
        }
        var items = configuration.items
        let containedApps = configuration.items.flatMap { configuration.apps(for: $0.id) }
        let contained = Set(containedApps.map(\.path))
        // 分组或固定项里放的是启动器时，它拉起的主程序不另占一个图标。
        func launchedByContained(_ app: AppReference) -> Bool { containedApps.contains { $0.launches(app) } }
        let running = ShelfRunningApplications.shared.regularReferences.filter { $0.bundleIdentifier != Bundle.main.bundleIdentifier }
        for reference in running {
            guard !contained.contains(reference.path), !launchedByContained(reference),
                  !items.contains(where: { $0.id == ShelfItem.app(reference).id }) else { continue }
            items.append(.app(reference))
        }
        // 前台程序退出、还在后台运行的 App 与原生 Dock 一样留着图标，否则没有地方停止它。
        for reference in BackgroundApplications.shared.references where BackgroundApplications.shared.entry(for: reference) != nil {
            guard !contained.contains(reference.path), !launchedByContained(reference),
                  !items.contains(where: { $0.id == ShelfItem.app(reference).id }) else { continue }
            items.append(.app(reference))
        }
        let fixedIDs = Set(configuration.items.map(\.id))
        let runningIDs = Set(items.map(\.id))
        let recentIDs: Set<String>
        let showsRecent = configuration.options?.showRecentApplications != false
        if showsRecent {
            let recent = (configuration.recentApplications ?? []).filter {
                !contained.contains($0.path) && !launchedByContained($0) && !runningIDs.contains(ShelfItem.app($0).id)
                    && !isTransientAppPath($0.path) && FileManager.default.fileExists(atPath: $0.path)
            }.prefix(3)
            recentIDs = Set(recent.map { ShelfItem.app($0).id })
            items.append(contentsOf: recent.map(ShelfItem.app))
        } else { recentIDs = [] }
        displayItems = items
        let appPaths = items.compactMap { item -> String? in if case .app(let app) = item { return app.path }; return nil }
        DockTilePluginService.shared.update(appPaths: appPaths + configuration.groups.flatMap { $0.apps.map(\.path) })
        var display = items.compactMap { item -> DockDisplayItem? in
            switch item {
            case .app(let app):
                return DockDisplayItem(id: item.id, name: ShelfAppActions.displayName(app), icon: ShelfAppActions.icon(app), isRunning: configuration.options?.showRunningIndicators != false && ShelfAppActions.running(app) != nil, isGroup: false,
                                       section: recentIDs.contains(item.id) ? .recent : (fixedIDs.contains(item.id) || !showsRecent ? .applications : .running), badge: nativeStatuses[app.path]?.badge)
            case .group(let id):
                guard let group = configuration.groups.first(where: { $0.id == id }) else { return nil }
                let badges = group.apps.compactMap { nativeStatuses[$0.path]?.badge }.filter { !$0.isEmpty }
                let numbers = badges.compactMap(Int.init)
                var total = 0
                var overflow = false
                for number in numbers { let sum = total.addingReportingOverflow(number); total = sum.partialValue; overflow = overflow || sum.overflow }
                let badge: String? = badges.isEmpty ? nil : (numbers.count == badges.count && !overflow ? String(total) : "•")
                return DockDisplayItem(id: item.id, name: group.name, icon: ShelfAppActions.groupIcon(group), isRunning: configuration.options?.showRunningIndicators != false && group.apps.contains(where: { ShelfAppActions.running($0) != nil }), isGroup: true, badge: badge, memberCount: group.apps.count)
            }
        }
        // 小组件：放在 App 之间的插回前面那个 App 或分组之后（同一位置的按配置顺序），和它同区；前面是运行中的 App
        // 而它已退出时，排到固定项末尾。其余排在分隔线右侧最前面，最小化窗口、文件夹与废纸篓之前。
        widgets.sync(configuration.modules ?? [], days: configuration.days ?? [])
        let widgetItems = widgets.displayItems(position: configuration.position,
                                               iconSize: configuration.options.map { CGFloat($0.iconSize) } ?? DockBarAppearance.nativeDefaults.iconSize)
        let anchors = Dictionary((configuration.modules ?? []).map { ($0.id, $0.after) }, uniquingKeysWith: { first, _ in first })
        var rightWidgets: [DockDisplayItem] = []
        for var widgetItem in widgetItems {
            guard let anchor = anchors[widgetItem.id] ?? nil,
                  var index = display.firstIndex(where: { $0.id == anchor })
                    ?? (fixedIDs.contains(anchor) ? nil : display.lastIndex(where: { fixedIDs.contains($0.id) })) else {
                rightWidgets.append(widgetItem); continue
            }
            while index + 1 < display.count, display[index + 1].id.hasPrefix("module:") { index += 1 }
            widgetItem.section = display[index].section
            display.insert(widgetItem, at: index + 1)
        }
        let firstFileIndex = display.count
        display.append(contentsOf: rightWidgets)
        let uptime = ProcessInfo.processInfo.systemUptime
        restoringMinimizedWindows = restoringMinimizedWindows.filter { uptime < $0.value }
        minimizedWindows.removeAll()
        if configuration.options?.minimizeToApplication != true {
            var liveMinimizedIDs = Set<String>(), liveWindowIDs = Set<String>()
            for entry in AppWindowService.shared.cachedSnapshots {
                guard ShelfAppActions.running(entry.application)?.processIdentifier == entry.snapshot.processIdentifier else { continue }
                for window in entry.snapshot.windows where window.isMinimized {
                    let id = "system:window:" + window.id
                    liveMinimizedIDs.insert(id); liveWindowIDs.insert(window.id)
                    if restoringMinimizedWindows[id] != nil { continue }
                    minimizedWindows[id] = (entry.application, window)
                    display.append(minimizedItem(id, application: entry.application, window: window, pid: entry.snapshot.processIdentifier))
                }
            }
            restoringMinimizedWindows = restoringMinimizedWindows.filter { liveMinimizedIDs.contains($0.key) }
            MinimizedWindowThumbnails.shared.keep(liveWindowIDs)
        } else {
            restoringMinimizedWindows.removeAll()
            MinimizedWindowThumbnails.shared.keep([])
        }
        for file in configuration.files ?? [] {
            display.append(DockDisplayItem(id: file.id, name: file.name, icon: NSWorkspace.shared.icon(forFile: file.path), isRunning: false, isGroup: false, section: .files, acceptsFileDrops: file.isDirectory))
        }
        // 废纸篓状态由后台每 0.5 秒更新；刷新应用栏不再同步读偏好。
        let trash = NSImage(named: lastTrashIsEmpty == true ? NSImage.trashEmptyName : NSImage.trashFullName) ?? NSImage(systemSymbolName: "trash", accessibilityDescription: "废纸篓") ?? NSImage()
        display.append(DockDisplayItem(id: "system:trash", name: "废纸篓", icon: trash, isRunning: false, isGroup: false, section: .files))
        var appearance = DockBarAppearance.nativeDefaults
        if let options = configuration.options {
            appearance.iconSize = CGFloat(options.iconSize)
            appearance.maxIconSize = CGFloat(options.maximumIconSize)
            appearance.magnification = options.magnification
            appearance.showRunningIndicators = options.showRunningIndicators
            appearance.animateLaunching = options.animateLaunching
        }
        panel.animatesLaunch = appearance.animateLaunching
        let itemIDs = display.map(\.id)
        barItemIDs = itemIDs
        barFileStart = firstFileIndex
        bar.show(items: display, position: configuration.position, autoHide: configuration.autoHide, appearance: appearance,
                 displayMode: configuration.options?.displayMode ?? .followPointer,
                 displayUUID: configuration.options?.displayUUID)
        scheduleHiddenDockAlignment()
        updateWorkArea()
        if let id = panel.currentGroupID {
            if let group = configuration.groups.first(where: { $0.id == id }) { panel.refresh(group: group) } else { panel.hide() }
            if let anchor = bar.anchorRect(for: ShelfItem.group(id).id) { panel.updateAnchor(anchor) }
        }
        if let id = widgets.openedID, let anchor = bar.anchorRect(for: id) { widgets.updateAnchor(anchor) }
        settings.refresh(configuration, items: display)
    }

    /// 访达每次改变废纸篓状态都会写系统 Dock 偏好 trash-full，原生 Dock 按它切换图标；没有这一项时直接读废纸篓目录
    /// （需要完全磁盘访问权限），都读不到时为 nil。
    private var trashIsEmpty: Bool? { Self.readTrashIsEmpty() }

    nonisolated static func readTrashIsEmpty() -> Bool? {
        CFPreferencesAppSynchronize("com.apple.dock" as CFString)
        if let full = CFPreferencesCopyAppValue("trash-full" as CFString, "com.apple.dock" as CFString) as? Bool { return !full }
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        return (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?.isEmpty
    }

    private func item(_ id: String) -> ShelfItem? {
        displayItems.first { $0.id == id }
    }

    private func updateWorkArea() {
        // 登记平时的占位，进出全屏不撤：系统的全屏窗口本来就不受它影响。撤掉再登记要重开恢复助手，
        // 会卡住应用栏滑出的开头，还会让输入法和分屏工具跟着重启。
        _ = systemRegion?.update(areas: bar.restingDockAreas, preferredDisplayUUID: bar.activeDisplayUUID)
        updateClassicEdgeGuard()
        updateCompatibleWorkArea()
        if hiddenDockScreenUUID != nil, !relocatingHiddenDock, currentTilingSyncSignature != lastTilingSyncSignature {
            nativeRegionSettledAt = nil
            syncedInputMethodBundles.removeAll()
            updateCompatibleWorkArea()
            scheduleTilingHelperSync()
        }
    }

    /// 状态回调不反向请求系统区域，避免两个更新入口互相触发。
    /// 已登记真实区域的屏幕仍需照顾缓存未刷新的旧应用；几何规则跳过已避让的窗口。
    private func updateCompatibleWorkArea() {
        let areas = bar.visibleDockAreas
        let resting = bar.restingDockAreas
        workArea.update(resting, pausedDisplays: Set(resting.map(\.displayUUID)).subtracting(areas.map(\.displayUUID)))
        floatingAvoidance.update(
            zones: DockWorkAreaService.zones(for: areas),
            allScreenFrames: NSScreen.screens.map(\.frame),
            nativeReservedDisplayUUID: systemRegion?.activeDisplayUUID,
            nativeSettledAfter: nativeRegionSettledAt
        )
    }

    /// 只在收到诊断通知时写一次。只保留几何和计数，不保存窗口内容、截图或用户文档标题。
    private func writeRuntimeDiagnostics() {
        guard let store else { return }
        func rectangle(_ rect: CGRect) -> [String: Double] {
            ["x": rect.minX, "y": rect.minY, "width": rect.width, "height": rect.height]
        }
        let value: [String: Any] = [
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "host": "custom-shelf",
            "displayMode": (store.configuration.options?.displayMode ?? .followPointer).rawValue,
            "displayUUID": store.configuration.options?.displayUUID as Any? ?? NSNull(),
            "reservedAreas": bar.visibleDockAreas.map { area in
                ["displayUUID": area.displayUUID, "screen": rectangle(area.screenFrame), "reserved": rectangle(area.reservedFrame), "position": area.position.rawValue] as [String: Any]
            },
            "windowSpaceEnabled": true,
            "systemReservedArea": systemRegion?.verifyApplied() == true,
            "systemReservedDisplayUUID": systemRegion?.activeDisplayUUID as Any? ?? NSNull(),
            "systemReservedAreaError": systemRegion?.lastError as Any? ?? NSNull(),
            "fullscreenDisplayIDs": fullscreenTracker.activeDisplayIDs,
            "frameTiming": bar.frameTimingSummaries,
            "barItems": bar.itemFramesForDiagnostics,
            "windowSpace": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(workArea.lastReport))) ?? [:],
            "nativeMode": "hidden",
            "classicEdgeGuard": classicEdgeGuard.summary,
            "dockTilePlugins": DockTilePluginService.shared.summary,
            "windowPreview": WindowPreviewController.shared.summary,
            "windowSwitcher": WindowSwitcher.shared.summary,
            "minimizedThumbnails": MinimizedWindowThumbnails.shared.summary,
            "floatingAvoidance": { let r = floatingAvoidance.summary; return ["moved": r.moved, "released": r.released, "lastApp": r.lastApp] }(),
            // 经典模式下系统 Dock 藏着，用它的辅助功能外框判断停在哪块屏（最小化会缩向那里）。
            "hiddenSystemDock": hiddenDockSummary,
            "missionControl": missionControlMonitor.summary
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return }
        let directory = store.root.appendingPathComponent("Diagnostics", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent("0.8-runtime.json"), options: .atomic)
        } catch { log?.record("运行诊断保存失败：\(error.localizedDescription)") }
    }

    /// 临时构建产物不应进入最近应用，也不应出现在应用栏。
    private var referencedApplications: [AppReference] {
        let configuration = store.configuration
        let pinned = configuration.items.compactMap { item -> AppReference? in if case .app(let app) = item { return app }; return nil }
        return pinned + configuration.groups.flatMap(\.apps) + (configuration.recentApplications ?? [])
    }

    private func installedApplicationsChanged(_ paths: [String]) {
        let apps = Set((referencedApplications + removedApplications.values.map(\.app)).map(\.path))
        let paths = FolderLayout.relevantApplicationChanges(paths, applications: apps,
                                                            extraFolders: ["/Applications", NSHomeDirectory() + "/Applications"])
        guard !paths.isEmpty else { return }
        // 同一位置重装、更新后图标会变：丢掉这些应用的图标缓存，核对时重新取。
        for app in apps where paths.contains(where: { $0 == app || $0.hasPrefix(app + "/") }) {
            DockIconProvider.shared.invalidate(appPath: app)
            DockTilePluginService.shared.forget(appPath: app)
        }
        scheduleApplicationCheck(after: 1)
    }

    private func scheduleApplicationCheck(after delay: TimeInterval) {
        applicationCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.checkInstalledApplications() }
        applicationCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 应用栏、分组与最近使用里的应用：卸载了就移除，移动或重装后换成现在的位置和信息。
    private func checkInstalledApplications() {
        guard let store, !isEnding else { return }
        // 文件系统/LaunchServices 的完整核对会占用主线程几十至上百毫秒，拖动期间延后。
        if CGEventSource.buttonState(.combinedSessionState, button: .left) {
            dragDeferredApplicationChecks += 1
            scheduleApplicationCheck(after: 0.25)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        var next = store.configuration
        // 先把最近自动移除、现在又装回来的应用放回原处。
        var restored: [String] = []
        for (path, entry) in removedApplications {
            guard now - entry.removedAt < Self.removedApplicationMemory else { removedApplications[path] = nil; continue }
            let current = FileManager.default.fileExists(atPath: entry.app.path)
                ? AppReference(url: entry.app.appURL) ?? entry.app : installedCopy(of: entry.app)
            guard let current else { continue }
            removedApplications[path] = nil
            if next.restore(current, at: entry.placement) {
                if !restored.contains(current.name) { restored.append(current.name) }
                log.record("应用重新装好，放回原位：\(current.path)")
            }
        }
        let before = next
        let changes = next.updateApplications { applicationUpdate(for: $0, now: now) }
        for (old, change) in changes where change == .remove {
            if let placement = before.placement(of: old) { removedApplications[old.path] = (old, placement, now) }
        }
        let folders = (referencedApplications + removedApplications.values.map(\.app)).map { $0.appURL.deletingLastPathComponent().path }
        installedApplications.watch(Set(folders + ["/Applications", NSHomeDirectory() + "/Applications"]))
        // 已经不在布局里的不再等：没有人会清掉它，留着会每秒核对一次。
        let referenced = Set(referencedApplications.map(\.path))
        missingApplications = missingApplications.filter { referenced.contains($0.key) }
        // 按最近一个到期的宽限再核对，不在移除宽限内每 5 秒重读一遍。
        if let due = missingApplications.values.map({ since -> TimeInterval in
            let elapsed = now - since
            return (elapsed < Self.missingApplicationGrace ? Self.missingApplicationGrace : Self.missingApplicationRemoval) - elapsed
        }).min() { scheduleApplicationCheck(after: max(1, due)) }
        guard !changes.isEmpty || !restored.isEmpty else { refreshBar(); return }
        var removed: [String] = [], replaced: [String] = []
        for (old, change) in changes.sorted(by: { $0.key.path < $1.key.path }) {
            switch change {
            case .remove:
                if !removed.contains(old.name) { removed.append(old.name) }
                log.record("应用已卸载，自动移除：\(old.path)")
            case .replace(let app):
                if !replaced.contains(app.name) { replaced.append(app.name) }
                log.record("应用已移动或重装，自动替换：\(old.path)（\(old.bundleIdentifier ?? "无包名")）→ \(app.path)（\(app.bundleIdentifier ?? "无包名")）")
            case .keep: break
            }
        }
        var message: [String] = []
        if !removed.isEmpty { message.append("已移除卸载的应用：\(removed.joined(separator: "、"))") }
        if !replaced.isEmpty { message.append("已更新重装或移动的应用：\(replaced.joined(separator: "、"))") }
        if !restored.isEmpty { message.append("已把重新装好的应用放回原位：\(restored.joined(separator: "、"))") }
        apply(next, message: message.joined(separator: "；") + "。")
    }

    private func applicationUpdate(for app: AppReference, now: TimeInterval) -> AppReferenceUpdate {
        if app.path == finderPath || isTransientAppPath(app.path) { return .keep }
        let files = FileManager.default
        if files.fileExists(atPath: app.path) {
            missingApplications[app.path] = nil
            // 同一位置装成了包名不同的应用：位置不动，换成现在的名称和包名。直接读 Info.plist，Bundle 会缓存旧内容。
            guard let info = CFBundleCopyInfoDictionaryInDirectory(app.appURL as CFURL) as? [String: Any],
                  let bundleID = info["CFBundleIdentifier"] as? String, bundleID != app.bundleIdentifier else { return .keep }
            let name = (files.displayName(atPath: app.path) as NSString).deletingPathExtension
            return .replace(AppReference(path: app.path, name: name, bundleIdentifier: bundleID))
        }
        let since = missingApplications[app.path] ?? now
        missingApplications[app.path] = since
        guard now - since >= Self.missingApplicationGrace - 0.1 else { return .keep }
        if let moved = installedCopy(of: app) { missingApplications[app.path] = nil; return .replace(moved) }
        guard now - since >= Self.missingApplicationRemoval - 0.1 else { return .keep }
        missingApplications[app.path] = nil
        // 所在文件夹也不在（外接磁盘没接上、文件夹改了名）时不当作卸载，留着等它回来。
        return files.fileExists(atPath: app.appURL.deletingLastPathComponent().path) ? .remove : .keep
    }

    /// 按包名找装到别处的同一应用：直接扫原文件夹和各“应用程序”文件夹（刚装好的应用未必已被系统登记），
    /// 不认废纸篓、安装镜像、开发构建产物等其他位置。
    private func installedCopy(of app: AppReference) -> AppReference? {
        guard let bundleID = app.bundleIdentifier else { return nil }
        var folders: [String] = []
        for folder in [app.appURL.deletingLastPathComponent().path, "/Applications", NSHomeDirectory() + "/Applications"]
        where !folders.contains(folder) { folders.append(folder) }
        for folder in folders {
            let entries = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) ?? []
            for url in entries where url.pathExtension == "app" && url.path != app.path {
                let info = CFBundleCopyInfoDictionaryInDirectory(url as CFURL) as? [String: Any]
                if info?["CFBundleIdentifier"] as? String == bundleID, let found = AppReference(url: url) { return found }
            }
        }
        return nil
    }

    /// 像原生 Dock 一样，退出时还有 Dock 图标的 App 才记进“最近使用”。原来在启动时记，
    /// 启动后立即藏起 Dock 图标的 App（如 Clash Verge）也被记进去，退出后一直留在栏上。
    private func rememberRecentApplication(_ app: AppReference) {
        guard let store, !isEnding, terminationTask == nil, app.bundleIdentifier != Bundle.main.bundleIdentifier,
              !isTransientAppPath(app.path) else { return }
        var next = store.configuration
        var recent = next.recentApplications ?? []
        recent.removeAll { $0.path == app.path }; recent.insert(app, at: 0)
        next.recentApplications = Array(recent.prefix(12))
        try? store.save(next, recordUndo: false)
    }

    /// 正在运行却没有 Dock 图标的 App 从“最近使用”里去掉，包括改前误记的。
    private func pruneRecentApplications() {
        guard let store, let recent = store.configuration.recentApplications else { return }
        let kept = recent.filter { !ShelfRunningApplications.shared.runsWithoutDockIcon($0.path) }
        guard kept.count != recent.count else { return }
        var next = store.configuration
        next.recentApplications = kept
        try? store.save(next, recordUndo: false)
    }

    private func isTransientAppPath(_ path: String) -> Bool {
        path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/")
    }

    // MARK: 活动提示

    private func openNotice(_ notice: DockNotice) {
        switch notice.kind {
        case .download:
            // 一个文件直接打开；几个一起下的展开收纳栏自己挑，已经挪走的也是。
            if notice.downloads.count == 1, let url = notice.downloads.first?.url, FileManager.default.fileExists(atPath: url.path) { NSWorkspace.shared.open(url) }
            else { openItem(notice.anchorID, point: .zero) }
        case .timer: (widgets.widget(for: notice.anchorID) as? TimerWidget)?.stopRinging()
        case .agent:
            guard !notice.isPreview, let url = notice.application else { return }
            let options = NSWorkspace.OpenConfiguration(); options.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: options)
        }
    }

    /// ProNotch 装着各家 AI 的钩子，它收到“做完了”后转告这里。
    private func startAgentNotices() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            runtimeObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let id = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                MainActor.assumeIsolated { if let id { self?.agentSeen(host: id) } }
            })
        }
        runtimeObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AgentFinish.notification), object: nil, queue: .main) { [weak self] note in
            guard let finish = AgentFinish(note.userInfo) else { return }
            MainActor.assumeIsolated { self?.agentFinished(finish) }
        })
    }

    private func agentFinished(_ finish: AgentFinish) {
        guard !isEnding, showsAgentNotices, finish.host != NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              let url = NSRunningApplication.runningApplications(withBundleIdentifier: finish.host).first?.bundleURL,
              let app = AppReference(url: url), let anchorID = barItemID(of: app) else { return }
        log.record("AI 做完了：\(finish.source)")
        notices.add(.agent(finish, application: app.appURL, anchorID: anchorID))
    }

    /// 设置里的“测试”：从这一家自己的 App 图标上弹；它不在栏上就用第一个 App。开关关着也能看。
    /// 弹出来一直挂着，nil 是收起；再点一次重新长出来，好反复看。
    private func testAgentNotice(_ service: AIService?) {
        notices.remove { $0.isPreview }
        guard let service else { return }
        let apps = displayItems.flatMap { item -> [AppReference] in
            if case .app(let app) = item { [app] } else { store.configuration.apps(for: item.id) }
        }
        let hosts = switch service {
        case .claude: ["com.anthropic.claudefordesktop"]
        case .codex: ["com.openai.codex"]
        case .grok: ["com.anysphere.sand"]
        case .antigravity: ["com.google.antigravity"]
        }
        let own = hosts.lazy.compactMap { host in apps.first { $0.bundleIdentifier == host } }.first
        guard let app = own ?? apps.first, let anchorID = barItemID(of: app),
              let finish = AgentFinish(["source": service.rawValue, "name": service.name, "host": app.bundleIdentifier ?? app.path, "title": "测试提示"]) else { return }
        notices.onPreviewChange = { [weak self] in self?.settings.model.isTestingAgentNotice = $0 }
        notices.add(.agent(finish, application: app.appURL, anchorID: anchorID, isPreview: true))
    }

    /// 这个 App 在栏上的哪个图标里：自己的图标，或装着它的分组；栏上放的是启动它的 App 也算。
    private func barItemID(of app: AppReference) -> String? {
        for item in displayItems {
            switch item {
            case .app(let shown): if shown.path == app.path || shown.launches(app) { return item.id }
            case .group(let id):
                if store.configuration.groups.first(where: { $0.id == id })?.apps.contains(where: { $0.path == app.path || $0.launches(app) }) == true { return item.id }
            }
        }
        return nil
    }

    private func agentSeen(host: String) {
        notices.remove { notice in notice.kind == .agent && !notice.isPreview && notice.application.flatMap { Bundle(url: $0)?.bundleIdentifier } == host }
    }

    private func openWidget(_ id: String, byMenu: Bool = false) {
        if byMenu { bar.setInteractionHold("panel-transition", active: true) }
        defer { if byMenu { bar.setInteractionHold("panel-transition", active: false) } }
        panel.hide(); filesPanel.hide()
        // 展开时像分组一样锁住静止布局，面板对准不再放大的小组件；直接执行的（快捷指令按钮）不锁。
        widgets.open(id, position: store.configuration.position, byMenu: byMenu, site: bar.growthSite(for: id)) { [weak self] in
            guard let self else { return nil }
            self.bar.retainGroupAnchor(id)
            return self.bar.anchorRect(for: id)
        }
    }

    private func openItem(_ id: String, point: CGPoint) {
        updateWorkArea()
        if let entry = minimizedWindows[id] {
            restoreMinimizedWindow(id, entry: entry); return
        }
        if id == "system:trash" {
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".Trash")); return
        }
        if id == "system:downloads" {
            openFile(ShelfFile(url: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")), point: point); return
        }
        if let file = store.configuration.files?.first(where: { $0.id == id }) { openFile(file, point: point); return }
        if id.hasPrefix("module:") {
            openWidget(id); return
        }
        guard let item = item(id) else { return }
        switch item {
        case .app(let app): panel.hide(); filesPanel.hide(); widgets.hidePanel(); ShelfAppActions.open(app, modifiers: NSEvent.modifierFlags); log.record("打开或切换：\(app.name)")
        case .group(let groupID):
            guard let group = store.configuration.groups.first(where: { $0.id == groupID }) else { return }
            bar.setInteractionHold("panel-transition", active: true)
            defer { bar.setInteractionHold("panel-transition", active: false) }
            filesPanel.hide(); widgets.hidePanel()
            // 不经应用栏单击的展开（链接、管理窗口）原先不锁布局，面板对准的是动画中的图标，条目增减后要等下次刷新才跟上。
            // 再次点击已展开的分组是收起（面板自己记“收起分组”），不记“展开”。
            let collapsing = panel.currentGroupID == groupID
            if !collapsing { bar.retainGroupAnchor(id) }
            if let rect = bar.anchorRect(for: id) { panel.show(group: group, anchor: rect, position: store.configuration.position, site: bar.growthSite(for: id)) }
            else { panel.show(group: group, near: point, position: store.configuration.position) }
            if !collapsing { log.record("展开分组：\(group.name)") }
        }
    }

    private func openFile(_ file: ShelfFile, point: CGPoint) {
        bar.setInteractionHold("panel-transition", active: true)
        defer { bar.setInteractionHold("panel-transition", active: false) }
        panel.hide(); widgets.hidePanel()
        if NSEvent.modifierFlags.contains(.command) { NSWorkspace.shared.activateFileViewerSelecting([file.url]); return }
        guard file.isDirectory else { filesPanel.hide(); widgets.hidePanel(); NSWorkspace.shared.open(file.url); return }
        let height = NSScreen.screens.first?.frame.height ?? 0
        let anchor = bar.anchorRect(for: file.id) ?? CGRect(x: point.x - 18, y: height - point.y - 18, width: 36, height: 36)
        filesPanel.show(directory: file.url, anchor: anchor, position: store.configuration.position, site: bar.growthSite(for: file.id))
    }

    private func removeItem(_ id: String) {
        var next = store.configuration
        var message = "已从应用栏移除；文件和应用仍保留。"
        if next.modules?.contains(where: { $0.id == id }) == true {
            next.modules?.removeAll { $0.id == id }
            if next.modules?.isEmpty == true { next.modules = nil }
            message = "小组件已移除，可用“撤销布局更改”恢复。"
        } else if next.files?.contains(where: { $0.id == id }) == true {
            next.files?.removeAll { $0.id == id }
        } else if let item = item(id) {
            if case .app(let app) = item, app.path == finderPath { return }
            if case .group(let groupID) = item, let group = next.groups.first(where: { $0.id == groupID }) {
                // 分组只存在于本应用的配置里，移除即删掉分组名和成员归组，不像文件夹那样还留在磁盘上，所以先确认。
                guard confirmGroupRemoval(group) else { log.record("移除分组：已取消"); refreshBar(); return }
                // 确认框开着时布局可能又变了（收进新下载、记下最近使用），按现在的改。
                next = store.configuration
                next.groups.removeAll { $0.id == groupID }; panel.hide()
                message = "分组“\(group.name)”已移除；组内 App 未卸载，可用“撤销布局更改”恢复。"
            }
            next.items.removeAll { $0.id == id }
        } else { return }
        apply(next, message: message)
    }

    /// 与管理窗口的“解散分组”一致：回车是“取消”。
    private func confirmGroupRemoval(_ group: AppGroup) -> Bool {
        let alert = NSAlert()
        alert.messageText = "移除分组“\(group.name)”？"
        alert.informativeText = "分组和其中 \(group.apps.count) 个 App 的归组会被删除，App 本身不会被卸载。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "移除分组").hasDestructiveAction = true
        return runConfirmation(alert, cancel: .alertFirstButtonReturn) == .alertSecondButtonReturn
    }

    /// 弹出确认框并能用回车、Esc 操作。本应用没有 Dock 图标，点应用栏不会激活它；NSApp.activate() 在 macOS 14 以后
    /// 只是请求，前台 App 不让出就不生效（10-23 实测确认框弹出时本应用不在前台，回车和 Esc 都落到了别的 App）。
    /// 与菜单浮层一样把确认框设成不激活也能拿键盘的面板，Esc 一律当作取消。
    private func runConfirmation(_ alert: NSAlert, cancel: NSApplication.ModalResponse) -> NSApplication.ModalResponse {
        alert.layout()
        let window = alert.window
        if let panel = window as? NSPanel { panel.styleMask.insert(.nonactivatingPanel); panel.becomesKeyOnlyIfNeeded = false }
        let escape = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard event.keyCode == 53, let window, event.window === window else { return false }
                NSApp.stopModal(withCode: cancel)
                return true
            }
            return handled ? nil : event
        }
        defer { if let escape { NSEvent.removeMonitor(escape) } }
        return alert.runModal()
    }

    private func promote(_ id: String, in configuration: inout ShelfConfiguration) {
        if !configuration.items.contains(where: { $0.id == id }), let item = item(id) { configuration.items.append(item) }
    }

    private func canGroup(_ item: ShelfItem) -> Bool {
        if case .app(let app) = item { return app.path != finderPath }
        return true
    }

    private func merge(_ source: String, into target: String) {
        guard let sourceItem = item(source), let targetItem = item(target), canGroup(sourceItem), canGroup(targetItem) else { return }
        var next = store.configuration
        promote(source, in: &next)
        promote(target, in: &next)
        guard let groupID = next.merge(sourceID: source, targetID: target) else { return }
        // 拖进已展开的分组面板：面板原地刷新出新成员，不收起再展开。
        if case .group(let openID) = targetItem, panel.currentGroupID == openID {
            // 放进面板让出的空位，而不是排到最后。
            if let index = panel.takeIncomingIndex(), case .app(let app) = sourceItem,
               let groupIndex = next.groups.firstIndex(where: { $0.id == openID }),
               let current = next.groups[groupIndex].apps.firstIndex(where: { $0.path == app.path }) {
                let member = next.groups[groupIndex].apps.remove(at: current)
                next.groups[groupIndex].apps.insert(member, at: min(index, next.groups[groupIndex].apps.count))
            }
            if apply(next, message: "已加入分组。") { log.record("拖入展开的分组：\(source) → group:\(openID.uuidString)") }
            return
        }
        panel.hide()
        if apply(next, message: "已合并为一个分组。单击分组展开，右键可改名、解散。") {
            log.record("拖叠合并：\(source) + \(target) → group:\(groupID.uuidString)")
            openItem(ShelfItem.group(groupID).id, point: .zero)
        }
    }

    private func reorder(_ id: String, insertion: Int) {
        if var modules = store.configuration.modules, let index = modules.firstIndex(where: { $0.id == id }) {
            var moved = modules.remove(at: index)
            let ids = displayItemIDs()
            let fileIDs = Set(ids.suffix(from: min(barFileStart, ids.count)))
            let before = Array(ids.prefix(max(0, min(insertion, ids.count)))).filter { $0 != id }
            let after = Array(ids.suffix(from: max(0, min(insertion, ids.count)))).filter { $0 != id }
            // 落在分隔线右侧那组里或交界上归右侧；其余落点（固定项之间、运行中和最近使用的 App 之间）和图标一样插进左侧队列。
            let toRight = before.contains(where: fileIDs.contains) || after.first.map(fileIDs.contains) ?? true
            var next = store.configuration
            var sequence = next.leftSequence(shown: leftBarIDs).filter { $0 != id }
            if toRight {
                // 右侧按配置先后显示：排到插入点前面那个右侧小组件之后，前面没有就排到右侧第一个之前。
                moved.after = nil
                let target = before.last(where: { last in modules.contains { $0.id == last && $0.after == nil } })
                    .flatMap { last in modules.firstIndex { $0.id == last } }.map { $0 + 1 }
                    ?? modules.firstIndex(where: { $0.after == nil }) ?? modules.count
                modules.insert(moved, at: target)
            } else {
                // 和图标一样插进左侧队列里松手的位置。
                modules.insert(moved, at: 0)
                sequence.insert(id, at: min(sequence.count, before.filter(sequence.contains).count))
            }
            next.modules = modules
            next.applyLeftSequence(sequence, hidden: widgets.hiddenIDs)
            apply(next, message: "小组件位置已保存。")
            return
        }
        if let fileIndex = store.configuration.files?.firstIndex(where: { $0.id == id }) {
            var next = store.configuration
            let file = next.files!.remove(at: fileIndex)
            let fileIDs = Set((store.configuration.files ?? []).map(\.id))
            let before = displayItemIDs().prefix(max(0, insertion)).filter { fileIDs.contains($0) && $0 != id }.count
            next.files!.insert(file, at: min(before, next.files!.count))
            apply(next, message: "文件入口顺序已保存。")
            return
        }
        guard let moved = item(id) else { return }
        if case .app(let app) = moved, app.path == finderPath { return }
        var next = store.configuration
        promote(id, in: &next)
        // 在左侧统一队列（固定项和其中的小组件）里挪到松手的位置，小组件不跟着某个 App 走。
        var sequence = store.configuration.leftSequence(shown: leftBarIDs).filter { $0 != id }
        let before = barItemIDs.prefix(max(0, min(insertion, barItemIDs.count))).filter { $0 != id }
        sequence.insert(id, at: min(sequence.count, max(1, before.filter(sequence.contains).count)))
        next.applyLeftSequence(sequence, hidden: widgets.hiddenIDs)
        apply(next, message: "应用栏顺序已保存。")
    }

    private func displayItemIDs() -> [String] { barItemIDs }
    /// 应用栏上分隔线之前（小组件、最小化窗口、文件、废纸篓之前）的条目。
    private var leftBarIDs: [String] { Array(barItemIDs.prefix(min(barFileStart, barItemIDs.count))) }

    private func addModule(_ kind: DockWidgetKind, span: Int? = nil) -> String? {
        var next = store.configuration
        var (module, beside) = widgets.newModule(kind)
        if let span { module.span = span }
        var modules = next.modules ?? []
        modules.insert(module, at: beside.flatMap { id in modules.firstIndex { $0.uuid == id } }.map { $0 + 1 } ?? modules.count)
        next.modules = modules
        return apply(next, message: "已添加小组件“\(kind.name)”\(kind.appears.map { "，\($0)时出现" } ?? "")。") ? module.id : nil
    }

    private func updateModule(_ module: ShelfModule, message: String) {
        var next = store.configuration
        guard let index = next.modules?.firstIndex(where: { $0.uuid == module.uuid }) else { return }
        next.modules?[index] = module
        apply(next, message: message)
    }

    private func handleDrop(_ urls: [URL], target: String?, applicationReference: Bool = false, copyFiles: Bool = false, insertion: Int? = nil) {
        // 从废纸篓面板拖出来的，只能放进文件夹：收纳栏和文件入口只记位置，清空废纸篓后就没了。
        if urls.contains(where: TrashContents.contains),
           store.configuration.files?.contains(where: { $0.id == target && $0.isDirectory }) != true { return }
        guard !urls.isEmpty else { return }
        if let target, target.hasPrefix("module:") {
            if !applicationReference { widgets.drop(urls, on: target) }
            return
        }
        if applicationReference {
            if target == "system:trash" || target?.hasPrefix("file:") == true { return }
            addApplications(urls, target: target, insertion: insertion)
            return
        }
        if target == "system:trash" {
            NSWorkspace.shared.recycle(urls) { [weak self] _, error in
                let message = error?.localizedDescription
                Task { @MainActor [weak self] in
                    if let message { self?.showError(DockFoldersError.message(message)) }
                    self?.filesPanel.reloadTrash()
                    self?.refreshBar()
                }
            }
            return
        }
        if let target, let folder = store.configuration.files?.first(where: { $0.id == target && $0.isDirectory }) {
            let copy = copyFiles
            Task {
                let failures: [String] = await Task.detached(priority: .userInitiated) {
                    urls.compactMap { url in
                        let destination = folder.url.appendingPathComponent(url.lastPathComponent)
                        guard destination.standardizedFileURL != url.standardizedFileURL else { return nil }
                        do {
                            if copy { try FileManager.default.copyItem(at: url, to: destination) }
                            else { try FileManager.default.moveItem(at: url, to: destination) }
                            return nil
                        } catch { return "\(url.lastPathComponent)：\(error.localizedDescription)" }
                    }
                }.value
                if !failures.isEmpty { showError(DockFoldersError.message(failures.joined(separator: "\n"))) }
                else { log?.record(copy ? "文件已复制到文件夹。" : "文件已移到文件夹。") }
                refreshBar()
            }
            return
        }
        let apps = urls.compactMap(AppReference.init(url:))
        if !apps.isEmpty { addApplications(apps.map(\.appURL), target: target, insertion: insertion) }
        let documents = urls.filter { AppReference(url: $0) == nil }
        guard !documents.isEmpty else { return }
        if let target, case .app(let app) = item(target) { ShelfAppActions.openFiles(documents, with: app); return }
        if let target, case .group = item(target) {
            openItem(target, point: .zero)
            log?.record("请将文件拖到分组内要使用的应用图标上。")
            return
        }
        var next = store.configuration
        var files = next.files ?? []
        for url in documents {
            let file = ShelfFile(url: url)
            if !files.contains(where: { $0.id == file.id }) { files.append(file) }
        }
        next.files = files
        apply(next, message: "文件或文件夹入口已添加。")
    }

    /// `insertion`：应用栏让出空位的位置（显示顺序）；nil 放到末尾。
    private func addApplications(_ urls: [URL], target: String?, insertion: Int? = nil) {
        let apps = urls.compactMap(AppReference.init(url:)).filter { $0.bundleIdentifier != Bundle.main.bundleIdentifier }
        guard !apps.isEmpty else { return }
        var next = store.configuration
        if let target, let targetItem = item(target), canGroup(targetItem) {
            promote(target, in: &next)
            var targetID = target
            for app in apps where app.path != finderPath {
                let appID = ShelfItem.app(app).id
                if appID == targetID || next.apps(for: targetID).contains(where: { $0.path == app.path }) { continue }
                next.groups = next.groups.map { old in
                    var old = old; old.apps.removeAll { $0.path == app.path }; return old
                }
                if !next.items.contains(where: { $0.id == appID }) { next.items.append(.app(app)) }
                if let groupID = next.merge(sourceID: appID, targetID: targetID) { targetID = ShelfItem.group(groupID).id }
            }
        } else {
            let movedPaths = Set(apps.map(\.path))
            next.groups = next.groups.map { group in var group = group; group.apps.removeAll { movedPaths.contains($0.path) }; return group }
            var added: [String] = []
            for app in apps where !next.items.contains(.app(app)) {
                next.items.append(.app(app)); added.append(ShelfItem.app(app).id)
            }
            if let insertion, !added.isEmpty {
                // 插进左侧统一队列（固定项和其中的小组件）里松手的位置。
                var sequence = store.configuration.leftSequence(shown: leftBarIDs).filter { !added.contains($0) }
                let position = barItemIDs.prefix(max(0, insertion)).filter(sequence.contains).count
                sequence.insert(contentsOf: added, at: min(sequence.count, position))
                next.applyLeftSequence(sequence, hidden: widgets.hiddenIDs)
            }
        }
        apply(next, message: "已添加应用。")
    }

    private func updateGroup(_ group: AppGroup) {
        var groups = store.configuration.groups
        guard let index = groups.firstIndex(where: { $0.id == group.id }) else { return }
        groups[index] = group
        updateGroups(groups)
    }

    private func updateGroups(_ groups: [AppGroup]) {
        var next = store.configuration
        let oldMembers = next.groups.flatMap(\.apps)
        let changedIDs = groups.filter { group in
            next.groups.first(where: { $0.id == group.id })?.apps != group.apps
        }.map(\.id)
        let claimed = Set(groups.filter { changedIDs.contains($0.id) }.flatMap(\.apps).map(\.path))
        next.groups = groups.map { group in
            guard !changedIDs.contains(group.id) else { return group }
            var group = group
            group.apps.removeAll { claimed.contains($0.path) }
            return group
        }
        let newMembers = Set(groups.flatMap(\.apps).map(\.path))
        for app in oldMembers where !newMembers.contains(app.path) && !next.items.contains(.app(app)) { next.items.append(.app(app)) }
        apply(next, message: "分组编辑已保存。")
    }

    /// 在设置里新建分组：选中的 App 从 Dock 和别的分组里收进来，放在固定项末尾。
    private func createGroup(_ apps: [AppReference]) -> UUID? {
        guard !apps.isEmpty else { return nil }
        var next = store.configuration
        let group = AppGroup(id: UUID(), name: "新分组", apps: apps)
        let paths = Set(apps.map(\.path))
        for index in next.groups.indices { next.groups[index].apps.removeAll { paths.contains($0.path) } }
        next.groups.append(group)
        next.items.append(.group(group.id))
        next.normalize()
        return apply(next, message: "已新建分组。") ? group.id : nil
    }

    private func dissolveGroup(_ id: UUID) {
        var next = store.configuration
        next.dissolve(id)
        panel.hide()
        apply(next, message: "分组已解散，成员已恢复为单独入口。")
    }

    @discardableResult
    private func apply(_ requested: ShelfConfiguration, message: String) -> Bool {
        let previous = store.configuration
        var configuration = requested
        configuration.keepModulesInPlace(previous: previous)
        do {
            try store.save(configuration)
            if hasEnteredDock { WindowSwitcher.shared.setEnabled(configuration.options?.windowSwitcher != false) }
            log?.record(message)
            refreshBar()
            return true
        } catch {
            showError(error)
            return false
        }
    }

    private func makeMenus() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: "DockApex")
        statusItem.button?.toolTip = "DockApex"
        statusItem.menu = settingsMenu()
        let main = NSMenu()
        let root = NSMenuItem()
        root.submenu = settingsMenu()
        main.addItem(root)
        // 设置窗口里改名要能剪切、拷贝、粘贴，⌘W 关窗口。
        let edit = NSMenuItem(), editMenu = NSMenu(title: "编辑")
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.submenu = editMenu; main.addItem(edit)
        let window = NSMenuItem(), windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.submenu = windowMenu; main.addItem(window)
        NSApp.mainMenu = main
    }

    private func settingsMenu() -> NSMenu {
        let menu = StatusMenu.make(position: store?.configuration.position,
            newVersion: UpdateChecker.shared.available?.version, download: { UpdateChecker.shared.openPage() },
            settings: { [weak self] in self?.showSettings() },
            undo: { [weak self] in
                guard let self else { return }
                do {
                    try self.store.undo(); self.panel.hide(); self.log?.record("已撤销布局更改。"); self.refreshBar()
                    if self.hasEnteredDock { WindowSwitcher.shared.setEnabled(self.store.configuration.options?.windowSwitcher != false) }
                }
                catch { self.showError(error) }
            }, move: { [weak self] value in
                guard let self, self.store.configuration.position != value else { return }
                var next = self.store.configuration; next.position = value
                self.panel.hide(); self.apply(next, message: "应用栏位置已更新。")
            }, about: { AboutPanel.show() }, quit: { [weak self] in self?.quit() })
        menu.delegate = self
        DockLook.followSystem(menu)
        return menu
    }

    /// 应用栏上悬停到运行中的 App：交给窗口预览（停 0.3 秒弹出，与右键菜单一样指向此刻放大后的图标）；其他条目或离开只取消待弹出的预览。
    private func barHoverChanged(_ id: String?) {
        filesPanel.hoverTrash(id == "system:trash")
        guard let id, case .app(let app)? = item(id), ShelfAppActions.running(app) != nil else {
            WindowPreviewController.shared.hover(nil, source: .bar) { nil }
            return
        }
        WindowPreviewController.shared.hover(app, source: .bar) { [weak self] in
            self?.bar.previewAnchor(for: id, nearAppKitPoint: NSEvent.mouseLocation)
        }
    }

    private func contextMenu(_ id: String) -> NSMenu {
        // 与原生 Dock 一致：栏上任何图标或空白处弹右键菜单（右键、Control 点按、长按）时，先收起已展开的分组和文件夹。
        panel.hide(reason: "bar-menu")
        filesPanel.hide(reason: "bar-menu"); widgets.hidePanel()
        if id == "system:settings" {
            return StatusMenu.bar(settingsMenu(), kinds: DockWidgetController.kinds, modules: store.configuration.modules ?? []) { [weak self] in
                _ = self?.addModule($0)
            }
        }
        var menu = NSMenu()
        if let entry = minimizedWindows[id] {
            menu.addItem(ShelfMenuItem("显示窗口") { [weak self] in self?.restoreMinimizedWindow(id, entry: entry) })
            menu.addItem(ShelfMenuItem("打开 / 切换应用") { ShelfAppActions.open(entry.application) })
        } else if id.hasPrefix("system:") {
            menu.addItem(ShelfMenuItem("打开") { [weak self] in self?.openItem(id, point: .zero) })
        } else if store.configuration.modules?.contains(where: { $0.id == id }) == true {
            for item in widgets.menuItems(for: id, position: store.configuration.position) { menu.addItem(item) }
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(ShelfMenuItem("从应用栏移除") { [weak self] in self?.removeItem(id) })
        } else if let file = store.configuration.files?.first(where: { $0.id == id }) {
            menu.addItem(ShelfMenuItem(file.isDirectory ? "展开文件夹" : "打开") { [weak self] in self?.openItem(id, point: .zero) })
            menu.addItem(ShelfMenuItem("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([file.url]) })
            menu.addItem(ShelfMenuItem("从应用栏移除") { [weak self] in self?.removeItem(id) })
        } else if let item = item(id) {
            switch item {
            case .group(let groupID):
                menu.addItem(ShelfMenuItem("展开分组") { [weak self] in self?.openItem(id, point: CGEvent(source: nil)?.location ?? .zero) })
                menu.addItem(ShelfMenuItem("编辑 / 重命名分组…") { [weak self] in self?.showManager(selectedID: groupID) })
                menu.addItem(ShelfMenuItem("解散分组") { [weak self] in self?.dissolveGroup(groupID) })
            case .app(let app):
                var extra: [NSMenuItem] = []
                if app.path != finderPath {
                    let pinned = store.configuration.items.contains(item)
                    extra.append(ShelfMenuItem(pinned ? "从应用栏移除" : "在应用栏中保留") { [weak self] in
                        guard let self else { return }; var next = self.store.configuration
                        if pinned { next.items.removeAll { $0.id == id } } else { next.items.append(item) }
                        self.apply(next, message: pinned ? "已取消固定；运行时仍会显示。" : "已固定到应用栏。")
                    })
                    // “最近使用的 App”里的图标没有在运行，没有退出可选；给出移除，免得只能等它被挤出去。
                    if !pinned, ShelfAppActions.running(app) == nil, BackgroundApplications.shared.entry(for: app) == nil,
                       store.configuration.recentApplications?.contains(where: { $0.path == app.path }) == true {
                        extra.append(ShelfMenuItem("从应用栏移除") { [weak self] in
                            guard let self else { return }; var next = self.store.configuration
                            next.recentApplications?.removeAll { $0.path == app.path }
                            self.apply(next, message: "已从最近使用中移除。")
                        })
                    }
                }
                menu = ShelfAppActions.applicationMenu(app, extraItems: extra, folders: store.configuration.options?.finderFolders)
            }
        }
        // 与原生 Dock 一致：应用栏设置只在栏的空白处右键出现（system:settings），图标菜单里不放。
        return menu
    }

    /// 右键废纸篓：从玻璃里长出文件列表，可以看、可以拖出来恢复，右下角清空。再次右键收起。
    private func showTrashPanel() {
        bar.setInteractionHold("panel-transition", active: true)
        defer { bar.setInteractionHold("panel-transition", active: false) }
        panel.hide(reason: "trash"); widgets.hidePanel()
        guard let anchor = bar.anchorRect(for: "system:trash") else { return }
        filesPanel.showTrash(anchor: anchor, position: store.configuration.position, site: bar.growthSite(for: "system:trash"))
    }

    /// 由访达清空。访达收到其他程序的清空请求不会再确认（macOS 27 实测：允许控制访达后 13 毫秒即开始删除），
    /// 所以每次都由应用栏先弹确认框，不看访达“清倒废纸篓之前显示警告”的设置（2026-12-22 用户要求）。
    /// 访达清倒期间要一直等它回复，放在后台线程发送；第一次使用时系统会询问是否允许控制访达。
    private func emptyTrash() {
        guard !emptyingTrash else { return }
        let alert = NSAlert()
        alert.messageText = "确定要永久抹掉废纸篓中的项目吗？"
        alert.informativeText = "此操作无法撤销。"
        alert.icon = NSImage(named: NSImage.trashFullName)
        alert.addButton(withTitle: "清空废纸篓").hasDestructiveAction = true
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        guard runConfirmation(alert, cancel: .alertSecondButtonReturn) == .alertFirstButtonReturn else { log.record("清倒废纸篓：已取消"); return }
        emptyingTrash = true
        log.record("清倒废纸篓：已请访达执行")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func code(_ text: String) -> FourCharCode { text.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }
            let finder = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
            var status = finder.aeDesc.map { AEDeterminePermissionToAutomateTarget($0, code("fndr"), code("empt"), true) } ?? OSStatus(procNotFound)
            if status == noErr {
                let event = NSAppleEventDescriptor(eventClass: code("fndr"), eventID: code("empt"), targetDescriptor: finder,
                                                   returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                do { _ = try event.sendEvent(options: [.waitForReply, .canInteract, .canSwitchLayer], timeout: TimeInterval(kNoTimeOut)) }
                catch { status = OSStatus((error as NSError).code) }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.finishEmptyingTrash(status) } }
        }
    }

    private func finishEmptyingTrash(_ status: OSStatus) {
        emptyingTrash = false
        switch status {
        case noErr:
            log.record("清倒废纸篓：完成"); filesPanel.reloadTrash(); refreshBar()
        case OSStatus(userCanceledErr):
            log.record("清倒废纸篓：已在访达中取消")
        case OSStatus(errAEEventNotPermitted):
            log.record("清倒废纸篓：没有控制访达的权限")
            ShelfAppActions.showError(title: "无法清空废纸篓",
                                      message: "“DockApex”要请访达清空废纸篓。请在“系统设置 › 隐私与安全性 › 自动化”中，为“DockApex”打开“访达”。")
        default:
            // 废纸篓已空等情况访达会返回错误；访达自己会提示无法删除的项目，这里只记日志。
            log.record("清倒废纸篓：未完成（错误 \(status)）")
        }
    }

    private func selectDisplay(mode: DockDisplayMode, uuid: String?) {
        guard let store else { return }
        var next = store.configuration
        var options = next.options ?? nativeOptions()
        options.displayMode = mode; options.displayUUID = uuid
        next.options = options
        panel.hide(); filesPanel.hide(); widgets.hidePanel()
        apply(next, message: "显示屏设置已更新。")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == StatusMenu.title else { return }
        let updated = settingsMenu()
        StatusMenu.update(menu, from: updated)
    }

    /// 菜单滑块：一次拖动只记一步撤销（上次拖动停下超过 1 秒才算新的一次）；拖动中最多每 0.05 秒刷新一次应用栏。
    private var sliderChangedAt: TimeInterval = 0
    private var sliderRefresh: DispatchWorkItem?
    private func applySlider(finished: Bool, message: String, _ change: (inout ShelfOptions) -> Void) {
        guard let store else { return }
        var next = store.configuration
        var options = next.options ?? nativeOptions()
        change(&options)
        guard options != next.options else { return }
        next.options = options
        let now = ProcessInfo.processInfo.systemUptime
        do { try store.save(next, recordUndo: now - sliderChangedAt > 1) } catch { showError(error); return }
        sliderChangedAt = now
        if sliderRefresh == nil || finished {
            sliderRefresh?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.sliderRefresh = nil; self?.refreshBar() }
            sliderRefresh = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (finished ? 0 : 0.05), execute: work)
        }
        if finished { log?.record(message) }
    }

    /// 设置里的滑块和拖分隔线都走这里。只改应用栏；放大尺寸小于图标大小时等于不放大，与原生一致。
    /// 系统 Dock 的大小留给对准最小化落点用，不写。
    private func sizeChanged(_ value: Double, finished: Bool) {
        applySlider(finished: finished, message: "Dock 大小改为 \(Int(value)) 点。") { options in options.iconSize = value }
    }

    /// 拖动中玻璃马上跟着变，不等应用栏刷新。
    private func glassSliderChanged(_ value: Double, finished: Bool) {
        applySlider(finished: finished, message: "玻璃不透明度改为 \(Int(value))%。") { options in options.glassOpacity = value > 0 ? value : nil }
        DockLook.apply(store.configuration.options)
    }

    private func magnificationSliderChanged(_ value: Double, finished: Bool) {
        var enabled = false, size = 0.0
        applySlider(finished: finished, message: "悬停放大改为 \(value > (store?.configuration.options?.iconSize ?? 0) ? "\(Int(value)) 点" : "关")。") { options in
            enabled = value > options.iconSize
            options.magnification = enabled
            if enabled { options.maximumIconSize = value }
            size = options.maximumIconSize
        }
        // 写给系统 Dock，跟随系统设置时读回来的是同一个值。
        // 拖动中最多每 0.1 秒写一次，松手时立即写。
        guard canAdjustHiddenDock, store?.configuration.options?.magnification == enabled else { return }
        pendingMagnification = (enabled, size)
        guard magnificationWrite == nil || finished else { return }
        magnificationWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.magnificationWrite = nil
            guard let pending = self.pendingMagnification, self.canAdjustHiddenDock else { return }
            self.pendingMagnification = nil
            self.missionControlMonitor.suppressInternalDockReveal(for: 1.4)
            CoreDockMagnification.set(enabled: pending.enabled, size: pending.size)
            dockAutoHide.hide()
            self.markDockZeroBroadcast()
            self.finishHiddenDockAlignmentSettled()
        }
        magnificationWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (finished ? 0 : 0.1), execute: work)
    }
    private var pendingMagnification: (enabled: Bool, size: Double)?
    private var magnificationWrite: DispatchWorkItem?

    private func minimizedItem(_ id: String, application: AppReference, window: AppWindowInfo, pid: pid_t) -> DockDisplayItem {
        let icon = MinimizedWindowThumbnails.shared.icon(for: window, app: application, pid: pid)
        return DockDisplayItem(id: id, name: window.title, icon: icon.image, isRunning: false, isGroup: false, section: .files,
                               acceptsFileDrops: false, awaitsArtwork: icon.isPending)
    }

    /// 缩略图截好了：只换这一格的画面，不重排应用栏。
    private func minimizedThumbnailChanged(_ windowID: String) {
        let id = "system:window:" + windowID
        guard !isEnding, let entry = minimizedWindows[id],
              let pid = ShelfAppActions.running(entry.application)?.processIdentifier else { return }
        bar.updateRuntime([minimizedItem(id, application: entry.application, window: entry.window, pid: pid)])
    }

    private func restoreMinimizedWindow(_ id: String, entry: (application: AppReference, window: AppWindowInfo)) {
        panel.hide(); filesPanel.hide(); widgets.hidePanel()
        // 点击最小化图标瞬间即收拢槽位，与 0.2s 原生缩放展开同步；若目标应用拒绝对话，0.9s 后兜底复原入口。
        restoringMinimizedWindows[id] = ProcessInfo.processInfo.systemUptime + 0.9
        refreshBar()
        AppWindowService.shared.select(entry.window, in: entry.application)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) { [weak self] in
            guard let self, self.restoringMinimizedWindows.removeValue(forKey: id) != nil else { return }
            self.refreshBar()
        }
    }

    private func showManager(selectedID: UUID? = nil) {
        showSettings(.groups, groupID: selectedID)
    }
    private func showSettings(_ page: SettingsWindowController.Page? = nil, groupID: UUID? = nil, widgetID: String? = nil) {
        panel.hide(); filesPanel.hide(); widgets.hidePanel()
        var configuration = store.configuration
        if configuration.options == nil { configuration.options = nativeOptions() }
        settings.show(page, groupID: groupID, widgetID: widgetID, configuration: configuration)
    }
    private func quit() { NSApp.terminate(nil) }

    private func showError(_ error: Error) {
        log?.record("错误：\(error.localizedDescription)")
        let alert = NSAlert()
        alert.messageText = "DockApex"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "好")
        NSApp.activate()
        alert.runModal()
    }
}
