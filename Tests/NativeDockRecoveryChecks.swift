import AppKit
import Foundation

/// 只在指定工作区目录建立会话 plist；不调用 Dock 偏好写入或 UI 动作。恢复要么跑在没有登记写入的会话上（只读偏好、不重载 Dock），
/// 要么把系统 Dock 换成假的。
@main
struct NativeDockRecoveryChecks {
    static func main() throws {
        print(try NativeDockRecovery.selfTest())
        let directory = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "build/recovery-session-checks", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let absent = NativeDockPreferenceValue(data: nil)
        let changes = try [
            NativeDockPreferenceChange(key: "autohide", original: .encoding(false), applied: .encoding(true)),
            NativeDockPreferenceChange(key: "autohide-delay", original: absent, applied: .encoding(3600.0))
        ]
        func fixture(version: Int, changes: [NativeDockPreferenceChange], attempted: [String]? = nil,
                     createdAt: Date = Date()) -> NativeDockRecoverySession {
            NativeDockRecoverySession(version: version, id: UUID(), mainPID: getpid(),
                mainIdentity: NativeDockRecovery.processIdentity(getpid()) ?? "fixture", userID: getuid(), createdAt: createdAt,
                changes: changes, phase: .active, attemptedKeys: attempted ?? changes.map(\.key), restoredKeys: [], preservedKeys: [])
        }
        var checks = 0
        func roundtrip(_ session: NativeDockRecoverySession, file: String, expectedValid: Bool) throws {
            let url = directory.appendingPathComponent(file + ".plist")
            try NativeDockRecovery.save(session, at: url)
            do {
                let loaded = try NativeDockRecovery.load(url)
                guard expectedValid, loaded.version == session.version, loaded.changes == session.changes else { throw CheckError("\(file) 未按预期拒绝或往返失败") }
            } catch {
                if expectedValid { throw error }
                if error is CheckError { throw error }
            }
            checks += 1
        }
        try roundtrip(fixture(version: 1, changes: changes), file: "v1-旧两键兼容", expectedValid: true)
        let animationChanges = try [
            NativeDockPreferenceChange(key: "mineffect", original: .encoding("scale"), applied: .encoding("genie")),
            NativeDockPreferenceChange(key: "genie-speed", original: absent, applied: .encoding(0.001))
        ]
        try roundtrip(fixture(version: 2, changes: changes + animationChanges), file: "v2-四键兼容", expectedValid: true)
        try roundtrip(fixture(version: 1, changes: changes + animationChanges), file: "v1-拒绝越界动画键", expectedValid: false)
        try roundtrip(fixture(version: 2, changes: changes), file: "v2-拒绝缺动画键", expectedValid: false)
        try roundtrip(fixture(version: 9, changes: changes), file: "拒绝未知版本", expectedValid: false)
        try roundtrip(fixture(version: 1, changes: changes + [changes[0]]), file: "拒绝重复键", expectedValid: false)
        let foreign = try NativeDockPreferenceChange(key: "persistent-apps", original: absent, applied: .encoding([]))
        try roundtrip(fixture(version: 2, changes: changes + animationChanges + [foreign]), file: "拒绝固定图标写入", expectedValid: false)
        try roundtrip(fixture(version: 1, changes: changes, attempted: ["mineffect"]), file: "拒绝写入意图越界", expectedValid: false)

        // 运行中改原值（经典模式下用户在系统设置里拖“大小”）：备份要跟着改，退出恢复才不会报“备份与当前会话不一致”。
        // 会话没有登记过写入（attemptedKeys 为空），恢复只读偏好，不写、不重载 Dock。
        let resized = try NativeDockPreferenceValue.encoding(33.0)
        let managedV5 = try changes + [
            NativeDockPreferenceChange(key: "mineffect", original: .encoding("genie"), applied: .encoding("scale")),
            NativeDockPreferenceChange(key: "tilesize", original: .encoding(37.0), applied: .encoding(37.0))
        ]
        try roundtrip(fixture(version: 5, changes: managedV5), file: "v5-缩放效果与受管尺寸兼容", expectedValid: true)
        let managed = try managedV5 + [
            NativeDockPreferenceChange(key: "autohide-time-modifier", original: absent, applied: .encoding(0.0))
        ]
        try roundtrip(fixture(version: 6, changes: managed), file: "v6-零滑出时长与缩放效果兼容", expectedValid: true)
        let legacyV6 = try managedV5 + [
            NativeDockPreferenceChange(key: "autohide-time-modifier", original: absent, applied: .encoding(600.0))
        ]
        try roundtrip(fixture(version: 6, changes: legacyV6), file: "v6-旧实验滑出时长兼容", expectedValid: true)
        try roundtrip(fixture(version: 6, changes: managedV5), file: "v6-拒绝缺少滑出时长键", expectedValid: false)
        func resize(_ change: NativeDockPreferenceChange) -> NativeDockPreferenceChange {
            NativeDockPreferenceChange(key: change.key, original: resized, applied: change.applied)
        }
        func restoreFixture() throws -> Bool {
            let location = NativeDockRecovery.Location(dataDirectory: directory.appendingPathComponent(UUID().uuidString, isDirectory: true))
            let session = fixture(version: 6, changes: managed, attempted: [])
            return try NativeDockRecovery.withLock(at: location) {
                try NativeDockRecovery.save(session, at: location.backup(session.id))
                try NativeDockRecovery.save(session, at: location.state)
                try NativeDockRecovery.replaceChange("tilesize", in: session, at: location, resize)
                let state = try NativeDockRecovery.load(location.state), backup = try NativeDockRecovery.load(location.backup(session.id))
                guard state.changes == backup.changes, state.changes.first(where: { $0.key == "tilesize" })?.original == resized else {
                    throw CheckError("改原值后备份没跟着改")
                }
                return try NativeDockRecovery.restoreLocked(at: location, expectedID: session.id)
            }
        }
        guard try restoreFixture() else { throw CheckError("改原值后恢复没有完成") }
        checks += 1

        // 断电：两份记录停在各种半途，恢复后系统 Dock 都要回到用户原来的设置。
        func check(_ condition: Bool, _ description: String) throws {
            guard condition else { throw CheckError(description) }
            checks += 1
        }
        let on = try NativeDockPreferenceValue.encoding(true)
        let applied = Dictionary(uniqueKeysWithValues: managed.map { ($0.key, $0.applied) })
        let hidden = try applied.merging(["tilesize": .encoding(31.2)]) { $1 }
        let originals = Dictionary(uniqueKeysWithValues: managed.map { ($0.key, $0.original) })
        func place(_ session: NativeDockRecoverySession) throws -> NativeDockRecovery.Location {
            let location = NativeDockRecovery.Location(dataDirectory: directory.appendingPathComponent(UUID().uuidString, isDirectory: true))
            try NativeDockRecovery.withLock(at: location) {
                try NativeDockRecovery.save(session, at: location.backup(session.id))
                try NativeDockRecovery.save(session, at: location.state)
            }
            return location
        }
        func restore(_ location: NativeDockRecovery.Location, _ session: NativeDockRecoverySession, _ dock: FakeDock) throws -> Bool {
            try NativeDockRecovery.withLock(at: location) {
                try NativeDockRecovery.restoreLocked(at: location, expectedID: session.id, dock: dock.access)
            }
        }
        func finished(_ location: NativeDockRecovery.Location) -> Bool { (try? NativeDockRecovery.load(location.state))?.phase == .inactive }

        do {    // 用户拖了“大小”，备份已是新值、当前记录还是旧值
            let session = fixture(version: 6, changes: managed), location = try place(session), dock = FakeDock(hidden)
            try NativeDockRecovery.save(session.replacing(changes: managed.map { $0.key == "tilesize" ? resize($0) : $0 }), at: location.backup(session.id))
            try check(try restore(location, session, dock) && finished(location), "改原值写到一半断电后恢复没有完成")
            try check(dock.values == originals.merging(["tilesize": resized]) { $1 }, "改原值写到一半断电后没有恢复成用户最后选的大小")
        }
        do {    // 不是本应用写得出来的不一致，仍然拒绝，且什么都不写
            let session = fixture(version: 6, changes: managed), location = try place(session), dock = FakeDock(hidden)
            let foreign = managed.map { $0.key == "autohide" ? NativeDockPreferenceChange(key: "autohide", original: on, applied: $0.applied) : $0 }
            try NativeDockRecovery.save(session.replacing(changes: foreign), at: location.backup(session.id))
            try check((try? restore(location, session, dock)) == nil && dock.values == hidden && dock.reloads == 0, "来历不明的不一致应当拒绝恢复")
        }
        do {    // 当前记录只剩半截：停在任何长度都能靠备份恢复
            let session = fixture(version: 6, changes: managed), location = try place(session)
            let older = fixture(version: 6, changes: managed.map { $0.key == "tilesize" ? resize($0) : $0 }, createdAt: Date(timeIntervalSinceNow: -3600))
            try NativeDockRecovery.save(older, at: location.backup(older.id))
            let whole = try Data(contentsOf: location.state)
            for length in stride(from: 0, to: whole.count, by: 41) {
                try whole.prefix(length).write(to: location.state)
                let dock = FakeDock(hidden)
                guard try restore(location, session, dock), finished(location), dock.values == originals, dock.reloads == 1 else {
                    throw CheckError("当前记录只剩 \(length) 字节时没有恢复")
                }
            }
            checks += 1
            // 早已恢复过、用户后来自己开了自动隐藏：不能因为记录坏了就给关掉
            try Data().write(to: location.state)
            let mine = originals.merging(["autohide": on]) { $1 }, dock = FakeDock(mine)
            try check(try restore(location, session, dock) && dock.values == mine && dock.reloads == 0 && finished(location), "已恢复过的会话不该再改系统 Dock")
            // 两份都读不出来：拒绝，不写
            try Data().write(to: location.state)
            for id in [session.id, older.id] { try Data().write(to: location.backup(id)) }
            let untouched = FakeDock(hidden)
            try check((try? restore(location, session, untouched)) == nil && untouched.values == hidden, "两份记录都坏了应当拒绝恢复")
        }
        do {    // 备份坏了，当前记录是好的
            let session = fixture(version: 6, changes: managed), location = try place(session), dock = FakeDock(hidden)
            try Data().write(to: location.backup(session.id))
            try check(try restore(location, session, dock) && dock.values == originals, "只有备份坏了时没有恢复")
        }
        do {    // 恢复途中任何一步断掉，下次接着做完
            var step = 0, interrupted = 0
            while true {
                let session = fixture(version: 6, changes: managed), location = try place(session), dock = FakeDock(hidden)
                dock.failsAt = step
                let done = (try? restore(location, session, dock)) == true
                if !done {
                    interrupted += 1
                    dock.failsAt = nil
                    guard try restore(location, session, dock) else { throw CheckError("恢复在第 \(step) 步断掉后没有接着做") }
                }
                guard finished(location), dock.values == originals, dock.reloads >= 1 else { throw CheckError("恢复在第 \(step) 步断掉后没有做完") }
                if done { break }
                step += 1
            }
            try check(interrupted > 10, "恢复途中断掉的检查没有覆盖到每一步")
        }
        do {    // 保存：权限只有自己可读写，不留临时文件
            let session = fixture(version: 6, changes: managed), location = try place(session)
            let mode = try FileManager.default.attributesOfItem(atPath: location.state.path)[.posixPermissions] as? Int
            let files = try FileManager.default.contentsOfDirectory(atPath: location.directory.path) + FileManager.default.contentsOfDirectory(atPath: location.backups.path)
            try check(mode == 0o600 && !files.contains { $0.hasSuffix(".tmp") }, "恢复记录的权限或临时文件不对")
        }
        do {    // 重试：先密后疏，同样的错误只记一次
            var retry = NativeDockRecovery.Retry(), logged = 0, waited = 0.0
            for _ in 0..<200 { if retry.failed("甲") { logged += 1 }; waited += retry.delay }
            try check(logged == 1 && retry.delay == 60 && waited > 3600, "持续失败时应放慢重试、只记一次")
            try check(retry.failed("乙") && !retry.failed("乙"), "换了错误要再记一次")
            retry.succeeded()
            try check(retry.delay == 0.5 && retry.failed("乙") && retry.delay == 0.5, "成功后回到原来的节奏")
        }
        print("通过 \(checks) 项真实 plist 往返、非法会话拒绝、改原值与断电后恢复检查。系统 Dock 偏好未修改。")
    }

    /// 假的系统 Dock：设置放在字典里；`failsAt` 指第几次操作时断掉。
    private final class FakeDock {
        var values: [String: NativeDockPreferenceValue]
        var reloads = 0
        var failsAt: Int?
        private var steps = 0
        init(_ values: [String: NativeDockPreferenceValue]) { self.values = values }

        private func step() throws {
            defer { steps += 1 }
            if steps == failsAt { throw CheckError("断电") }
        }

        var access: NativeDockRecovery.DockAccess {
            NativeDockRecovery.DockAccess(
                synchronize: { try self.step() },
                read: { try self.step(); return self.values[$0] ?? NativeDockPreferenceValue(data: nil) },
                write: { try self.step(); self.values[$1] = $0 },
                reload: { _ in try self.step(); self.reloads += 1 })
        }
    }

    private struct CheckError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
