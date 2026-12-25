import AppKit

/// 右键菜单里要靠系统接口完成的三件事，用的都是原生 Dock 自己用的函数：
/// 判断应用有没有响应、读写“登录时打开”、显示某个应用的所有窗口。接口缺失时对应的菜单项不出现。
@MainActor
enum AppDockCommands {
    // MARK: 没有响应

    private typealias Connection = @convention(c) () -> Int32
    private typealias Unresponsive = @convention(c) (Int32, UnsafeMutableRawPointer) -> Bool
    private typealias ProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus
    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW | RTLD_LOCAL)
    private static let services = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW | RTLD_LOCAL)
    private static let unresponsiveCheck: ((pid_t) -> Bool)? = {
        guard let skyLight, let services, let c = dlsym(skyLight, "SLSMainConnectionID"),
              let u = dlsym(skyLight, "SLSEventIsAppUnresponsive"), let p = dlsym(services, "GetProcessForPID") else { return nil }
        let connection = unsafeBitCast(c, to: Connection.self)()
        let check = unsafeBitCast(u, to: Unresponsive.self), process = unsafeBitCast(p, to: ProcessForPID.self)
        return { pid in
            var serial: (UInt32, UInt32) = (0, 0)
            return withUnsafeMutableBytes(of: &serial) { buffer in
                process(pid, buffer.baseAddress!) == noErr && check(connection, buffer.baseAddress!)
            }
        }
    }()

    static func isUnresponsive(_ app: NSRunningApplication) -> Bool { unresponsiveCheck?(app.processIdentifier) == true }

    // MARK: 显示所有窗口

    private typealias SendNotification = @convention(c) (CFString, Int32) -> Void
    private static let sendDockNotification: SendNotification? = services.flatMap { dlsym($0, "CoreDockSendNotification") }
        .map { unsafeBitCast($0, to: SendNotification.self) }
    static var canShowAllWindows: Bool { sendDockNotification != nil }

    /// 系统只能对最前面的应用这样做：先把它切到前台，确认到了再请系统展开，最多等 1 秒。
    static func showAllWindows(of app: NSRunningApplication) {
        guard let send = sendDockNotification else { return }
        if app.isHidden { app.unhide() }
        app.activate(from: .current, options: [])
        Task { @MainActor in
            for _ in 0..<50 where NSWorkspace.shared.frontmostApplication != app { try? await Task.sleep(for: .milliseconds(20)) }
            guard NSWorkspace.shared.frontmostApplication == app else { return }
            send("com.apple.expose.front.awake" as CFString, 0)
        }
    }
}

/// 其他 App 的“登录时打开”，与系统设置“登录项”是同一份列表。读一次约几毫秒，放在后台；菜单先用上次读到的结果。
@MainActor
enum AppLoginItems {
    /// 系统列表的函数按名字取：公开头文件里已标为过时，但原生 Dock 仍在用。
    private struct API: @unchecked Sendable {
        typealias Create = @convention(c) (CFAllocator?, CFString, CFTypeRef?) -> Unmanaged<CFTypeRef>?
        typealias Snapshot = @convention(c) (CFTypeRef, UnsafeMutablePointer<UInt32>) -> Unmanaged<CFArray>?
        typealias Resolve = @convention(c) (CFTypeRef, UInt32, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        typealias Insert = @convention(c) (CFTypeRef, UnsafeRawPointer?, CFString?, UnsafeRawPointer?, CFURL, CFDictionary?, CFArray?) -> Unmanaged<CFTypeRef>?
        typealias Remove = @convention(c) (CFTypeRef, CFTypeRef) -> OSStatus
        let create: Create, snapshot: Snapshot, resolve: Resolve, insert: Insert, remove: Remove
        let kind: CFString
        /// “排在最后”是系统用数值 2 表示的占位，不是对象，不能当对象持有。
        let last: UnsafeRawPointer?

        static let shared: API? = {
            let path = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/LaunchServices"
            guard let handle = dlopen(path, RTLD_NOW | RTLD_LOCAL),
                  let create = dlsym(handle, "LSSharedFileListCreate"), let snapshot = dlsym(handle, "LSSharedFileListCopySnapshot"),
                  let resolve = dlsym(handle, "LSSharedFileListItemCopyResolvedURL"), let insert = dlsym(handle, "LSSharedFileListInsertItemURL"),
                  let remove = dlsym(handle, "LSSharedFileListItemRemove"), let kind = dlsym(handle, "kLSSharedFileListSessionLoginItems"),
                  let last = dlsym(handle, "kLSSharedFileListItemLast") else { return nil }
            return API(create: unsafeBitCast(create, to: Create.self), snapshot: unsafeBitCast(snapshot, to: Snapshot.self),
                       resolve: unsafeBitCast(resolve, to: Resolve.self), insert: unsafeBitCast(insert, to: Insert.self),
                       remove: unsafeBitCast(remove, to: Remove.self),
                       kind: kind.assumingMemoryBound(to: CFString.self).pointee, last: last.assumingMemoryBound(to: UnsafeRawPointer?.self).pointee)
        }()

        /// 列表里的每一项与它指向的位置；解析时不弹窗、不挂载磁盘。
        func entries() -> (list: CFTypeRef, items: [(item: CFTypeRef, path: String)])? {
            guard let list = create(nil, kind, nil)?.takeRetainedValue() else { return nil }
            var seed: UInt32 = 0
            guard let items = snapshot(list, &seed)?.takeRetainedValue() as? [CFTypeRef] else { return (list, []) }
            return (list, items.compactMap { item in
                guard let url = resolve(item, 3, nil)?.takeRetainedValue() as URL? else { return nil }
                return (item, url.resolvingSymlinksInPath().standardizedFileURL.path)
            })
        }
    }

    private static let queue = DispatchQueue(label: "io.daliang.dockfolders.login-items", qos: .userInitiated)
    private static var known: Set<String>?
    static var isSupported: Bool { API.shared != nil }

    private static func key(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
    static func contains(_ url: URL) -> Bool { known?.contains(key(url)) == true }

    /// 后台重读一次；与菜单已显示的不同时才回调。
    static func refresh(_ changed: (@MainActor () -> Void)? = nil) {
        queue.async {
            let paths = API.shared?.entries().map { Set($0.items.map(\.path)) }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let paths, paths != known else { return }
                known = paths; changed?()
            } }
        }
    }

    /// 改完重读核对；没生效就如实回报，由调用方提示。
    static func set(_ enabled: Bool, for url: URL, completion: @escaping @MainActor (Bool) -> Void) {
        let path = key(url)
        queue.async {
            if let api = API.shared, let current = api.entries() {
                let matches = current.items.filter { $0.path == path }
                if enabled, matches.isEmpty { _ = api.insert(current.list, api.last, nil, nil, url as CFURL, nil, nil)?.takeRetainedValue() }
                if !enabled { for match in matches { _ = api.remove(current.list, match.item) } }
            }
            let paths = API.shared?.entries().map { Set($0.items.map(\.path)) }
            DispatchQueue.main.async { MainActor.assumeIsolated {
                if let paths { known = paths }
                completion(paths?.contains(path) == enabled)
            } }
        }
    }
}
