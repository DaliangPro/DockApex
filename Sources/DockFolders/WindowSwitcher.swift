import AppKit
import Carbon
@preconcurrency import ScreenCaptureKit

/// ⌥Tab 切换窗口（2026-12-23 用户定稿）：列出所有桌面上的窗口，按最近用过的排。快速按一下回到上一个窗口，不弹面板；
/// 按住 ⌥ 时屏幕正中出现一块玻璃，Tab、方向键或指针选，松开 ⌥ 就切过去，Esc 不切。系统的 ⌘Tab 不动。
/// 画面只在面板弹出来时给列出的窗口各截一张，只存内存，窗口关了就丢；平时不截，快速按一下时也不截。
@MainActor
final class WindowSwitcher {
    static let shared = WindowSwitcher()

    /// 和系统打交道的几件事；检查时换成假的，不动用户的窗口。
    struct System {
        /// 现在的窗口，和眼前正在用的那个。
        var windows: @MainActor (_ recent: [UInt32]) async -> (windows: [SwitchableWindow], current: UInt32?)
        var activate: @MainActor (SwitchableWindow) -> Void
        var capture: @Sendable ([SwitchableWindow], CGFloat, @escaping @MainActor @Sendable (UInt32, CGImage) -> Void) async -> Void
        var icon: @MainActor (Int32) -> NSImage
        var holdsOption: @MainActor () -> Bool
        var listensToKeys = true
    }

    /// 按住这么久才弹面板。
    static let patience: TimeInterval = 0.15

    private(set) var isEnabled = false
    /// 开着但没登记上：⌥Tab 已被别的 App 占用。
    private(set) var isTaken = false
    var log: ((String) -> Void)?
    var system = System.live

    private struct Session {
        let backward: Bool
        let startedAt = ProcessInfo.processInfo.systemUptime
        var windows: [SwitchableWindow] = []
        var index = 0
        var loaded = false
        /// 列表还没到时按的键，到了补上。
        var moves: [WindowSwitchGrid.Move] = []
        var released = false
    }
    private var session: Session?
    private var token = 0
    private var recent = RecentWindows()
    private var thumbnails: [UInt32: CGImage] = [:]
    private var hotKeys: [EventHotKeyRef] = []
    private var hotKeyHandler: EventHandlerRef?
    private var keyTap: DockMenuKeyTap?
    private var watch: Timer?
    private var pendingShow: DispatchWorkItem?
    private var pendingNote: DispatchWorkItem?
    private var captureTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var clicks: Any?
    private var panel: WindowSwitchPanel?

    var isShown: Bool { panel?.isPresented == true }
    var isActive: Bool { session != nil }
    var selection: SwitchableWindow? { session.flatMap { $0.windows.indices.contains($0.index) ? $0.windows[$0.index] : nil } }
    var thumbnailCount: Int { thumbnails.count }
    var recentNumbers: [UInt32] { recent.numbers }

    // MARK: 开关

    func setEnabled(_ on: Bool) {
        guard on != isEnabled else { return }
        isEnabled = on
        if on {
            registerHotKeys()
            observe()
            noteCurrentSoon()
            // 面板的玻璃第一次要算约 0.03 秒，启动忙完后先建好，第一次按也一样快。
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in MainActor.assumeIsolated { if self?.isEnabled == true { self?.prepare() } } }
        } else {
            cancel()
            unregisterHotKeys()
            isTaken = false
            for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
            observers = []
            AppWindowService.shared.onWindowFocused = nil
            pendingNote?.cancel(); pendingNote = nil
            thumbnails = [:]; recent = RecentWindows()
        }
    }

    private static let signature: OSType = 0x44415754 // DAWT

    private func registerHotKeys() {
        guard system.listensToKeys, hotKeys.isEmpty else { return }
        if hotKeyHandler == nil {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                var id = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == WindowSwitcher.signature else { return OSStatus(eventNotHandledErr) }
                let backward = id.id == 2
                MainActor.assumeIsolated { WindowSwitcher.shared.press(backward: backward) }
                return noErr
            }, 1, &kind, nil, &hotKeyHandler)
        }
        for (id, modifiers) in [(1, optionKey), (2, optionKey | shiftKey)] {
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(kVK_Tab), UInt32(modifiers), EventHotKeyID(signature: Self.signature, id: UInt32(id)),
                                             GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &reference)
            if status == noErr, let reference { hotKeys.append(reference) }
        }
        let taken = hotKeys.isEmpty
        if taken != isTaken { isTaken = taken; if taken { log?("⌥Tab 已被别的 App 占用，切换窗口没有启用。") } }
    }

    private func unregisterHotKeys() {
        for key in hotKeys { UnregisterEventHotKey(key) }
        hotKeys = []
    }

    // MARK: 最近用过

    private func observe() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteCurrentSoon() }
            })
        }
        AppWindowService.shared.onWindowFocused = { [weak self] in self?.noteCurrentSoon() }
    }

    /// 换了 App、窗口或桌面，等画面停下来记一次正在用的窗口；顺便丢掉已经关掉的窗口的画面。
    private func noteCurrentSoon() {
        guard pendingNote == nil, session == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingNote = nil
                Task { await self.noteCurrent() }
            }
        }
        pendingNote = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func noteCurrent() async {
        let now = await system.windows(recent.numbers)
        guard isEnabled, session == nil else { return }
        if let current = now.current { recent.use(current) }
        prune(keeping: now.windows)
    }

    private func prune(keeping windows: [SwitchableWindow]) {
        guard !thumbnails.isEmpty else { return }
        let alive = Set(windows.map(\.number))
        thumbnails = thumbnails.filter { alive.contains($0.key) }
    }

    // MARK: 一次切换

    /// ⌥Tab 按下（含会话中再按）。
    func press(backward: Bool) {
        guard isEnabled else { return }
        if session != nil { move(backward ? .previous : .next); return }
        token += 1
        let token = token
        session = Session(backward: backward)
        pendingNote?.cancel(); pendingNote = nil
        listen()
        Task {
            let now = await system.windows(recent.numbers)
            guard self.token == token, session != nil else { return }
            loaded(now.windows, current: now.current)
        }
    }

    private func loaded(_ windows: [SwitchableWindow], current: UInt32?) {
        guard var session, !windows.isEmpty else { finish(); return }
        // 正在用的窗口一定排第一：它可能刚打开，还没来得及记。
        var windows = windows
        if let current, let index = windows.firstIndex(where: { $0.number == current && !$0.isParked }) {
            windows.insert(windows.remove(at: index), at: 0)
            recent.use(current)
        }
        prune(keeping: windows)
        session.windows = windows; session.loaded = true
        session.index = WindowSwitchGrid.start(count: windows.count, backward: session.backward, currentIsFirst: current != nil && windows[0].number == current)
        let grid = self.grid(windows.count)
        for move in session.moves { session.index = grid.index(from: session.index, move) }
        let moved = !session.moves.isEmpty
        session.moves = []
        self.session = session
        if session.released { commit(); return }
        let left = moved ? 0 : Self.patience - (ProcessInfo.processInfo.systemUptime - session.startedAt)
        guard left > 0 else { show(); return }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.show() } }
        pendingShow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + left, execute: work)
    }

    private var screen: NSScreen? { NSScreen.main ?? NSScreen.screens.first }

    private func grid(_ count: Int) -> WindowSwitchGrid {
        let area = screen?.visibleFrame.size ?? CGSize(width: 1440, height: 860)
        return WindowSwitchGrid(count: count, area: CGSize(width: area.width - 80, height: area.height - 60))
    }

    func move(_ move: WindowSwitchGrid.Move) {
        guard var session else { return }
        guard session.loaded else { self.session?.moves.append(move); return }
        session.index = grid(session.windows.count).index(from: session.index, move)
        self.session = session
        if isShown { panel?.select(session.index) } else { show() }
    }

    private func point(at index: Int) {
        guard let count = session?.windows.count, index < count, session?.index != index else { return }
        session?.index = index
        panel?.select(index)
    }

    func prepare() {
        guard panel == nil else { return }
        let panel = WindowSwitchPanel()
        panel.onPoint = { [weak self] in self?.point(at: $0) }
        panel.onPick = { [weak self] in self?.point(at: $0); self?.commit() }
        self.panel = panel
    }

    private func show() {
        pendingShow?.cancel(); pendingShow = nil
        guard let session, session.loaded, !isShown, let screen else { return }
        prepare()
        guard let panel else { return }
        var icons: [Int32: NSImage] = [:]
        for window in session.windows where icons[window.pid] == nil { icons[window.pid] = system.icon(window.pid) }
        let grid = grid(session.windows.count)
        panel.present(session.windows, icons: icons, thumbnails: thumbnails, grid: grid, selected: session.index, on: screen)
        // 点别处就是不切了。
        if system.listensToKeys {
            clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
                Task { @MainActor [weak self] in self?.cancel() }
            }
        }
        // 从选中的那个开始往后截，先看到的先有画面。
        let ordered = Array(session.windows[session.index...] + session.windows[..<session.index])
        let token = token, capture = system.capture
        let side = max(grid.pictureSize.width, grid.pictureSize.height) * screen.backingScaleFactor
        captureTask = Task.detached(priority: .userInitiated) { [weak self] in
            await capture(ordered, side) { number, image in self?.store(image, for: number, token: token) }
        }
    }

    private func store(_ image: CGImage, for number: UInt32, token: Int) {
        guard self.token == token, session != nil, thumbnails[number] != nil || thumbnails.count < 64 else { return }
        thumbnails[number] = image
        panel?.setThumbnail(image, for: number)
    }

    /// 松开 ⌥：切过去。
    func commit() {
        guard let current = session else { return }
        guard current.loaded else { session?.released = true; return }
        let target = selection
        finish()
        guard let target else { return }
        recent.use(target.number)
        system.activate(target)
    }

    func cancel() { if session != nil { finish() } }

    private func finish() {
        token += 1
        session = nil
        pendingShow?.cancel(); pendingShow = nil
        captureTask?.cancel(); captureTask = nil
        watch?.invalidate(); watch = nil
        keyTap?.stop(); keyTap = nil
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        panel?.dismiss()
        if isEnabled { registerHotKeys() }
    }

    // MARK: 按键

    /// 会话期间按键都归这里。监听收得到 Tab 时先撤下热键，长按 Tab 才会连着往后走；
    /// 密码框里监听收不到按键，热键就留着。松开 ⌥ 另外每 0.03 秒核对一次，漏了通知也不会卡住。
    private func listen() {
        guard system.listensToKeys else { return }
        let tap = DockMenuKeyTap(onKey: { [weak self] code, flags in self?.key(code, shift: flags.contains(.maskShift)) ?? false },
                                 onFlags: { [weak self] flags in if !flags.contains(.maskAlternate) { self?.commit() } })
        keyTap = tap
        if tap.isListening, !IsSecureEventInputEnabled() { unregisterHotKeys() }
        let timer = Timer(timeInterval: 0.03, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session?.released == false, !self.system.holdsOption() else { return }
                self.commit()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watch = timer
    }

    /// 会话中别的键一律吞掉：按着 ⌥ 打字会在当前 App 里输入特殊符号。
    func key(_ code: Int64, shift: Bool) -> Bool {
        guard session != nil else { return false }
        switch Int(code) {
        case kVK_Tab: move(shift ? .previous : .next)
        case kVK_RightArrow: move(.right)
        case kVK_LeftArrow: move(.left)
        case kVK_DownArrow: move(.down)
        case kVK_UpArrow: move(.up)
        case kVK_Escape: cancel()
        case kVK_Return, kVK_ANSI_KeypadEnter: commit()
        default: break
        }
        return true
    }

    /// 仅诊断：只记数量与状态，不记窗口标题。
    var summary: [String: Any] {
        ["enabled": isEnabled, "taken": isTaken, "shown": isShown, "recent": recent.numbers.count, "thumbnails": thumbnails.count]
    }
}

// MARK: 真实系统

extension WindowSwitcher.System {
    @MainActor static var live: Self {
        Self(windows: { recent in
            let list = await Task.detached(priority: .userInitiated) { WindowListFeed.shared.desktops() }.value
            var names: [Int32: String] = [:], parked: [SwitchableWindow] = [], titles: [UInt32: String] = [:]
            for app in ShelfRunningApplications.shared.regularReferences {
                if let running = ShelfAppActions.running(app) { names[running.processIdentifier] = ShelfAppActions.displayName(app) }
            }
            let listed = Set(list.windows.map(\.number))
            for entry in AppWindowService.shared.cachedSnapshots {
                let pid = entry.snapshot.processIdentifier
                let hidden = ShelfAppActions.running(entry.application)?.isHidden == true
                for window in entry.snapshot.windows {
                    guard let number = window.cgWindowID else { continue }
                    titles[number] = window.title
                    guard window.isMinimized || hidden, !listed.contains(number) else { continue }
                    parked.append(SwitchableWindow(number: number, pid: pid, title: window.title, size: window.quartzFrame?.size ?? .zero,
                                                   place: window.isMinimized ? .minimized : .hidden, accessibilityID: window.id))
                }
            }
            var filled = list
            for index in filled.windows.indices where filled.windows[index].title.isEmpty {
                filled.windows[index].title = titles[filled.windows[index].number] ?? ""
            }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let shown = Set(list.spaces.filter(\.isCurrent).map(\.id))
            let current = list.windows.first { $0.pid == front && shown.contains($0.space) }?.number
            return (SwitchableWindow.arranged(filled, parked: parked, names: names, recent: recent), current)
        }, activate: { window in
            guard let app = ShelfRunningApplications.shared.reference(forPID: window.pid) else { return }
            if window.isParked, let id = window.accessibilityID,
               let info = AppWindowService.shared.cachedWindows(for: app)?.windows.first(where: { $0.id == id }) {
                AppWindowService.shared.select(info, in: app)
            } else {
                WindowFronter.bringForward(window, app: app)
            }
        }, capture: { windows, side, deliver in
            guard CGPreflightScreenCaptureAccess(),
                  let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) else { return }
            let found = Dictionary(content.windows.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
            let targets = windows.compactMap { window in found[window.number].map { (window.number, $0) } }
            // 四张一起截：几十个窗口时也很快补齐，又不会一下子占满窗口服务。
            await withTaskGroup(of: Void.self) { group in
                for (index, target) in targets.enumerated() {
                    if index >= 4 { await group.next() }
                    guard !Task.isCancelled else { break }
                    group.addTask {
                        guard !Task.isCancelled,
                              let image = await WindowCapture.image(of: target.1, size: target.1.frame.size, longSide: side),
                              !Task.isCancelled else { return }
                        await deliver(target.0, image)
                    }
                }
            }
        }, icon: { pid in
            ShelfRunningApplications.shared.reference(forPID: pid).map(ShelfAppActions.icon)
                ?? NSRunningApplication(processIdentifier: pid)?.icon ?? NSImage()
        }, holdsOption: { CGEventSource.flagsState(.combinedSessionState).contains(.maskAlternate) })
    }
}

/// 把某个窗口切到最前，在别的桌面或全屏页面上时系统会跟着换过去。用系统私有接口按窗口编号设前台（与 yabai、AltTab 同一做法），
/// 取不到时退回普通的激活。只设前台时系统留在眼前的桌面，要让那个窗口自己提到前面才换（12-23 实测）；
/// 辅助功能只列得出眼前桌面上的窗口，别的桌面上的按元素编号逐个试出来。
@MainActor
enum WindowFronter {
    private typealias Process = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias Front = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> CGError
    private typealias Post = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private static let api: (process: Process, front: Front, post: Post)? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW | RTLD_LOCAL),
              let process = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID"),
              let front = dlsym(skyLight, "_SLPSSetFrontProcessWithOptions"), let post = dlsym(skyLight, "SLPSPostEventRecordTo") else { return nil }
        return (unsafeBitCast(process, to: Process.self), unsafeBitCast(front, to: Front.self), unsafeBitCast(post, to: Post.self))
    }()

    @discardableResult
    static func setFront(_ number: UInt32, of pid: pid_t) -> Bool {
        var serial = ProcessSerialNumber()
        guard let api, api.process(pid, &serial) == noErr else { return false }
        // 0x200：当作用户自己的操作，只提这一个窗口。
        guard api.front(&serial, number, 0x200) == .success else { return false }
        // 再发一对事件让它成为接收键盘的窗口；同一个 App 有几个窗口时少了这步，键盘还在原来那个上。
        var record = [UInt8](repeating: 0, count: 0xf8)
        record[0x04] = 0xf8; record[0x3a] = 0x10
        withUnsafeBytes(of: number) { for (offset, byte) in $0.enumerated() { record[0x3c + offset] = byte } }
        for offset in 0x20..<0x30 { record[offset] = 0xff }
        for phase in [UInt8(1), 2] { record[0x08] = phase; _ = api.post(&serial, &record) }
        return true
    }

    /// 别的桌面上的窗口提到前面。逐个试编号，本机 12 个 App 用 12～160 毫秒；AX 每次都要等对方答复，不在主线程做。
    nonisolated static func raise(_ number: UInt32, of pid: pid_t, limit: TimeInterval = 0.6) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let element = element(number, of: pid, limit: limit) else { return false }
            AXUIElementSetMessagingTimeout(element, 0.2)
            return AXUIElementPerformAction(element, kAXRaiseAction as CFString) == .success
        }.value
    }

    private typealias MakeElement = @convention(c) (CFData) -> Unmanaged<AXUIElement>?
    private typealias WindowNumber = @convention(c) (AXUIElement, UnsafeMutablePointer<UInt32>) -> AXError
    private nonisolated static let elements: (make: MakeElement, number: WindowNumber)? = {
        let all = UnsafeMutableRawPointer(bitPattern: -2)
        guard let make = dlsym(all, "_AXUIElementCreateWithRemoteToken"), let number = dlsym(all, "_AXUIElementGetWindow") else { return nil }
        return (unsafeBitCast(make, to: MakeElement.self), unsafeBitCast(number, to: WindowNumber.self))
    }()

    nonisolated static func element(_ number: UInt32, of pid: pid_t, limit: TimeInterval) -> AXUIElement? {
        guard let elements else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + limit
        // 令牌 20 字节：进程号、0、固定的 "coco"、元素编号。
        var token = Data(count: 20)
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: pid) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: Int32(0x636f_636f)) { Data($0) })
        for id in UInt64(0)..<60_000 {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            token.replaceSubrange(12..<20, with: withUnsafeBytes(of: id) { Data($0) })
            guard let element = elements.make(token as CFData)?.takeRetainedValue() else { continue }
            AXUIElementSetMessagingTimeout(element, 0.1)
            var role: CFTypeRef?, found: UInt32 = 0
            guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success, role as? String == kAXWindowRole,
                  elements.number(element, &found) == .success, found == number else { continue }
            return element
        }
        return nil
    }

    static func bringForward(_ window: SwitchableWindow, app: AppReference) {
        let interaction = ShelfInteractionCoordinator.shared.begin(app), number = window.number, pid = window.pid
        guard setFront(number, of: pid) else {
            if let running = ShelfAppActions.running(app) { NSApp.yieldActivation(to: running); running.activate() }
            return
        }
        // 没切成功时按辅助功能再提一次；中途用户又点了别的就不管了。
        let task = Task { @MainActor in
            // 一次都没露过面的窗口还没有元素，找不到；普通激活时系统会换到这个 App 有窗口的桌面。
            if window.place != .here, !(await raise(number, of: pid)), !Task.isCancelled, let running = ShelfAppActions.running(app) {
                NSApp.yieldActivation(to: running); running.activate()
            }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, ShelfInteractionCoordinator.shared.permits(interaction),
                  NSWorkspace.shared.frontmostApplication?.processIdentifier != pid else { return }
            if let info = AppWindowService.shared.cachedWindows(for: app)?.windows.first(where: { $0.cgWindowID == number }) {
                AppWindowService.shared.select(info, in: app, interaction: interaction, reportsFailure: false)
            } else if let running = ShelfAppActions.running(app) { NSApp.yieldActivation(to: running); running.activate() }
        }
        ShelfInteractionCoordinator.shared.track(task, for: interaction)
    }
}
