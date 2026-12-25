import AppKit
import Darwin

/// 窗口让位和浮窗避让通过子进程按需读取窗口列表，避免占用主程序的窗口服务连接。
/// 平时只读窗口编号、所属进程、层级、透明度和外框，不读窗口名称和画面；按 ⌥Tab 时另要一份所有桌面的窗口，带标题（DesktopWindowReader）。
enum WindowFeed {
    struct Window: Equatable, Sendable {
        var number: CGWindowID
        var owner: pid_t
        var layer: Int
        var alpha: Double
        /// 窗口服务的坐标（左上为原点），与 CGWindowListCopyWindowInfo 的外框相同。
        var bounds: CGRect
    }

    /// 子进程入口。用法：DockFolders --window-feed <主程序进程号>（只用于日志区分，不排除任何窗口）
    static func runIfRequested() -> Bool {
        guard CommandLine.arguments.contains("--window-feed") else { return false }
        signal(SIGPIPE, SIG_IGN)
        let lock = NSLock()
        let send: @Sendable (String) -> Void = { line in
            let bytes = Array((line + "\n").utf8)
            lock.lock(); defer { lock.unlock() }
            var offset = 0
            while offset < bytes.count {
                let written = bytes[offset...].withUnsafeBufferPointer { write(1, $0.baseAddress, $0.count) }
                if written <= 0 { exit(0) }
                offset += written
            }
        }
        var request: [UInt8] = []
        var byte: UInt8 = 0
        while read(0, &byte, 1) > 0 {
            guard byte == 10 else { request.append(byte); continue }
            // 编号后面带 d 的要所有桌面的窗口。
            let text = String(decoding: request, as: UTF8.self)
            if text.hasSuffix("d") { send("R" + text.dropLast() + " " + DesktopWindowReader.read().encoded) }
            else { send("R" + text + " " + snapshot()) }
            request.removeAll()
        }
        return true
    }

    /// 屏上窗口，前面的在前。
    /// 每个写成“编号 进程号 层级 透明度 x y 宽 高”，分号隔开，不读标题或画面。
    static func snapshot() -> String {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return "" }
        return list.compactMap { info -> String? in
            guard let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return nil }
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            return "\(number) \(owner) \(layer) \(alpha) \(bounds.minX) \(bounds.minY) \(bounds.width) \(bounds.height)"
        }.joined(separator: ";")
    }

    static func parse<S: StringProtocol>(_ text: S) -> [Window] {
        text.split(separator: ";").compactMap { item in
            let parts = item.split(separator: " ")
            guard parts.count == 8, let number = CGWindowID(parts[0]), let owner = pid_t(parts[1]), let layer = Int(parts[2]),
                  let alpha = Double(parts[3]), let x = Double(parts[4]), let y = Double(parts[5]),
                  let width = Double(parts[6]), let height = Double(parts[7]) else { return nil }
            return Window(number: number, owner: owner, layer: layer, alpha: alpha, bounds: CGRect(x: x, y: y, width: width, height: height))
        }
    }

    /// 本进程直接读，子进程不在时退回用。
    static func localWindows() -> [Window] { parse(snapshot()) }
}

/// 所有桌面上真正的窗口。按桌面取窗口、按标记滤掉应用自留的辅助窗口，都是系统私有接口（与 yabai 同一做法，12-23 本机核对）；取不到时交回空的。
enum DesktopWindowReader {
    private typealias Connection = @convention(c) () -> Int32
    private typealias Spaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias Copy = @convention(c) (Int32, UInt32, CFArray, UInt32, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>) -> Unmanaged<CFArray>?
    private typealias Query = @convention(c) (Int32, CFArray, Int32) -> Unmanaged<CFTypeRef>?
    private typealias Result = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias Advance = @convention(c) (CFTypeRef) -> Bool
    private typealias Bits = @convention(c) (CFTypeRef) -> UInt64
    private typealias Number = @convention(c) (CFTypeRef) -> UInt32
    private struct API: Sendable {
        let connection: Connection, spaces: Spaces, copy: Copy, query: Query, result: Result, advance: Advance
        let tags: Bits, attributes: Bits, parent: Number, number: Number
    }
    private static let api: API? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW | RTLD_LOCAL) else { return nil }
        func find<T>(_ name: String, _ type: T.Type) -> T? { dlsym(handle, name).map { unsafeBitCast($0, to: type) } }
        guard let connection = find("SLSMainConnectionID", Connection.self), let spaces = find("SLSCopyManagedDisplaySpaces", Spaces.self),
              let copy = find("SLSCopyWindowsWithOptionsAndTags", Copy.self), let query = find("SLSWindowQueryWindows", Query.self),
              let result = find("SLSWindowQueryResultCopyWindows", Result.self), let advance = find("SLSWindowIteratorAdvance", Advance.self),
              let tags = find("SLSWindowIteratorGetTags", Bits.self), let attributes = find("SLSWindowIteratorGetAttributes", Bits.self),
              let parent = find("SLSWindowIteratorGetParentID", Number.self), let number = find("SLSWindowIteratorGetWindowID", Number.self) else { return nil }
        return API(connection: connection, spaces: spaces, copy: copy, query: query, result: result, advance: advance,
                   tags: tags, attributes: attributes, parent: parent, number: number)
    }()

    static func read() -> DesktopWindowList {
        guard let api, case let connection = api.connection(), connection != 0,
              let displays = api.spaces(connection)?.takeRetainedValue() as? [[String: Any]] else { return DesktopWindowList() }
        var list = DesktopWindowList()
        for display in displays {
            let current = ((display["Current Space"] as? [String: Any])?["id64"] as? NSNumber)?.uint64Value
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                guard let id = (space["id64"] as? NSNumber)?.uint64Value else { continue }
                list.spaces.append(.init(id: id, isFullscreen: (space["type"] as? NSNumber)?.intValue == 4, isCurrent: id == current))
            }
        }
        // 眼前几块屏的桌面一起取，前后次序才是全局的；别的桌面逐个取。
        let shown = list.spaces.filter(\.isCurrent).map(\.id)
        for group in [shown] + list.spaces.filter({ !$0.isCurrent }).map({ [$0.id] }) where !group.isEmpty {
            let numbers = windows(on: group, api, connection)
            guard !numbers.isEmpty else { continue }
            var values = numbers.map { UnsafeRawPointer(bitPattern: UInt($0)) }
            guard let array = CFArrayCreate(nil, &values, values.count, nil),
                  let described = CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]] else { continue }
            var found: [CGWindowID: DesktopWindowList.Window] = [:]
            for info in described {
                guard let number = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                      let owner = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                      (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                      (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0.05,
                      let raw = info[kCGWindowBounds as String] as? [String: Any],
                      let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { continue }
                found[number] = .init(number: number, pid: owner, space: group[0], size: bounds.size, title: info[kCGWindowName as String] as? String ?? "")
            }
            list.windows += numbers.compactMap { found[$0] }
        }
        return list
    }

    private static func windows(on spaces: [UInt64], _ api: API, _ connection: Int32) -> [CGWindowID] {
        var set: UInt64 = 0, clear: UInt64 = 0
        // 2：只要已经上屏的，最小化的、标签页里没露面的不算。
        guard let list = api.copy(connection, 0, spaces.map { NSNumber(value: $0) } as CFArray, 2, &set, &clear)?.takeRetainedValue(),
              CFArrayGetCount(list) > 0, let query = api.query(connection, list, Int32(CFArrayGetCount(list)))?.takeRetainedValue(),
              let iterator = api.result(query)?.takeRetainedValue() else { return [] }
        var real = Set<CGWindowID>()
        while api.advance(iterator) {
            let tags = api.tags(iterator), attributes = api.attributes(iterator)
            // 有父窗口的是附属的小窗（画中画、工具提示）；文档窗口带 1，浮动但可操作的带 2 和 0x80000000。
            guard api.parent(iterator) == 0, attributes & 0x2 != 0 || tags & 0x400000000000000 != 0,
                  tags & 0x1 != 0 || (tags & 0x2 != 0 && tags & 0x80000000 != 0) else { continue }
            real.insert(api.number(iterator))
        }
        return (list as? [NSNumber] ?? []).map(\.uint32Value).filter(real.contains)
    }
}

/// 点按的是哪个应用的普通窗口。点在本应用、菜单栏、Dock 等非普通窗口上时没有结果，调用方不得再向辅助功能查询。
enum MinimizationClickTarget {
    static func owner(at point: CGPoint, eventWindow: CGWindowID, windows: [WindowFeed.Window], ownPID: pid_t) -> pid_t? {
        // 系统事件自带窗口编号时以它为准；没有时取该点最前面的可见窗口。
        let hit = windows.first(where: { eventWindow != 0 && $0.number == eventWindow })
            ?? windows.first(where: { $0.owner != ownPID && $0.alpha > 0.01 && $0.bounds.contains(point) })
        guard let hit, hit.owner != ownPID, hit.owner > 0, (0..<20).contains(hit.layer) else { return nil }
        return hit.owner
    }
}

/// 主程序这边：启动子进程、按需请求窗口列表、关掉它。不要在主线程上等待响应。
/// 只给子进程标准输入、输出两根管道，其他描述符一律不带过去（10-23 实测子进程带走别的管道，会让预留区守护进程收不到结束信号）。
final class WindowListFeed: @unchecked Sendable {
    static let shared = WindowListFeed()

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "io.daliang.dockfolders.window-feed", qos: .userInteractive)
    private var pid: pid_t = 0
    private var input: Int32 = -1
    private var reader: DispatchSourceRead?
    private var exitWatch: DispatchSourceProcess?
    private var nextRequest = 0
    private var pending: [Int: (semaphore: DispatchSemaphore, reply: Reply)] = [:]
    private var restarts = 0
    private var stopped = true
    private var lastError: String?
    private final class Reply: @unchecked Sendable { var text: String? }
    private final class Buffer: @unchecked Sendable { var data = Data() }
    var isRunning: Bool { lock.withLock { pid != 0 } }
    var summary: [String: Any] { lock.withLock {
        ["running": pid != 0, "pid": pid, "restarts": restarts, "error": lastError ?? ""]
    } }

    func start() {
        lock.withLock { stopped = false; restarts = 0 }
        launch()
    }

    func stop() {
        let child: pid_t = lock.withLock {
            stopped = true
            let child = pid
            cleanUpLocked()
            return child
        }
        guard child != 0 else { return }
        // 关掉标准输入它就会自己退出；留一点时间，还在就结束它。
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
            if kill(child, 0) == 0 { kill(child, SIGTERM) }
            waitpid(child, nil, WNOHANG)
        }
    }

    /// 向子进程现要一份当下的列表；子进程不在或超时就在本进程读。不要在主线程上调用。
    func windows(timeout: TimeInterval = 0.5) -> [WindowFeed.Window] {
        ask("", timeout: timeout).map(WindowFeed.parse) ?? WindowFeed.localWindows()
    }

    /// 所有桌面上的窗口，带标题。子进程不在时在本进程读。不要在主线程上调用。
    func desktops(timeout: TimeInterval = 0.8) -> DesktopWindowList {
        ask("d", timeout: timeout).flatMap { DesktopWindowList($0) } ?? DesktopWindowReader.read()
    }

    private func ask(_ kind: String, timeout: TimeInterval) -> String? {
        let reply = Reply()
        let semaphore = DispatchSemaphore(value: 0)
        let request: Int? = lock.withLock {
            guard input >= 0 else { return nil }
            nextRequest += 1
            let bytes = Array("\(nextRequest)\(kind)\n".utf8)
            guard bytes.withUnsafeBufferPointer({ write(input, $0.baseAddress, $0.count) }) == bytes.count else { return nil }
            pending[nextRequest] = (semaphore, reply)
            return nextRequest
        }
        guard let request else { return nil }
        if semaphore.wait(timeout: .now() + timeout) == .success, let text = reply.text { return text }
        lock.withLock { _ = pending.removeValue(forKey: request) }
        return nil
    }

    private func launch() {
        guard let executable = Bundle.main.executableURL?.path else { lock.withLock { lastError = "找不到主程序，窗口列表子进程没有启动。" }; return }
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
        guard pipe(&toChild) == 0 else { lock.withLock { lastError = "建不了管道，窗口列表子进程没有启动。" }; return }
        guard pipe(&fromChild) == 0 else {
            close(toChild[0]); close(toChild[1])
            lock.withLock { lastError = "建不了管道，窗口列表子进程没有启动。" }
            return
        }
        // 主程序留下的两端不让以后启动的其他子进程继承：否则主程序退出后管道还有人拿着，子进程收不到结尾。
        _ = fcntl(toChild[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fromChild[0], F_SETFD, FD_CLOEXEC)
        // 子进程已退出时写入只返回错误，不结束主程序。
        _ = fcntl(toChild[1], F_SETNOSIGPIPE, 1)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&actions, fromChild[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        let argv: [UnsafeMutablePointer<CChar>?] = [executable, "--window-feed", String(getpid())].map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        var child: pid_t = 0
        let result = posix_spawn(&child, executable, &actions, &attributes, argv, environ)
        close(toChild[0]); close(fromChild[1])
        guard result == 0 else {
            close(toChild[1]); close(fromChild[0])
            lock.withLock { lastError = "窗口列表子进程启动失败（\(result)）。" }
            return
        }
        let output = fromChild[0]
        let reader = DispatchSource.makeReadSource(fileDescriptor: output, queue: queue)
        let buffer = Buffer()
        reader.setEventHandler { [weak self, weak reader] in
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = read(output, &chunk, chunk.count)
            guard count > 0 else { reader?.cancel(); return }
            buffer.data.append(contentsOf: chunk[0..<count])
            while let end = buffer.data.firstIndex(of: 10) {
                let line = String(decoding: buffer.data[buffer.data.startIndex..<end], as: UTF8.self)
                buffer.data.removeSubrange(buffer.data.startIndex...end)
                if line.hasPrefix("R") { self?.answer(line) }
            }
        }
        reader.setCancelHandler { close(output) }
        let watch = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        watch.setEventHandler { [weak self] in
            waitpid(child, nil, WNOHANG)
            self?.childExited(child)
        }
        lock.withLock {
            pid = child; input = toChild[1]; lastError = nil
            self.reader = reader; exitWatch = watch
        }
        reader.resume()
        watch.resume()
    }

    private func answer(_ line: String) {
        let space = line.firstIndex(of: " ") ?? line.endIndex
        guard let id = Int(line[line.index(after: line.startIndex)..<space]) else { return }
        let text = String(line[space...].dropFirst())
        guard let waiter = lock.withLock({ pending.removeValue(forKey: id) }) else { return }
        waiter.reply.text = text
        waiter.semaphore.signal()
    }

    /// 子进程意外退出：最多重启 3 次，期间现要的走本进程。
    private func childExited(_ child: pid_t) {
        let relaunch: Bool = lock.withLock {
            guard pid == child else { return false }
            cleanUpLocked()
            lastError = "窗口列表子进程已退出。"
            guard !stopped, restarts < 3 else { return false }
            restarts += 1
            return true
        }
        guard relaunch else { return }
        queue.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.lock.withLock({ !self.stopped && self.pid == 0 }) else { return }
            self.launch()
        }
    }

    private func cleanUpLocked() {
        pid = 0
        if input >= 0 { close(input); input = -1 }
        reader?.cancel(); reader = nil
        exitWatch?.cancel(); exitWatch = nil
        for (_, waiter) in pending { waiter.semaphore.signal() }
        pending.removeAll()
    }
}
