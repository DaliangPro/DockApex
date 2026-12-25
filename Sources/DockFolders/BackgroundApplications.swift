import AppKit
import Darwin

/// 前台程序已退出、自己的进程还留在后台的 App（原生 Dock 的“正在后台运行”）。
/// 判断依据与原生 Dock 相同：LaunchServices 里“已退出但仍有残留进程”的记录。原生用来结束它们的系统接口要苹果私有授权
/// （没有授权也返回成功，实际什么都不做，12-23 实测），所以这里按进程组找出残留进程自己结束。
@MainActor
final class BackgroundApplications {
    static let shared = BackgroundApplications()

    struct Entry: Equatable, Sendable {
        let reference: AppReference
        let processes: [ShelfRunningProcessIdentity]
    }

    /// 出现或消失时通知。
    var onChange: (() -> Void)?
    private var entries: [String: Entry] = [:]
    private var exitSources: [ShelfRunningProcessIdentity: DispatchSourceProcess] = [:]
    private var firstSeen: [String: TimeInterval] = [:]
    private var generation: UInt64 = 0
    private static let queue = DispatchQueue(label: "io.daliang.dockfolders.background-apps", qos: .userInitiated)

    private init() {}

    var references: [AppReference] { entries.values.map(\.reference).sorted { $0.path < $1.path } }

    /// 前台程序又开起来时按运行中处理；残留进程逐个用出生身份核对，不会认错复用的进程号。
    func entry(for app: AppReference) -> Entry? {
        guard ShelfRunningApplications.shared.running(app) == nil, let entry = entries[app.path],
              entry.processes.contains(where: Self.isAlive) else { return nil }
        return entry
    }

    /// 后台重读一次。App 启动、退出和残留进程结束时调用，平时不轮询。
    func refresh() {
        generation &+= 1
        let token = generation
        Self.queue.async {
            let found = Self.scan()
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard self.generation == token else { return }
                self.install(found)
            } }
        }
    }

    private func install(_ found: [Entry]) {
        // 普通退出时辅助进程常晚零点几秒才走，过 1 秒还在才算后台运行，免得图标闪一下。
        let now = ProcessInfo.processInfo.systemUptime
        firstSeen = Dictionary(uniqueKeysWithValues: Set(found.map(\.reference.path)).map { ($0, firstSeen[$0] ?? now) })
        let settled = found.filter { entries[$0.reference.path] != nil || now - (firstSeen[$0.reference.path] ?? now) >= 1 }
        if settled.count < found.count {
            let token = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.05) { [weak self] in
                guard let self, self.generation == token else { return }
                self.refresh()
            }
        }
        let next = Dictionary(settled.map { ($0.reference.path, $0) }, uniquingKeysWith: { first, _ in first })
        let watched = Set(found.flatMap(\.processes))
        for (process, source) in exitSources where !watched.contains(process) { source.cancel(); exitSources[process] = nil }
        for process in watched where exitSources[process] == nil {
            let source = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
            exitSources[process] = source
            source.resume()
        }
        guard next != entries else { return }
        entries = next
        onChange?()
    }

    func stop() {
        generation &+= 1
        for source in exitSources.values { source.cancel() }
        exitSources = [:]; entries = [:]; firstSeen = [:]; onChange = nil
    }

    // MARK: 结束

    /// 先请它们自己退出，2 秒后还在的强制结束；返回是否全部结束。
    nonisolated static func terminate(_ processes: [ShelfRunningProcessIdentity]) async -> Bool {
        for process in processes where isAlive(process) { kill(process.pid, SIGTERM) }
        for _ in 0..<20 where processes.contains(where: isAlive) { try? await Task.sleep(for: .milliseconds(100)) }
        for process in processes where isAlive(process) { kill(process.pid, SIGKILL) }
        for _ in 0..<10 where processes.contains(where: isAlive) { try? await Task.sleep(for: .milliseconds(100)) }
        return !processes.contains(where: isAlive)
    }

    nonisolated private static func isAlive(_ process: ShelfRunningProcessIdentity) -> Bool {
        ShelfRunningProcessIdentity.capture(process.pid) == process
    }

    // MARK: 读取

    private struct API: @unchecked Sendable {
        typealias Matching = @convention(c) (Int32, CFIndex, UnsafePointer<CFTypeRef>, UnsafePointer<CFTypeRef>) -> Unmanaged<CFArray>?
        typealias Information = @convention(c) (Int32, CFTypeRef, CFArray?) -> Unmanaged<CFDictionary>?
        let matching: Matching, information: Information
        let exited: CFString, includesExited: CFString, processes: CFString

        static let shared: API? = {
            guard let handle = dlopen("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/LaunchServices", RTLD_NOW | RTLD_LOCAL),
                  let matching = dlsym(handle, "_LSCopyMatchingApplicationsWithItems"),
                  let information = dlsym(handle, "_LSCopyApplicationInformation") else { return nil }
            func key(_ name: String) -> CFString? { dlsym(handle, name)?.assumingMemoryBound(to: CFString.self).pointee }
            guard let exited = key("_kLSApplicationExitedButHasRemainingCoalitionPIDsOrNonForegroundChildrenApplicationsKey"),
                  let includesExited = key("_kLSApplicationCopyMatchingApplicationsIncludeExitedApplicationsKey"),
                  let processes = key("_kLSApplicationAllRelatedApplicationCoalitionPIDsArrayKey") else { return nil }
            return API(matching: unsafeBitCast(matching, to: Matching.self), information: unsafeBitCast(information, to: Information.self),
                       exited: exited, includesExited: includesExited, processes: processes)
        }()
    }

    nonisolated static func scan() -> [Entry] {
        guard let api = API.shared else { return [] }
        let session: Int32 = -2
        let keys: [CFTypeRef] = [api.exited, api.includesExited], values: [CFTypeRef] = [kCFBooleanTrue, kCFBooleanTrue]
        guard let found = api.matching(session, keys.count, keys, values)?.takeRetainedValue() as? [CFTypeRef] else { return [] }
        let wanted = ["ApplicationType" as CFString, "LSBundlePath" as CFString, "LSApplicationCoalitionIDKey" as CFString, api.processes] as CFArray
        var result: [String: Entry] = [:]
        for record in found {
            // 只认原来在 Dock 里有图标的 App；更新器之类的后台程序也有这种记录。
            guard let info = api.information(session, record, wanted)?.takeRetainedValue() as? [String: Any],
                  info["ApplicationType"] as? String == "Foreground", let path = info["LSBundlePath"] as? String,
                  let reference = AppReference(url: URL(fileURLWithPath: path)) else { continue }
            let coalition = (info["LSApplicationCoalitionIDKey"] as? NSNumber)?.uint64Value
            let pids = (info[api.processes as String] as? [NSNumber] ?? []).map(\.int32Value)
            let processes = pids.filter { belongs($0, coalition: coalition, bundlePath: path) }.compactMap(ShelfRunningProcessIdentity.capture)
            guard !processes.isEmpty else { continue }
            let earlier = result[reference.path]?.processes ?? []
            result[reference.path] = Entry(reference: reference, processes: earlier + processes.filter { !earlier.contains($0) })
        }
        return Array(result.values)
    }

    /// 系统给的清单会带上它打开过的其他 App 的进程：只留同一进程组里的，或程序文件就在这个 App 里面的；有自己 Dock 图标的一律不算。
    nonisolated private static func belongs(_ pid: pid_t, coalition: UInt64?, bundlePath: String) -> Bool {
        guard pid > 1, pid != getpid(), NSRunningApplication(processIdentifier: pid)?.activationPolicy != .regular else { return false }
        // PROC_PIDCOALITIONINFO：第二个数与 LaunchServices 记录的进程组编号是同一套（12-23 实测）。
        var info = [UInt64](repeating: 0, count: 5)
        if let coalition, coalition > 0, proc_pidinfo(pid, 20, 0, &info, 40) >= 16, info[1] == coalition { return true }
        return executablePath(pid)?.hasPrefix(bundlePath + "/") == true
    }

    nonisolated private static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = Int(proc_pidpath(pid, &buffer, UInt32(buffer.count)))
        return length > 0 ? String(decoding: buffer.prefix(length), as: UTF8.self) : nil
    }
}
