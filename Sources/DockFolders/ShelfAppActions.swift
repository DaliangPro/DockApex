import AppKit

/// 每次用户点击都开启一个操作代次；异步读取、动画和启动回调共享它。
/// 用户切到其他应用后，旧回调仍可完成读取，但不得再激活或隐藏应用。
struct ShelfInteractionToken: Equatable, Sendable { fileprivate let generation: UInt64 }

struct ShelfApplicationIdentity: Equatable, Sendable {
    let pid: pid_t
    let launchTime: TimeInterval?
    let path: String?

    @MainActor init(_ application: NSRunningApplication) {
        pid = application.processIdentifier
        launchTime = application.launchDate?.timeIntervalSince1970
        path = application.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path
    }

    init(pid: pid_t, launchTime: TimeInterval?, path: String?) {
        self.pid = pid; self.launchTime = launchTime; self.path = path
    }
}

/// 与 NSWorkspace 分离的状态规则，便于验证迟到回调与真实焦点切换。
struct ShelfInteractionState {
    private var generation: UInt64 = 0
    private var targetPath: String?
    private var initial: ShelfApplicationIdentity?
    private var targetBecameFrontmost = false
    private var valid = false

    mutating func begin(targetPath: String, initial: ShelfApplicationIdentity?) -> ShelfInteractionToken {
        generation &+= 1
        self.targetPath = targetPath; self.initial = initial
        targetBecameFrontmost = initial?.path == targetPath
        valid = true
        return ShelfInteractionToken(generation: generation)
    }

    mutating func permits(_ token: ShelfInteractionToken, frontmost: ShelfApplicationIdentity?, ownPID: pid_t) -> Bool {
        guard token.generation == generation, valid else { return false }
        guard let frontmost else { return true }
        if frontmost.path == targetPath { targetBecameFrontmost = true; return true }
        // 非激活面板不会夺取原应用；管理窗口内点击时本进程也可以作为起点。
        if !targetBecameFrontmost, frontmost == initial { return true }
        if frontmost.pid == ownPID, initial?.pid == ownPID, !targetBecameFrontmost { return true }
        valid = false
        return false
    }

    mutating func observe(_ frontmost: ShelfApplicationIdentity, ownPID: pid_t) -> Bool {
        permits(ShelfInteractionToken(generation: generation), frontmost: frontmost, ownPID: ownPID)
    }
}

@MainActor
final class ShelfInteractionCoordinator {
    static let shared = ShelfInteractionCoordinator()
    private var state = ShelfInteractionState()
    private var operation: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    private init() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let identity = MainActor.assumeIsolated { ShelfApplicationIdentity(application) }
            Task { @MainActor [weak self] in
                guard let self, NSWorkspace.shared.frontmostApplication.map(ShelfApplicationIdentity.init) == identity else { return }
                if !state.observe(identity, ownPID: ProcessInfo.processInfo.processIdentifier) { operation?.cancel(); operation = nil }
            }
        }
    }

    func begin(_ app: AppReference) -> ShelfInteractionToken {
        operation?.cancel(); operation = nil
        return state.begin(targetPath: app.path, initial: NSWorkspace.shared.frontmostApplication.map(ShelfApplicationIdentity.init))
    }

    func permits(_ token: ShelfInteractionToken) -> Bool {
        state.permits(token, frontmost: NSWorkspace.shared.frontmostApplication.map(ShelfApplicationIdentity.init),
                      ownPID: ProcessInfo.processInfo.processIdentifier)
    }

    func track(_ task: Task<Void, Never>, for token: ShelfInteractionToken) {
        guard permits(token) else { task.cancel(); return }
        operation?.cancel(); operation = task
    }
}

/// NSRunningApplication 的 false 返回值不代表目标状态没有发生；先给工作区事件完成递送。
@MainActor
enum ShelfAppActionVerification {
    static func shouldReportFailure(isCurrent: () -> Bool, hasReachedState: () -> Bool, permits: () -> Bool,
                                    wait: () async throws -> Void = { try await Task.sleep(for: .milliseconds(300)) }) async -> Bool {
        guard !Task.isCancelled, permits(), isCurrent(), !hasReachedState() else { return false }
        do { try await wait() } catch { return false }
        return !Task.isCancelled && permits() && isCurrent() && !hasReachedState()
    }
}

@MainActor
enum ShelfAppActions {
    static func running(_ app: AppReference) -> NSRunningApplication? {
        ShelfRunningApplications.shared.running(app)
    }

    /// 给人看的名字：与访达和原生 Dock 一样用系统显示名（访达、微信、百度网盘），存下的常是英文名。App 不在了才用存下的。
    static func displayName(_ app: AppReference) -> String {
        if let name = displayNames[app] { return name }
        guard FileManager.default.fileExists(atPath: app.path) else { return app.name }
        let name = (FileManager.default.displayName(atPath: app.path) as NSString).deletingPathExtension
        displayNames[app] = name
        return name
    }
    private static var displayNames: [AppReference: String] = [:]

    static func icon(_ app: AppReference) -> NSImage {
        DockIconProvider.shared.icon(for: app)
    }

    static func open(_ app: AppReference, modifiers: NSEvent.ModifierFlags = []) {
        let interaction = ShelfInteractionCoordinator.shared.begin(app)
        let relevant = modifiers.intersection([.command, .option])
        if relevant == .command {
            NSWorkspace.shared.activateFileViewerSelecting([app.appURL])
            return
        }
        let previousApplication = NSWorkspace.shared.frontmostApplication
        let previousIdentity = previousApplication.map(ShelfApplicationIdentity.init)
        let previousProcessIdentity = previousApplication.flatMap { ShelfRunningProcessIdentity.capture($0.processIdentifier) }
        if relevant == .option, let target = running(app), target.isActive {
            target.hide()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        // 保留 reopen 事件（包括无窗口应用），但由仍然有效的回调决定是否激活。
        configuration.activates = false
        configuration.allowsRunningApplicationSubstitution = false
        // 启动器拉起的主程序正在运行时直接打开主程序，与点按运行中的 App 一样；没在运行时仍经过启动器，保留它的更新流程。
        let target = running(app).flatMap { ShelfRunningApplications.shared.reference(forPID: $0.processIdentifier) } ?? app
        NSWorkspace.shared.openApplication(at: target.appURL, configuration: configuration) { opened, error in
            let message = error?.localizedDescription
            let openedPID = opened?.processIdentifier
            Task { @MainActor in
                guard ShelfInteractionCoordinator.shared.permits(interaction) else { return }
                if let message { showError(title: "无法打开“\(displayName(app))”", message: message); return }
                if let openedPID, let opened = NSRunningApplication(processIdentifier: openedPID) {
                    ShelfRunningApplications.shared.register(opened)
                }
                guard let target = running(app), target.processIdentifier == openedPID else { return }
                target.unhide(); NSApp.yieldActivation(to: target); target.activate()
                if relevant == [.command, .option] {
                    for reference in ShelfRunningApplications.shared.regularReferences {
                        guard let candidate = running(reference), candidate.processIdentifier != openedPID else { continue }
                        candidate.hide()
                    }
                } else if relevant == .option, let previousApplication, let previousIdentity,
                          let previousProcessIdentity,
                          ShelfRunningProcessIdentity.capture(previousApplication.processIdentifier) == previousProcessIdentity,
                          ShelfApplicationIdentity(previousApplication) == previousIdentity,
                          previousApplication.processIdentifier != openedPID,
                          previousApplication.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                    previousApplication.hide()
                }
                AppWindowService.shared.restoreIfAllMinimized(app, interaction: interaction)
            }
        }
    }

    static func openFiles(_ urls: [URL], with app: AppReference) {
        guard !urls.isEmpty else { return }
        let interaction = ShelfInteractionCoordinator.shared.begin(app)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.open(urls, withApplicationAt: app.appURL, configuration: configuration) { opened, error in
            let message = error?.localizedDescription
            let openedPID = opened?.processIdentifier
            Task { @MainActor in
                guard ShelfInteractionCoordinator.shared.permits(interaction) else { return }
                if let message { showError(title: "“\(displayName(app))”无法打开这些项目", message: message) }
                else {
                    if let openedPID, let opened = NSRunningApplication(processIdentifier: openedPID) {
                        ShelfRunningApplications.shared.register(opened)
                    }
                    if let target = running(app) { target.unhide(); NSApp.yieldActivation(to: target); target.activate() }
                }
            }
        }
    }

    /// 访达菜单旁边留白里的文件夹按钮。找不到的（移走了、磁盘没接上）先不放，接上就回来。
    private static func finderFolders(_ saved: [String]?, _ onActivate: (() -> Void)?) -> [GlassOptionButton] {
        FinderFolders(saved: saved).entries.filter { FileManager.default.fileExists(atPath: $0.path) }.map { entry in
            DockEndAction.button(symbol: entry.symbol, name: folderName(entry)) {
                onActivate?()
                openFolder(URL(fileURLWithPath: entry.path, isDirectory: true))
            }
        }
    }
    static func folderName(_ entry: FinderFolders.Entry) -> String { entry.name ?? FileManager.default.displayName(atPath: entry.path) }
    /// 打开文件夹的窗口；检查时换成假的。
    static var openFolder: (URL) -> Void = { NSWorkspace.shared.open($0) }

    /// 顺序与原生 Dock 一致：窗口在上，选项类在中间（不收进子菜单；`extraItems` 是“移除 / 保留”这类由栏决定的项，排在最前），
    /// 显示所有窗口、隐藏、退出在最下面。按住 Option 时隐藏变隐藏其他、退出变强制退出；没有响应时直接给强制退出。
    /// folders 是访达旁边放的文件夹，只对访达有用。
    static func applicationMenu(_ app: AppReference, extraItems: [NSMenuItem] = [], folders: [String]? = nil, onActivate: (() -> Void)? = nil) -> NSMenu {
        let menu = ShelfApplicationMenu(application: app, onWindowSelected: onActivate)
        let target = running(app), isFinder = app.bundleIdentifier == "com.apple.finder"
        let unresponsive = target.map(AppDockCommands.isUnresponsive) ?? false
        if unresponsive {
            let status = NSMenuItem(title: "应用程序没有响应", action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status); menu.addItem(.separator())
        }
        for item in extraItems { menu.addItem(item) }
        if isFinder { menu.endButtons = finderFolders(folders, onActivate) }
        if !isFinder {
            if AppLoginItems.isSupported {
                let login = ShelfMenuItem("登录时打开") { toggleLoginItem(app) }
                login.state = AppLoginItems.contains(app.appURL) ? .on : .off
                menu.loginItem = login
                menu.addItem(login)
            }
            menu.addItem(ShelfMenuItem("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([app.appURL]); onActivate?() })
        }
        if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
        guard let target else {
            menu.addItem(ShelfMenuItem("打开") { open(app); onActivate?() })
            // 名称与原生 Dock 一致。
            if BackgroundApplications.shared.entry(for: app) != nil {
                menu.addItem(ShelfMenuItem("停止在后台运行") { stopInBackground(app) })
            }
            return menu
        }
        let quit = ShelfMenuItem("强制退出") {
            guard ShelfRunningApplications.shared.isCurrent(target) else { return }
            forceQuit(app)
        }
        quit.stepsAside = true
        if unresponsive { menu.addItem(quit); return menu }
        // 常用窗口直接出现在当前菜单，菜单打开后的 AX 更新也在原处补全。
        menu.installCachedWindows()
        if AppDockCommands.canShowAllWindows {
            menu.addItem(ShelfMenuItem("显示所有窗口") {
                guard ShelfRunningApplications.shared.isCurrent(target) else { return }
                _ = ShelfInteractionCoordinator.shared.begin(app)
                AppDockCommands.showAllWindows(of: target); onActivate?()
            })
        }
        let hide = ShelfMenuItem(target.isHidden ? "显示" : "隐藏") {
            let interaction = ShelfInteractionCoordinator.shared.begin(app)
            guard ShelfRunningApplications.shared.isCurrent(target) else { return }
            if target.isHidden { open(app); onActivate?() }
            else if !target.hide() {
                reportUnfulfilledAction(target, interaction: interaction, hasReachedState: { target.isHidden },
                    title: "未能隐藏“\(displayName(app))”", message: "应用仍未隐藏，请稍后重试。")
            }
        }
        hide.stepsAside = !target.isHidden
        menu.addItem(hide)
        menu.addAlternate(ShelfMenuItem("隐藏其他") {
            guard ShelfRunningApplications.shared.isCurrent(target) else { return }
            _ = ShelfInteractionCoordinator.shared.begin(app)
            open(app)
            for other in NSWorkspace.shared.runningApplications
            where other.activationPolicy == .regular && other != target && other != .current && !other.isHidden { other.hide() }
        })
        if !isFinder {
            let leave = ShelfMenuItem("退出") {
                let interaction = ShelfInteractionCoordinator.shared.begin(app)
                guard ShelfRunningApplications.shared.isCurrent(target) else { return }
                if !target.terminate() {
                    reportUnfulfilledAction(target, interaction: interaction, hasReachedState: { target.isTerminated },
                        title: "“\(displayName(app))”尚未退出", message: "请检查应用是否有待处理的确认对话框；必要时可使用强制退出。")
                }
            }
            leave.stepsAside = true
            menu.addItem(leave)
            menu.addAlternate(quit)
        }
        return menu
    }

    private static func toggleLoginItem(_ app: AppReference) {
        let enable = !AppLoginItems.contains(app.appURL)
        AppLoginItems.set(enable, for: app.appURL) { done in
            guard !done else { return }
            showError(title: enable ? "未能把“\(displayName(app))”设为登录时打开" : "未能取消“\(displayName(app))”登录时打开",
                      message: "请在“系统设置 › 通用 › 登录项与扩展”中更改。")
        }
    }

    static func showError(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate()
        alert.runModal()
    }

    static func forceQuit(_ app: AppReference) {
        _ = ShelfInteractionCoordinator.shared.begin(app)
        guard let running = running(app) else { return }
        let alert = NSAlert()
        alert.messageText = "强制退出“\(displayName(app))”？"
        alert.informativeText = "尚未保存的更改可能会丢失。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "强制退出")
        NSApp.activate()
        if alert.runModal() == .alertSecondButtonReturn,
           let current = self.running(app), current === running,
           ShelfRunningApplications.shared.isCurrent(current) {
            let interaction = ShelfInteractionCoordinator.shared.begin(app)
            if !current.forceTerminate() {
                reportUnfulfilledAction(current, interaction: interaction, hasReachedState: { current.isTerminated },
                    title: "“\(displayName(app))”尚未退出", message: "强制退出后应用仍在运行，请稍后重试。")
            }
        }
    }

    /// 前台程序已退出、进程还留在后台的 App：确认后结束留下的进程。确认期间它们可能已变，点下时重新取。
    static func stopInBackground(_ app: AppReference) {
        _ = ShelfInteractionCoordinator.shared.begin(app)
        guard BackgroundApplications.shared.entry(for: app) != nil else { return }
        let alert = NSAlert()
        alert.messageText = "停止“\(displayName(app))”在后台运行？"
        alert.informativeText = "正在后台进行的工作会中断。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "停止")
        NSApp.activate()
        guard alert.runModal() == .alertSecondButtonReturn,
              let entry = BackgroundApplications.shared.entry(for: app) else { return }
        Task { @MainActor in
            let stopped = await BackgroundApplications.terminate(entry.processes)
            BackgroundApplications.shared.refresh()
            if !stopped { showError(title: "“\(displayName(app))”仍在后台运行", message: "有进程没能结束，可在“活动监视器”中查看。") }
        }
    }

    private static func reportUnfulfilledAction(_ target: NSRunningApplication, interaction: ShelfInteractionToken,
                                                hasReachedState: @escaping @MainActor () -> Bool,
                                                title: String, message: String) {
        let task = Task { @MainActor in
            guard await ShelfAppActionVerification.shouldReportFailure(
                isCurrent: { ShelfRunningApplications.shared.isCurrent(target) }, hasReachedState: hasReachedState,
                permits: { ShelfInteractionCoordinator.shared.permits(interaction) }) else { return }
            showError(title: title, message: message)
        }
        ShelfInteractionCoordinator.shared.track(task, for: interaction)
    }

    static func groupIcon(_ group: AppGroup) -> NSImage {
        DockIconProvider.shared.groupIcon(for: group)
    }
}

final class ShelfMenuItem: NSMenuItem {
    private let handler: () -> Void
    /// 选了之后这个 App 会让出前台（退出、隐藏），系统随即换上另一个 App。
    var stepsAside = false
    init(_ title: String, key: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: key)
        target = self
    }
    required init(coder: NSCoder) { fatalError("不支持从归档载入菜单") }
    @objc private func invoke() { handler() }

    /// 能连着勾的项：点了之后玻璃菜单不收，照新的情况更新勾选。
    private(set) var update: (() -> Void)?
    static func check(_ title: String, isOn: @escaping () -> Bool, isEnabled: @escaping () -> Bool = { true }, handler: @escaping () -> Void) -> ShelfMenuItem {
        let item = ShelfMenuItem(title, handler: handler)
        item.update = { [weak item] in item?.state = isOn() ? .on : .off; item?.isEnabled = isEnabled() }
        item.update?()
        return item
    }
}
