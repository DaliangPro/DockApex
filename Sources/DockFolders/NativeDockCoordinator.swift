import AppKit
import CoreFoundation
import Darwin
import Foundation

enum NativeDockError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

/// nil 表示原来没有这个偏好项，恢复时必须删除键，不能擅自补默认值。
struct NativeDockPreferenceValue: Codable, Equatable, Sendable {
    let data: Data?

    /// 数组和字典的二进制编码可能因键顺序不同而不同；按解码后的属性列表内容比较。
    static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.data == rhs.data { return true }
        guard let left = try? lhs.decoded(), let right = try? rhs.decoded() else { return false }
        // Dock 载入固定项后会补写 GUID 等内部字段；固定项只按类型与应用身份比较。
        if let a = left as? [[String: Any]], let b = right as? [[String: Any]] { return tileIdentity(a) == tileIdentity(b) }
        return (left as AnyObject).isEqual(right)
    }

    private static func tileIdentity(_ tiles: [[String: Any]]) -> [String] { tiles.map(tileKey) }

    static func tileKey(_ tile: [String: Any]) -> String {
        let data = tile["tile-data"] as? [String: Any]
        let url = (data?["file-data"] as? [String: Any])?["_CFURLString"] as? String
        return [tile["tile-type"] as? String ?? "", data?["bundle-identifier"] as? String ?? "", url ?? ""].joined(separator: "|")
    }

    static func encoding(_ value: Any?) throws -> Self {
        guard let value else { return Self(data: nil) }
        return Self(data: try PropertyListSerialization.data(fromPropertyList: ["value": value], format: .binary, options: 0))
    }

    func decoded() throws -> Any? {
        guard let data else { return nil }
        guard let wrapper = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let value = wrapper["value"] else {
            throw NativeDockError.message("Dock 偏好备份格式不正确。")
        }
        return value
    }
}

struct NativeDockPreferenceChange: Codable, Equatable, Sendable {
    let key: String
    let original: NativeDockPreferenceValue
    let applied: NativeDockPreferenceValue
}

struct NativeDockRecoverySession: Codable, Sendable {
    enum Phase: String, Codable, Sendable { case prepared, active, restoring, inactive }
    let version: Int
    let id: UUID
    let mainPID: Int32
    let mainIdentity: String
    let userID: UInt32
    let createdAt: Date
    let changes: [NativeDockPreferenceChange]
    var phase: Phase
    var attemptedKeys: [String]
    var restoredKeys: [String]
    var preservedKeys: [String]
    var finishedAt: Date?

    func replacing(changes: [NativeDockPreferenceChange]) -> Self {
        Self(version: version, id: id, mainPID: mainPID, mainIdentity: mainIdentity, userID: userID, createdAt: createdAt,
             changes: changes, phase: phase, attemptedKeys: attemptedKeys, restoredKeys: restoredKeys,
             preservedKeys: preservedKeys, finishedAt: finishedAt)
    }
}

/// 主应用和一次性恢复子进程共用同一恢复逻辑；不会安装 LaunchAgent 或后台服务。
enum NativeDockRecovery {
    static let domain = "com.apple.dock"
    static let legacyKeys = Set(["autohide", "autohide-delay"])
    /// 旧版 v2 恢复记录使用的字段，仅用于校验和恢复已有备份。
    static let animationKeys = Set(["mineffect", "genie-speed"])
    /// 旧版 v3 恢复记录使用的字段，仅用于校验和恢复已有备份。
    static let legacyVisibleDockKeys = Set(["autohide", "persistent-apps", "persistent-others", "show-recents", "magnification", "tilesize", "orientation"])
    /// 经典模式（会话 v4–v6）下由本应用运行中反复调整的键：隐藏系统 Dock 的图标尺寸，用来让最小化终点对准应用栏。
    /// 进入时不写；第一次调整前登记为已尝试。恢复时只要与原值不同就写回原值，不按“是否仍等于写入值”判断。
    static let managedKeys = Set(["tilesize"])
    /// 会话 v5 在自制应用栏运行期间将最小化效果切为无穿底长尾巴的 scale，退出或崩溃时条件恢复用户原值。
    static let classicEffectKeys = Set(["mineffect"])
    /// 会话 v6 在隐藏系统 Dock 期间将 autohide-time-modifier 置为 0，消除调度中心退场唤醒或改尺寸收起时 0.25s 的滑出窗口；退出或崩溃时删除或恢复原值。
    static let missionControlHideKeys = Set(["autohide-time-modifier"])
    static let v6EffectKeys = classicEffectKeys.union(missionControlHideKeys)
    static let allowedKeys = legacyKeys.union(animationKeys).union(legacyVisibleDockKeys).union(missionControlHideKeys)

    static func isManaged(_ key: String, in session: NativeDockRecoverySession) -> Bool {
        (4...6).contains(session.version) && managedKeys.contains(key)
    }

    struct Location: Sendable {
        let directory: URL
        var state: URL { directory.appendingPathComponent("current-session.plist") }
        var lock: URL { directory.appendingPathComponent("session.lock") }
        var backups: URL { directory.appendingPathComponent("Backups", isDirectory: true) }
        func backup(_ id: UUID) -> URL { backups.appendingPathComponent("\(id.uuidString).plist") }

        init(dataDirectory: URL) {
            directory = dataDirectory.appendingPathComponent("NativeDockRecovery", isDirectory: true)
        }

        init(backup: URL) throws {
            guard backup.isFileURL, backup.deletingLastPathComponent().lastPathComponent == "Backups",
                  backup.pathExtension == "plist" else {
                throw NativeDockError.message("恢复备份路径不正确。")
            }
            directory = backup.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL
        }
    }

    static func processIdentity(_ pid: Int32) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid() else { return nil }
        return "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
    }

    static func ownerIsAlive(_ session: NativeDockRecoverySession) -> Bool {
        session.userID == getuid() && processIdentity(session.mainPID) == session.mainIdentity
    }

    static func withLock<T>(at location: Location, _ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: location.backups, withIntermediateDirectories: true)
        let descriptor = open(location.lock.path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NativeDockError.message("无法建立 Dock 恢复锁。") }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else { throw NativeDockError.message("无法锁定 Dock 恢复会话。") }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try body()
    }

    /// 每次会话一份恢复备份，只留最近 10 份；当前会话的必定保留。必须持有会话锁，且旧的未完成会话已恢复。
    static func pruneBackups(at location: Location, keeping current: UUID, limit: Int = 10) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: location.backups, includingPropertiesForKeys: keys) else { return }
        let dated = files.filter { $0.pathExtension == "plist" && $0.lastPathComponent != "\(current.uuidString).plist" }
            .map { ($0, (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (file, _) in dated.dropFirst(limit - 1) { try? FileManager.default.removeItem(at: file) }
    }

    static func load(_ url: URL) throws -> NativeDockRecoverySession {
        let value = try PropertyListDecoder().decode(NativeDockRecoverySession.self, from: Data(contentsOf: url))
        let keys = Set(value.changes.map(\.key))
        let validVersion = (value.version == 1 && keys == legacyKeys) || (value.version == 2 && keys == legacyKeys.union(animationKeys))
            || (value.version == 3 && keys == legacyVisibleDockKeys) || (value.version == 4 && keys == legacyKeys.union(managedKeys))
            || (value.version == 5 && keys == legacyKeys.union(managedKeys).union(classicEffectKeys))
            || (value.version == 6 && keys == legacyKeys.union(managedKeys).union(v6EffectKeys))
        guard validVersion, value.userID == getuid(), value.changes.count == keys.count,
              Set(value.attemptedKeys).isSubset(of: keys), Set(value.restoredKeys).isSubset(of: keys),
              Set(value.preservedKeys).isSubset(of: keys) else {
            throw NativeDockError.message("Dock 恢复会话校验失败，未修改系统设置。")
        }
        return value
    }

    /// 恢复要用的会话。`isRebuilt`：当前记录读不出来，由备份补上，写过哪些键要按系统现在的值判断。
    struct Current {
        var session: NativeDockRecoverySession
        var isRebuilt = false
    }

    /// 断电或崩溃后，两份记录可能差一步，或有一份读不出来，按还能用的那份继续。必须持有会话锁。
    static func loadCurrent(at location: Location) throws -> Current {
        let session: NativeDockRecoverySession
        do { session = try load(location.state) } catch {
            // 每次会话都先写备份再写当前记录，最新的备份就是这次会话的。
            let files = (try? FileManager.default.contentsOfDirectory(at: location.backups, includingPropertiesForKeys: nil)) ?? []
            guard let newest = files.filter({ $0.pathExtension == "plist" }).compactMap({ try? load($0) })
                .max(by: { $0.createdAt < $1.createdAt }) else { throw error }
            return Current(session: newest, isRebuilt: true)
        }
        // 当前记录本身是完整的，备份读不出来不影响恢复。
        guard session.phase != .inactive, let baseline = try? load(location.backup(session.id)) else { return Current(session: session) }
        return Current(session: try reconciled(session, with: baseline))
    }

    /// 两份记录只差受管键的原值时，用备份里的：改原值先写备份，它就是用户最后选的。其他不一致不是本应用写得出来的，仍拒绝恢复。
    static func reconciled(_ session: NativeDockRecoverySession, with baseline: NativeDockRecoverySession) throws -> NativeDockRecoverySession {
        let matches = baseline.id == session.id && baseline.version == session.version
            && baseline.mainPID == session.mainPID && baseline.mainIdentity == session.mainIdentity
            && baseline.changes.count == session.changes.count
            && zip(baseline.changes, session.changes).allSatisfy {
                $0 == $1 || ($0.key == $1.key && $0.applied == $1.applied && isManaged($0.key, in: session))
            }
        guard matches else { throw NativeDockError.message("Dock 恢复备份与当前会话不一致。") }
        return session.replacing(changes: baseline.changes)
    }

    /// 当前记录丢失时，推断这次会话写过哪些键。弹出延迟是本应用设的值，它已经不在就说明早已恢复过，什么都不动，
    /// 免得把用户后来自己开的自动隐藏关掉。
    static func inferredAttempts(_ session: NativeDockRecoverySession, current: [String: NativeDockPreferenceValue]) -> [String] {
        let changed = session.changes.filter { $0.original != $0.applied }
        if let delay = changed.first(where: { $0.key == "autohide-delay" }), current[delay.key] != delay.applied { return [] }
        let written = changed.filter { current[$0.key] == $0.applied }.map(\.key)
        guard !written.isEmpty else { return [] }
        return written + session.changes.map(\.key).filter { isManaged($0, in: session) && !written.contains($0) }
    }

    /// 运行中换掉会话里某个键的记录，备份和当前记录一起改。备份只换这一项，其余保持进入时的样子。必须持有会话锁。
    static func replaceChange(_ key: String, in session: NativeDockRecoverySession, at location: Location,
                              _ transform: (NativeDockPreferenceChange) -> NativeDockPreferenceChange) throws {
        let baseline = try load(location.backup(session.id))
        guard baseline.id == session.id, baseline.changes == session.changes,
              session.changes.contains(where: { $0.key == key }) else {
            throw NativeDockError.message("Dock 恢复备份与当前会话不一致，未改 \(key)。")
        }
        func replacing(_ value: NativeDockRecoverySession) -> NativeDockRecoverySession {
            value.replacing(changes: value.changes.map { $0.key == key ? transform($0) : $0 })
        }
        // 先改备份：两次写之间断电或崩溃时，恢复以备份里的新值为准（见 reconciled）。
        try save(replacing(baseline), at: location.backup(session.id))
        try save(replacing(session), at: location.state)
    }

    static func save(_ session: NativeDockRecoverySession, at url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(session)
        // 先写临时文件再换名，两步都落盘后才返回：之后改的系统 Dock 设置不会比这份记录先存下来，断电也不会留下半截文件。
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).tmp")
        try withDescriptor(temporary, O_WRONLY | O_CREAT | O_TRUNC) { descriptor in
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: data)
            try settleOnDisk(descriptor)
        }
        guard rename(temporary.path, url.path) == 0 else { throw NativeDockError.message("无法保存 Dock 恢复记录。") }
        try withDescriptor(directory, O_RDONLY, settleOnDisk)
    }

    private static func withDescriptor(_ url: URL, _ flags: Int32, _ body: (Int32) throws -> Void) throws {
        let descriptor = open(url.path, flags | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NativeDockError.message("无法写入 Dock 恢复记录。") }
        defer { close(descriptor) }
        try body(descriptor)
    }

    /// 只保证先后次序，约 1 毫秒；磁盘格式不支持时改用普通同步。
    private static func settleOnDisk(_ descriptor: Int32) throws {
        guard fcntl(descriptor, F_BARRIERFSYNC) == 0 || fsync(descriptor) == 0 else {
            throw NativeDockError.message("Dock 恢复记录尚未存到磁盘。")
        }
    }

    static func synchronize() throws {
        guard CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw NativeDockError.message("无法同步系统 Dock 偏好。")
        }
    }

    static func read(_ key: String) throws -> NativeDockPreferenceValue {
        guard allowedKeys.contains(key) else { throw NativeDockError.message("拒绝读取不属于本次恢复范围的偏好。") }
        return try .encoding(independentPreferences()[key])
    }

    /// 读取真实偏好服务的独立导出，避免把本进程刚写入的缓存误报为生效。
    static func independentPreferences() throws -> [String: Any] {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["export", domain, "-"]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            try? output.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
        }
        try process.run()
        try? output.fileHandleForWriting.close()
        let descriptor = output.fileHandleForReading.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw NativeDockError.message("无法建立独立 Dock 偏好读取通道。")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while ProcessInfo.processInfo.systemUptime < deadline {
            var event = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let ready = poll(&event, 1, 10)
            if ready < 0, errno != EINTR { throw NativeDockError.message("独立 Dock 偏好通道中断。") }
            if ready > 0 {
                while ProcessInfo.processInfo.systemUptime < deadline {
                    let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
                    if count > 0 {
                        data.append(contentsOf: buffer.prefix(count))
                        guard data.count <= 8 * 1024 * 1024 else { throw NativeDockError.message("Dock 偏好导出超出读取范围。") }
                    } else if count == 0 || errno == EAGAIN || errno == EWOULDBLOCK { break }
                    else if errno != EINTR { throw NativeDockError.message("独立 Dock 偏好读取失败。") }
                }
            }
            if !process.isRunning {
                guard process.terminationStatus == 0,
                      let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw NativeDockError.message("无法独立核对 Dock 偏好。")
                }
                return values
            }
        }
        throw NativeDockError.message("独立 Dock 偏好读取超时，已停止更改。")
    }

    static func write(_ value: NativeDockPreferenceValue, key: String) throws {
        guard allowedKeys.contains(key) else { throw NativeDockError.message("拒绝写入不属于本次恢复范围的偏好。") }
        CFPreferencesSetValue(key as CFString, try value.decoded() as CFPropertyList?, domain as CFString,
                              kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    static func effectiveValue(_ key: String) throws -> NativeDockPreferenceValue {
        // 本进程写入后 CFPreferences 缓存可能还是旧值；先同步，再读，避免把成功写入误判为失败。
        CFPreferencesAppSynchronize(domain as CFString)
        return try .encoding(CFPreferencesCopyAppValue(key as CFString, domain as CFString))
    }

    /// 当前值仍等于本工具写入值才恢复；后来更改过的字段保留当前值。本应用持续调整的键只要改过就写回原值。
    static func restoreCandidates(_ session: NativeDockRecoverySession,
                                  current: [String: NativeDockPreferenceValue]) -> [NativeDockPreferenceChange] {
        session.changes.filter { change in
            session.attemptedKeys.contains(change.key) && restoreTarget(change, current: current[change.key], in: session) != nil
        }
    }

    /// 恢复时要写的值；nil 表示保留当前值。旧版 v3 会话的固定项若被别的程序改过（例如安装程序往 Dock 里加了自己），
    /// 原先整份保留，用户原来的固定项就回不来、只剩小间隔加新图标；现在写回原有固定项，再把新加的补在后面。
    static func restoreTarget(_ change: NativeDockPreferenceChange, current: NativeDockPreferenceValue?,
                              in session: NativeDockRecoverySession) -> NativeDockPreferenceValue? {
        if isManaged(change.key, in: session) { return current != change.original ? change.original : nil }
        guard change.original != change.applied else { return nil }
        if current == change.applied { return change.original }
        guard session.version == 3, ["persistent-apps", "persistent-others"].contains(change.key),
              let current, current != change.original else { return nil }
        return mergedTiles(original: change.original, current: current)
    }

    static func mergedTiles(original: NativeDockPreferenceValue, current: NativeDockPreferenceValue) -> NativeDockPreferenceValue? {
        guard let base = (try? original.decoded()) as? [[String: Any]] ?? (original.data == nil ? [] : nil),
              let now = (try? current.decoded()) as? [[String: Any]] else { return nil }
        let known = Set(base.map(NativeDockPreferenceValue.tileKey))
        let added = now.filter { $0["tile-type"] as? String != "small-spacer-tile" && !known.contains(NativeDockPreferenceValue.tileKey($0)) }
        return try? .encoding(base + added)
    }

    /// 恢复时对系统 Dock 的读写和重载；离线检查换成假的，不碰真实设置。
    struct DockAccess {
        var synchronize: () throws -> Void = NativeDockRecovery.synchronize
        var read: (String) throws -> NativeDockPreferenceValue = NativeDockRecovery.read
        var write: (NativeDockPreferenceValue, String) throws -> Void = { try NativeDockRecovery.write($0, key: $1) }
        var reload: ([String: NativeDockPreferenceValue]) throws -> Void = { try NativeDockRecovery.restartCurrentUserDock(expecting: $0) }
    }

    /// 必须持有会话锁。UUID 不匹配时只返回，旧恢复子进程不能覆盖新会话。
    @discardableResult
    static func restoreLocked(at location: Location, expectedID: UUID, dock: DockAccess = DockAccess()) throws -> Bool {
        guard FileManager.default.fileExists(atPath: location.state.path) else { return false }
        let loaded = try loadCurrent(at: location)
        var session = loaded.session
        guard session.id == expectedID, session.phase != .inactive else { return false }
        try dock.synchronize()
        var current: [String: NativeDockPreferenceValue] = [:]
        for change in session.changes { current[change.key] = try dock.read(change.key) }
        if loaded.isRebuilt { session.attemptedKeys = inferredAttempts(session, current: current) }
        let candidates = restoreCandidates(session, current: current)
        session.phase = .restoring
        try save(session, at: location.state)
        var written: [String: NativeDockPreferenceValue] = [:]
        for change in candidates {
            // 再读一次，缩小与用户手动修改同时发生时的竞争窗口。
            let now = try dock.read(change.key)
            guard let target = restoreTarget(change, current: now, in: session) else { continue }
            try dock.write(target, change.key)
            try dock.synchronize()
            guard try dock.read(change.key) == target else {
                throw NativeDockError.message("\(change.key) 恢复后的值核对失败；备份仍然保留。")
            }
            written[change.key] = target
            if !session.restoredKeys.contains(change.key) { session.restoredKeys.append(change.key) }
            try save(session, at: location.state)
        }
        session.preservedKeys = session.attemptedKeys.filter { key in
            !session.restoredKeys.contains(key) && session.changes.first(where: { $0.key == key })?.original != current[key]
        }
        // 即使上次恢复在写值后崩溃，也需要重新加载 Dock 使已恢复的偏好生效。
        if !session.attemptedKeys.isEmpty { try dock.reload(written) }
        session.phase = .inactive
        session.finishedAt = Date()
        try save(session, at: location.state)
        return true
    }

    /// `expecting`：这次刚写入的值。新 Dock 起来后按它核对，不按杀 Dock 前重读的偏好（那时运行中的 Dock 可能已改写）。
    static func restartCurrentUserDock(expecting written: [String: NativeDockPreferenceValue] = [:]) throws {
        let intended = try independentPreferences()
        let oldPIDs = Set(NSRunningApplication.runningApplications(withBundleIdentifier: domain).compactMap { app -> Int32? in
            guard DockStopGuardIdentity.captureDock(app.processIdentifier) != nil else { return nil }
            return app.processIdentifier
        })
        guard !oldPIDs.isEmpty else { throw NativeDockError.message("未找到可核验的本用户系统 Dock。") }
        // 正常退出的 Dock 会把内存中的固定项写回偏好，覆盖刚写入的值；强制重载让新进程只读取偏好。
        for pid in oldPIDs {
            if kill(pid, SIGKILL) != 0 && errno != ESRCH {
                throw NativeDockError.message("无法重新加载当前用户的系统 Dock。")
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 4
        var stable = 0
        var mismatched: [String] = []
        while ProcessInfo.processInfo.systemUptime < deadline {
            let size = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
            var pids = [pid_t](repeating: 0, count: max(0, Int(size)) / MemoryLayout<pid_t>.size + 32)
            let bytes = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count)) }
            let newDock = pids.prefix(max(0, Int(bytes)) / MemoryLayout<pid_t>.size).contains {
                !oldPIDs.contains($0) && DockStopGuardIdentity.captureDock($0) != nil
            }
            // 新 Dock 刚起来、系统忙时独立读取可能超时：只算这一轮没稳定，不整体失败。整体失败会让恢复子进程
            // 0.5 秒后重试，再杀一次刚起来的 Dock。
            guard let actual = try? independentPreferences() else {
                stable = 0; Thread.sleep(forTimeInterval: 0.12); continue
            }
            mismatched = try allowedKeys.filter { key in
                try NativeDockPreferenceValue.encoding(actual[key]) != (written[key] ?? NativeDockPreferenceValue.encoding(intended[key]))
            }.sorted()
            stable = newDock && mismatched.isEmpty ? stable + 1 : 0
            if stable >= 3 { return }
            Thread.sleep(forTimeInterval: 0.12)
        }
        throw NativeDockError.message("新系统 Dock 未稳定采用预期设置（\(mismatched.isEmpty ? "未检测到新进程" : mismatched.joined(separator: "、"))），恢复记录仍保留。")
    }

    static func validateWatcherSession(at location: Location, backupURL: URL,
                                       id: UUID, pid: Int32, identity: String) throws -> Bool {
        guard location.backup(id).standardizedFileURL == backupURL.standardizedFileURL,
              FileManager.default.fileExists(atPath: location.state.path) else { return false }
        let current = try loadCurrent(at: location).session
        return current.id == id && current.mainPID == pid && current.mainIdentity == identity && current.phase != .inactive
    }

    /// 恢复子进程的重试节奏：每 0.5 秒看一次；连续失败 10 次后逐次加倍，最长 60 秒。同样的错误只记一次日志。
    struct Retry {
        private(set) var failures = 0
        private var lastMessage: String?
        var delay: TimeInterval { failures <= 10 ? 0.5 : min(60, 0.5 * pow(2, Double(failures - 10))) }

        mutating func succeeded() { failures = 0; lastMessage = nil }
        /// 返回这次的错误要不要写进日志。
        mutating func failed(_ message: String) -> Bool {
            failures += 1
            defer { lastMessage = message }
            return message != lastMessage
        }
    }

    /// 纯内存 fixture：不读写 Dock 偏好、不终止任何进程。
    static func selfTest() throws -> String {
        let absent = NativeDockPreferenceValue(data: nil)
        let off = try NativeDockPreferenceValue.encoding(false)
        let on = try NativeDockPreferenceValue.encoding(true)
        let short = try NativeDockPreferenceValue.encoding(0.5)
        let long = try NativeDockPreferenceValue.encoding(3600.0)
        let custom = try NativeDockPreferenceValue.encoding(9.0)
        let changes = [NativeDockPreferenceChange(key: "autohide", original: off, applied: on),
                       NativeDockPreferenceChange(key: "autohide-delay", original: absent, applied: long)]
        var session = NativeDockRecoverySession(version: 1, id: UUID(), mainPID: getpid(),
                                               mainIdentity: processIdentity(getpid()) ?? "test", userID: getuid(),
                                               createdAt: Date(), changes: changes, phase: .active,
                                               attemptedKeys: ["autohide", "autohide-delay"], restoredKeys: [], preservedKeys: [])
        func check(_ condition: Bool, _ description: String) throws {
            if !condition { throw NativeDockError.message("恢复 fixture 失败：\(description)") }
        }
        let both = restoreCandidates(session, current: ["autohide": on, "autohide-delay": long])
        try check(both.count == 2, "未变更字段均恢复")
        try check(both.first(where: { $0.key == "autohide-delay" })?.original.data == nil, "原来不存在的键应删除")
        try check(restoreCandidates(session, current: ["autohide": off, "autohide-delay": custom]).isEmpty, "用户后来改动均保留")
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": custom]).map(\.key) == ["autohide"], "逐字段恢复")
        session.attemptedKeys = ["autohide"]
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": long]).map(\.key) == ["autohide"], "未写入字段不恢复")
        session.attemptedKeys = []
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": long]).isEmpty, "准备阶段崩溃不写偏好")
        try check(try NativeDockPreferenceValue.encoding(short.decoded()) == short, "数值备份往返")
        try check(try NativeDockPreferenceValue.encoding(absent.decoded()) == absent, "不存在值备份往返")
        try check(ownerIsAlive(session), "主进程开始时间身份核对")
        let genie = try NativeDockPreferenceValue.encoding("genie")
        let scale = try NativeDockPreferenceValue.encoding("scale")
        let instant = try NativeDockPreferenceValue.encoding(0.001)
        session = NativeDockRecoverySession(version: 2, id: UUID(), mainPID: getpid(),
            mainIdentity: processIdentity(getpid()) ?? "test", userID: getuid(), createdAt: Date(),
            changes: changes + [NativeDockPreferenceChange(key: "mineffect", original: scale, applied: genie),
                                NativeDockPreferenceChange(key: "genie-speed", original: absent, applied: instant)],
            phase: .active, attemptedKeys: ["autohide", "autohide-delay", "mineffect", "genie-speed"],
            restoredKeys: [], preservedKeys: [])
        let allFour = restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "mineffect": genie, "genie-speed": instant])
        try check(allFour.count == 4, "四字段会话均恢复")
        try check(allFour.first(where: { $0.key == "genie-speed" })?.original.data == nil, "动画速度原缺失时删除")
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "mineffect": scale, "genie-speed": custom]).count == 2, "保留用户后来改动的动画偏好")
        try check(try NativeDockPreferenceValue.encoding(scale.decoded()) == scale, "字符串动画偏好往返")
        let data = try PropertyListEncoder().encode(session)
        let roundtrip = try PropertyListDecoder().decode(NativeDockRecoverySession.self, from: data)
        try check(roundtrip.version == 2 && roundtrip.changes == session.changes, "新版会话编码往返")
        try check(legacyKeys.isSubset(of: allowedKeys) && animationKeys.isDisjoint(with: legacyKeys), "旧版恢复键范围兼容")
        let spacer = try NativeDockPreferenceValue.encoding([["tile-type": "small-spacer-tile", "tile-data": [String: Any]()]])
        let spacerWithGUID = try NativeDockPreferenceValue.encoding([["GUID": 42, "tile-type": "small-spacer-tile", "tile-data": ["file-label": ""]]])
        let appTile = try NativeDockPreferenceValue.encoding([["tile-type": "file-tile", "tile-data": ["bundle-identifier": "com.apple.mail"]]])
        try check(spacer == spacerWithGUID, "Dock 补写 GUID 后固定项仍视为相同")
        try check(spacer != appTile, "不同固定项不能视为相同")
        let size37 = try NativeDockPreferenceValue.encoding(37.0), size31 = try NativeDockPreferenceValue.encoding(31.2)
        session = NativeDockRecoverySession(version: 4, id: UUID(), mainPID: getpid(),
            mainIdentity: processIdentity(getpid()) ?? "test", userID: getuid(), createdAt: Date(),
            changes: changes + [NativeDockPreferenceChange(key: "tilesize", original: size37, applied: size37)],
            phase: .active, attemptedKeys: ["autohide", "autohide-delay"], restoredKeys: [], preservedKeys: [])
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "tilesize": size31]).count == 2, "未登记调整的图标尺寸不恢复")
        session.attemptedKeys.append("tilesize")
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "tilesize": size31]).map(\.key).contains("tilesize"), "运行中调整过的图标尺寸写回原值")
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "tilesize": size37]).count == 2, "图标尺寸已是原值时不重复写")
        let mail = ["tile-type": "file-tile", "tile-data": ["bundle-identifier": "com.apple.mail"]] as [String: Any]
        let safari = ["tile-type": "file-tile", "tile-data": ["bundle-identifier": "com.apple.Safari"]] as [String: Any]
        let installer = ["tile-type": "file-tile", "tile-data": ["bundle-identifier": "us.zoom.xos"]] as [String: Any]
        let spacerTile = ["tile-type": "small-spacer-tile", "tile-data": [String: Any]()] as [String: Any]
        let pinned = try NativeDockPreferenceValue.encoding([mail, safari])
        let tiles = NativeDockPreferenceChange(key: "persistent-apps", original: pinned, applied: spacer)
        session = NativeDockRecoverySession(version: 3, id: UUID(), mainPID: getpid(),
            mainIdentity: processIdentity(getpid()) ?? "test", userID: getuid(), createdAt: Date(),
            changes: [tiles], phase: .active, attemptedKeys: ["persistent-apps"], restoredKeys: [], preservedKeys: [])
        try check(restoreTarget(tiles, current: spacer, in: session) == pinned, "旧版 v3 会话固定项未被改动时写回原值")
        try check(restoreTarget(tiles, current: try .encoding([spacerTile, installer]), in: session) == (try .encoding([mail, safari, installer])),
                  "安装程序加进 Dock 的图标补在原有固定项后面")
        try check(restoreTarget(tiles, current: pinned, in: session) == nil, "已是原值时不重复写")
        session = NativeDockRecoverySession(version: 5, id: UUID(), mainPID: getpid(),
            mainIdentity: processIdentity(getpid()) ?? "test", userID: getuid(), createdAt: Date(),
            changes: changes + [NativeDockPreferenceChange(key: "mineffect", original: genie, applied: scale),
                                NativeDockPreferenceChange(key: "tilesize", original: size37, applied: size37)],
            phase: .active, attemptedKeys: ["autohide", "autohide-delay", "mineffect", "tilesize"], restoredKeys: [], preservedKeys: [])
        try check(restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "mineffect": scale, "tilesize": size31]).count == 4,
                  "v5 会话恢复隐藏、缩放效果与调整过的图标尺寸")
        try check(!restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "mineffect": try .encoding("suck"), "tilesize": size37]).map(\.key).contains("mineffect"),
                  "v5 会话保留用户运行中手动修改的最小化效果")
        let slowAutoShow = try NativeDockPreferenceValue.encoding(600.0)
        session = NativeDockRecoverySession(version: 6, id: UUID(), mainPID: getpid(),
            mainIdentity: processIdentity(getpid()) ?? "test", userID: getuid(), createdAt: Date(),
            changes: changes + [NativeDockPreferenceChange(key: "autohide-time-modifier", original: absent, applied: slowAutoShow),
                                NativeDockPreferenceChange(key: "mineffect", original: genie, applied: scale),
                                NativeDockPreferenceChange(key: "tilesize", original: size37, applied: size37)],
            phase: .active, attemptedKeys: ["autohide", "autohide-delay", "autohide-time-modifier", "mineffect", "tilesize"],
            restoredKeys: [], preservedKeys: [])
        let v6Restored = restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "autohide-time-modifier": slowAutoShow,
                                                              "mineffect": scale, "tilesize": size31])
        try check(v6Restored.count == 5, "v6 会话恢复隐藏、滑出时长、缩放效果与调整过的图标尺寸")
        try check(v6Restored.first(where: { $0.key == "autohide-time-modifier" })?.original.data == nil,
                  "v6 会话在滑出时长原缺失时删除新增键")
        try check(!restoreCandidates(session, current: ["autohide": on, "autohide-delay": long, "autohide-time-modifier": short,
                                                        "mineffect": scale, "tilesize": size37]).map(\.key).contains("autohide-time-modifier"),
                  "v6 会话保留用户运行中手动修改的滑出时长")
        return "通过 28 项恢复 fixture：旧版 v3 会话固定项被改过时合并写回、旧版 v3 固定项按内容比较、v1 两字段与 v2 四字段条件恢复、v4–v6 图标尺寸与缩放效果及滑出时长恢复、用户更改保留、原缺失键删除、部分写入、备份往返与 PID 身份。未修改系统偏好。"
    }
}

@MainActor
final class NativeDockCoordinator {
    private let location: NativeDockRecovery.Location
    private let watchdogExecutable: URL
    private var sessionID: UUID?
    private var watchdog: Process?
    private var entered = false
    var isActive: Bool {
        guard entered, let sessionID, let session = try? NativeDockRecovery.load(location.state) else { return false }
        return session.id == sessionID && session.phase != .inactive
    }

    init(dataDirectory: URL, watchdogExecutable: URL) {
        location = NativeDockRecovery.Location(dataDirectory: dataDirectory)
        self.watchdogExecutable = watchdogExecutable
    }

    func enter() throws {
        if isActive { return }
        guard FileManager.default.isExecutableFile(atPath: watchdogExecutable.path),
              let identity = NativeDockRecovery.processIdentity(getpid()) else {
            throw NativeDockError.message("恢复子进程不可执行或主进程身份无法核对，未隐藏系统 Dock。")
        }
        let id = UUID()
        try NativeDockRecovery.withLock(at: location) {
            if FileManager.default.fileExists(atPath: location.state.path) {
                let previous = try NativeDockRecovery.loadCurrent(at: location).session
                if previous.phase != .inactive {
                    guard !NativeDockRecovery.ownerIsAlive(previous) else {
                        throw NativeDockError.message("另一个 DockApex 会话正在管理系统 Dock。")
                    }
                    try NativeDockRecovery.restoreLocked(at: location, expectedID: previous.id)
                }
            }
            try NativeDockRecovery.synchronize()
            let size = try NativeDockRecovery.read("tilesize")
            let changes = try [
                NativeDockPreferenceChange(key: "autohide", original: NativeDockRecovery.read("autohide"),
                                           applied: .encoding(true)),
                // 碰不出来靠各屏底边的鼠标移动拦截；延迟只作兜底。推边换屏要压满约一个延迟（实测 1 秒推 0.5 秒即换屏，
                // 2 秒要推约 2.6 秒，3600 秒推不动），启动时还要把它挪到应用栏所在屏，所以只设 1 秒。
                NativeDockPreferenceChange(key: "autohide-delay", original: NativeDockRecovery.read("autohide-delay"),
                                           applied: .encoding(1.0)),
                // 图标尺寸进入时不改，运行中按应用栏对齐（见 beginManaging）；最小化切为无长尾巴的 scale，自动隐藏滑出时长置 0，退出或崩溃时恢复原值。
                NativeDockPreferenceChange(key: "autohide-time-modifier",
                                           original: NativeDockRecovery.read("autohide-time-modifier"),
                                           applied: .encoding(0.0)),
                NativeDockPreferenceChange(key: "mineffect", original: NativeDockRecovery.read("mineffect"), applied: .encoding("scale")),
                NativeDockPreferenceChange(key: "tilesize", original: size, applied: size)
            ]
            let session = NativeDockRecoverySession(version: 6, id: id, mainPID: getpid(), mainIdentity: identity,
                                                   userID: getuid(), createdAt: Date(), changes: changes,
                                                   phase: .prepared, attemptedKeys: [], restoredKeys: [], preservedKeys: [])
            try NativeDockRecovery.save(session, at: location.backup(id))
            try NativeDockRecovery.save(session, at: location.state)
            NativeDockRecovery.pruneBackups(at: location, keeping: id)
        }
        sessionID = id
        do {
            try launchWatchdog(id: id, identity: identity)
            try NativeDockRecovery.withLock(at: location) {
                var session = try NativeDockRecovery.load(location.state)
                guard session.id == id else { throw NativeDockError.message("Dock 恢复会话已变化，取消启用。") }
                for change in session.changes {
                    try NativeDockRecovery.synchronize()
                    guard try NativeDockRecovery.read(change.key) == change.original else {
                        throw NativeDockError.message("Dock 设置在启用期间被更改，已取消隐藏。")
                    }
                    if change.original == change.applied { continue }
                    // 写前持久化意图，主程序即使在下一行后崩溃，watchdog 也能按字段恢复。
                    session.attemptedKeys.append(change.key)
                    try NativeDockRecovery.save(session, at: location.state)
                    try NativeDockRecovery.write(change.applied, key: change.key)
                    try NativeDockRecovery.synchronize()
                    guard try NativeDockRecovery.read(change.key) == change.applied,
                          try NativeDockRecovery.effectiveValue(change.key) == change.applied else {
                        throw NativeDockError.message("系统 Dock 设置写入核对失败，可能存在受管理或主机专用设置。")
                    }
                }
                session.phase = .active
                try NativeDockRecovery.save(session, at: location.state)
                if !session.attemptedKeys.isEmpty { try NativeDockRecovery.restartCurrentUserDock() }
            }
            entered = true
        } catch {
            let originalError = error
            do { try restore() }
            catch {
                throw NativeDockError.message("启用失败：\(originalError.localizedDescription) 恢复尚未通过核对：\(error.localizedDescription) 恢复备份：\(location.backup(id).path)")
            }
            throw originalError
        }
    }

    func restore() throws {
        guard let sessionID else { return }
        _ = try NativeDockRecovery.withLock(at: location) {
            try NativeDockRecovery.restoreLocked(at: location, expectedID: sessionID)
        }
        self.sessionID = nil
        entered = false
        // 子进程在看到 inactive 或新的 UUID 后自行退出，不安装常驻组件。
        watchdog = nil
    }

    /// 运行中第一次调整受管键（隐藏系统 Dock 的图标尺寸）前登记为已尝试，之后退出或崩溃都会写回原值。
    func beginManaging(_ key: String) throws {
        guard let sessionID else { throw NativeDockError.message("系统 Dock 会话未启用。") }
        try NativeDockRecovery.withLock(at: location) {
            var session = try NativeDockRecovery.load(location.state)
            guard session.id == sessionID, session.phase == .active, NativeDockRecovery.isManaged(key, in: session) else {
                throw NativeDockError.message("当前会话不允许调整 \(key)。")
            }
            guard !session.attemptedKeys.contains(key) else { return }
            session.attemptedKeys.append(key)
            try NativeDockRecovery.save(session, at: location.state)
        }
    }

    /// 用户在系统设置里改了受管键（经典模式下拖“大小”滑块）：退出或崩溃时写回的原值换成用户新选的值，
    /// 系统 Dock 恢复后就是用户最后选的大小，而不是进入时的旧值。
    func updateOriginal(_ key: String, to value: Any) throws {
        guard let sessionID else { return }
        let original = try NativeDockPreferenceValue.encoding(value)
        try NativeDockRecovery.withLock(at: location) {
            let session = try NativeDockRecovery.load(location.state)
            guard session.id == sessionID, session.phase == .active, NativeDockRecovery.isManaged(key, in: session),
                  session.changes.contains(where: { $0.key == key }) else { return }
            try NativeDockRecovery.replaceChange(key, in: session, at: location) {
                NativeDockPreferenceChange(key: key, original: original, applied: $0.applied)
            }
        }
    }

    private func launchWatchdog(id: UUID, identity: String) throws {
        let ready = Pipe()
        let process = Process()
        process.executableURL = watchdogExecutable
        process.arguments = ["--parent-pid", String(getpid()), "--parent-identity", identity,
                             "--session", id.uuidString, "--backup", location.backup(id).path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = ready
        process.standardError = FileHandle.nullDevice
        try process.run()
        try? ready.fileHandleForWriting.close()
        defer { try? ready.fileHandleForReading.close() }
        var descriptor = pollfd(fd: ready.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, 3000) > 0,
              let message = try ready.fileHandleForReading.read(upToCount: 6),
              String(data: message, encoding: .utf8) == "READY\n", process.isRunning else {
            throw NativeDockError.message("恢复子进程未通过启动握手，未隐藏系统 Dock。")
        }
        watchdog = process
    }
}
