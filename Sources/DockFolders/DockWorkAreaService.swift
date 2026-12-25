import AppKit
import ApplicationServices
import Darwin

struct DockWorkAreaReport: Codable, Equatable, Sendable {
    var managedWindowCount = 0
    var adjustmentCount = 0
    var restorationCount = 0
    var skippedCount = 0
    var hasAccessibilityPermission = false
}

private struct DockWorkAreaProcess: Equatable, Sendable {
    var pid: pid_t
    var identity: String

    static func capture(_ pid: pid_t) -> Self? {
        guard let identity = token(pid) else { return nil }
        return Self(pid: pid, identity: identity)
    }

    var isValid: Bool { Self.token(pid) == identity }

    private static func token(_ pid: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid() else { return nil }
        return "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
    }
}

/// MainActor 可以立刻撤销扫描写入资格，不必等后台 AX 同步调用返回才传递新布局。
private final class DockWorkAreaLease: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isValid: Bool { lock.lock(); defer { lock.unlock() }; return !cancelled }
}

private struct DockWorkAreaRequest: Sendable {
    var zones: [DockWorkAreaZone]
    var primaryHeight: CGFloat
    var revision: UInt64
    var front: DockWorkAreaProcess?
    var priorityProcesses: [DockWorkAreaProcess] = []
    var regularProcesses: [DockWorkAreaProcess]
    var lastStationaryClickTime: TimeInterval = 0
    var lastStationaryClickPoint: CGPoint = .zero
    /// 启动后的前几轮：扫全部符合条件的进程，老窗口第一眼即可让位，不等第二轮稳定确认。
    var fullScan = false
    /// 正在显示全屏的屏：桌面上的窗口此刻看不见，既不放回原尺寸也不另外让位，切回来时仍是让好的样子。
    var pausedDisplays: Set<String> = []
    /// 刚从全屏切回：这一轮扫全部进程，期间没让过位的窗口一次收完，不逐个轮换。
    var sweepsAll = false

    var activeZones: [DockWorkAreaZone] { zones.filter { !pausedDisplays.contains($0.displayUUID) } }
    func isPaused(_ frame: CGRect) -> Bool {
        guard !pausedDisplays.isEmpty, let zone = DockWorkAreaGeometry.zone(containing: frame, zones: zones) else { return false }
        return pausedDisplays.contains(zone.displayUUID)
    }
}

struct DockWorkAreaEvent: Sendable {
    var pid: pid_t
    var text: String
}

/// AX 句柄、原窗口尺寸和条件恢复记录只存在这个 actor 中，不记录窗口标题。
private actor DockWorkAreaReader {
    private struct Record {
        var window: AXUIElement
        var process: DockWorkAreaProcess
        var original: CGRect
        var lastApplied: CGRect
        var revision: UInt64
        var number: CGWindowID?
        var appliedAt: TimeInterval
        /// 铺满前窗口停稳的尺寸，再次缩放时还原到这里。
        var previous: CGRect?
        /// 离开 lastApplied 后还没停稳的尺寸（缩放动画途中）。
        var moving: Candidate?
    }
    private struct Candidate {
        var frame: CGRect
        var firstSeen: TimeInterval
        var failures = 0
        var retryAt: TimeInterval = 0
        var coolingDown: Bool { failures >= 3 }
    }
    private struct WindowState {
        var frame: CGRect
        var eligible: Bool
    }
    private var records: [String: Record] = [:]
    private var candidates: [String: Candidate] = [:]
    /// 调整后又被用户或 App 改回去的窗口：不再按“伸进应用栏”接管（铺满或平铺仍照常避让），免得来回较劲。
    private var released = Set<String>()
    /// 屏上不需要让位的窗口最近停稳的尺寸（同一尺寸隔 0.12 秒再看到一次才算），按窗口编号记；
    /// 缩放动画的中间帧和本工具收短后的尺寸不算。
    private var settledFrames: [CGWindowID: CGRect] = [:]
    private var unsettledFrames: [CGWindowID: Candidate] = [:]
    /// 收短后很快被改回铺满的窗口，每个只记一次日志，免得来回较劲时刷屏。
    private var snappedBack = Set<String>()
    private var events: [DockWorkAreaEvent] = []
    private var counts = DockWorkAreaReport()
    private var lastBackgroundPID: pid_t?
    private let timeout: Float = 0.08

    /// 取走本轮之后发生的少见事件（再次缩放还原、留在铺满、收短后被改回），由服务写进活动日志。
    func takeEvents() -> [DockWorkAreaEvent] {
        defer { events.removeAll() }
        return events
    }

    /// 最早一次待重试的写入时刻；写入没生效时只有窗口事件或 4 秒兜底才会再看，由服务按这个时刻主动再查一轮。
    func nextRetry() -> TimeInterval? {
        DockWorkAreaGeometry.nextRetry(candidates.values.filter { $0.failures > 0 }.map(\.retryAt),
                                       now: ProcessInfo.processInfo.systemUptime)
    }

    private func note(_ pid: pid_t, _ text: String) {
        events.append(DockWorkAreaEvent(pid: pid, text: text))
    }

    func synchronize(_ request: DockWorkAreaRequest, lease: DockWorkAreaLease) -> DockWorkAreaReport {
        // 候选按“进程号:启动时间:窗口”记；已退出的 App 留下的候选每轮按当前进程列表清掉。
        let running = Set((request.regularProcesses + [request.front].compactMap { $0 } + request.priorityProcesses).filter(\.isValid).map { "\($0.pid):\($0.identity):" })
        candidates = candidates.filter { key, _ in
            let parts = key.split(separator: ":", maxSplits: 2)
            return parts.count == 3 && running.contains("\(parts[0]):\(parts[1]):")
        }
        counts.hasAccessibilityPermission = AXIsProcessTrusted()
        guard counts.hasAccessibilityPermission, lease.isValid, !Task.isCancelled else { return report() }
        let started = ProcessInfo.processInfo.systemUptime
        let deadline = started + 1.0
        let zones = request.activeZones
        let visible = visibleWindowFrames(for: request)
        let pools = backgroundPools(for: request, visibleFrames: visible)
        let priorityPIDs = Set(request.priorityProcesses.map(\.pid))
        let monitored = Set([request.front?.pid, pools.first(where: { !$0.isEmpty })?.first?.pid].compactMap { $0 }).union(priorityPIDs)
        let keys = records.keys.sorted { left, right in
            let a = records[left]?.process.pid == request.front?.pid
            let b = records[right]?.process.pid == request.front?.pid
            return a == b ? left < right : a
        }
        for key in keys {
            guard permitted(lease, deadline: deadline) else { return report() }
            guard var record = records[key] else { continue }
            guard record.process.isValid else { records[key] = nil; candidates[key] = nil; continue }
            guard !request.isPaused(record.lastApplied) else { continue }
            guard record.revision != request.revision || monitored.contains(record.process.pid) else { continue }
            guard let current = state(of: record.window, primaryHeight: request.primaryHeight) else { continue }
            // 原生全屏、最小化和模态状态不会被本工具退出或切屏时强行调整。
            guard current.eligible else { continue }
            let time = ProcessInfo.processInfo.systemUptime
            if DockWorkAreaGeometry.restoreFrame(original: record.original, lastApplied: record.lastApplied, current: current.frame) == nil {
                let reverted = DockWorkAreaGeometry.approximatelyEqual(current.frame, record.original)
                if reverted, time - record.appliedAt < 0.6 {
                    // 收短后瞬间又被系统平铺或缩放动画尾帧改回铺满：不放弃接管，立即在当轮重新收短。
                    if snappedBack.insert(key).inserted { note(record.process.pid, "收短后又被改回铺满，重新让位") }
                } else if reverted {
                    let number = record.number
                    let resized = number.flatMap { settledFrames[$0] }.map { settled in
                        !DockWorkAreaGeometry.approximatelyEqual(settled, record.lastApplied)
                            && !(record.previous.map { DockWorkAreaGeometry.approximatelyEqual(settled, $0) } ?? false)
                    } ?? false
                    if resized {
                        record.previous = number.flatMap { settledFrames[$0] }
                    } else {
                        // 仅当用户刚刚在标题栏区域原地点击/双击（绿灯缩放或双击标题栏还原）时才退回放大前尺寸；
                        // 分屏快捷键（如 Rectangle）或拖边贴靠再次触发同一铺满/半屏尺寸时，必须立即继续让位，绝不留在压栏状态。
                        let clickedTitlebar = (time - request.lastStationaryClickTime <= 0.75)
                            && request.lastStationaryClickPoint.x >= record.lastApplied.minX - 6
                            && request.lastStationaryClickPoint.x <= record.lastApplied.maxX + 6
                            && request.lastStationaryClickPoint.y >= record.lastApplied.maxY - 46
                            && request.lastStationaryClickPoint.y <= record.original.maxY + 8
                        if clickedTitlebar {
                            if let previous = record.previous, !DockWorkAreaGeometry.approximatelyEqual(previous, record.lastApplied) {
                                guard let applied = write(previous, to: record.window, expected: current.frame, process: record.process,
                                                          primaryHeight: request.primaryHeight, lease: lease, deadline: deadline) else { continue }
                                counts.restorationCount += 1
                                if let number { settledFrames[number] = applied }
                                note(record.process.pid, "再次缩放，还原到放大前的尺寸")
                                records[key] = nil; candidates[key] = nil
                                continue
                            } else if let fallback = unzoomFallbackFrame(for: record.original, zones: zones) {
                                guard let applied = write(fallback, to: record.window, expected: current.frame, process: record.process,
                                                          primaryHeight: request.primaryHeight, lease: lease, deadline: deadline) else { continue }
                                counts.restorationCount += 1
                                if let number { settledFrames[number] = applied }
                                note(record.process.pid, "再次缩放，还原到居中窗口尺寸")
                                records[key] = nil; candidates[key] = nil
                                continue
                            }
                        }
                    }
                } else if let nextTiled = DockWorkAreaGeometry.adjustedFrame(current.frame, zones: zones, allowIntruding: false),
                          nextTiled.isTiled {
                    // 已接管窗口直接切换到了新的铺满/左右半屏/四分屏几何：无需等 120ms 过渡，当轮立即原地收短并记住原半屏/小窗尺寸。
                    if current.frame.width > record.lastApplied.width + 40 {
                        record.previous = record.previous ?? record.lastApplied
                    }
                    record.original = current.frame
                } else if let moving = record.moving, DockWorkAreaGeometry.approximatelyEqual(moving.frame, current.frame) {
                    // 普通拖拽改小或缩放动画中间帧：停稳 70ms 后确认已变为普通窗口，记下停稳尺寸并释放旧接管。
                    if time - moving.firstSeen < 0.07 { continue }
                    if let number = record.number,
                       DockWorkAreaGeometry.adjustedFrame(current.frame, zones: zones, allowIntruding: true) == nil {
                        settledFrames[number] = current.frame
                    }
                    records[key] = nil; candidates[key] = nil; counts.skippedCount += 1
                    released.insert(key)
                    continue
                } else {
                    records[key]?.moving = Candidate(frame: current.frame, firstSeen: time)
                    continue
                }
            }
            record.moving = nil
            let desired = DockWorkAreaGeometry.adjustedFrame(record.original, zones: zones, allowIntruding: true)?.frame ?? record.original
            if !DockWorkAreaGeometry.approximatelyEqual(current.frame, desired) {
                guard let applied = write(desired, to: record.window, expected: current.frame, process: record.process,
                                          primaryHeight: request.primaryHeight, lease: lease, deadline: deadline) else { continue }
                if DockWorkAreaGeometry.approximatelyEqual(applied, record.original) {
                    records[key] = nil; counts.restorationCount += 1
                    continue
                }
                record.lastApplied = applied
                record.appliedAt = ProcessInfo.processInfo.systemUptime
                counts.adjustmentCount += 1
            }
            record.revision = request.revision
            records[key] = record
        }
        guard !zones.isEmpty, permitted(lease, deadline: deadline) else { return report() }
        var immediateScanned = Set<pid_t>()
        for process in ([request.front].compactMap { $0 } + request.priorityProcesses) where process.isValid && immediateScanned.insert(process.pid).inserted {
            scan(process: process, request: request, visibleFrames: nil,
                 lease: lease, deadline: min(deadline, started + 0.45))
        }
        if request.fullScan || request.sweepsAll {
            var seen = Set<pid_t>()
            for process in pools.flatMap({ $0 }) where seen.insert(process.pid).inserted {
                guard permitted(lease, deadline: deadline) else { break }
                lastBackgroundPID = process.pid
                scan(process: process, request: request, visibleFrames: visible[process.pid] ?? [],
                     lease: lease, deadline: deadline)
            }
        } else if let pool = pools.first(where: { !$0.isEmpty }),
                  let process = lastBackgroundPID.flatMap({ previous in pool.first { $0.pid > previous } }) ?? pool.first,
                  permitted(lease, deadline: deadline) {
            lastBackgroundPID = process.pid
            scan(process: process, request: request, visibleFrames: visible[process.pid] ?? [],
                 lease: lease, deadline: deadline)
        }
        return report()
    }

    private func scan(process: DockWorkAreaProcess, request: DockWorkAreaRequest, visibleFrames: [CGRect]?,
                      lease: DockWorkAreaLease, deadline: TimeInterval) {
        guard process.isValid, permitted(lease, deadline: deadline) else { return }
        let application = AXUIElementCreateApplication(process.pid)
        AXUIElementSetMessagingTimeout(application, timeout)
        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windows = rawWindows as? [AXUIElement] else { return }
        let prefix = "\(process.pid):\(process.identity):"
        let zones = request.activeZones
        var visibleKeys = Set<String>()
        for window in windows.prefix(32) {
            guard permitted(lease, deadline: deadline), process.isValid else { break }
            let key = prefix + String(CFHash(window))
            visibleKeys.insert(key)
            if records[key] == nil { adoptRecord(for: window, key: key, prefix: prefix) }
            guard records[key] == nil else { continue }
            guard let current = state(of: window, primaryHeight: request.primaryHeight) else {
                candidates[key] = nil
                continue
            }
            guard current.eligible else {
                candidates[key] = nil
                continue
            }
            guard visibleFrames.map({ frames in frames.contains { DockWorkAreaGeometry.approximatelyEqual($0, current.frame, tolerance: 3) } }) ?? true,
                  let adjustment = DockWorkAreaGeometry.adjustedFrame(current.frame, zones: zones,
                                                                      allowIntruding: !released.contains(key)) else {
                // 普通小窗、拖动后的新位置和非标准状态不保留旧的稳定计时。
                candidates[key] = nil
                continue
            }
            let time = ProcessInfo.processInfo.systemUptime
            if candidates[key].map({ !DockWorkAreaGeometry.approximatelyEqual($0.frame, current.frame) }) == true {
                candidates[key] = nil
            }
            let immediate = request.fullScan || adjustment.isTiled
            if candidates[key] == nil {
                // 启动全扫或标准铺满/平铺几何（新建满高窗口、放大落位、分屏）第一眼立即让位，不让窗口先铺满到底再跳短；
                // 仅因高度过半伸进占位的普通大窗保留 70ms 二次确认，避开缩放动画中间帧。
                candidates[key] = Candidate(frame: current.frame, firstSeen: immediate ? time - 1 : time)
                if !immediate { continue }
            }
            if let candidate = candidates[key] {
                guard time - candidate.firstSeen >= 0.07, time >= candidate.retryAt else {
                    continue
                }
                let number = DockFloatingAvoidance.windowNumber(window)
                let previous = number.flatMap { settledFrames[$0] }
                guard let applied = write(adjustment.frame, to: window, expected: current.frame, process: process,
                                          primaryHeight: request.primaryHeight, lease: lease, deadline: deadline) else { continue }
                guard !DockWorkAreaGeometry.approximatelyEqual(applied, current.frame) else {
                    // 新窗首帧刚创建时可能尚未处理改尺寸，首次失败 80ms 后即重试；之后隔 1 秒，连续三次后冷却 30 秒。
                    candidates[key]?.failures += 1
                    let failures = candidates[key]?.failures ?? 1
                    candidates[key]?.retryAt = time + (failures == 1 ? 0.08 : DockWorkAreaGeometry.retryDelay(after: failures))
                    if failures == 3 { note(process.pid, "让位连续三次没生效，改为每30秒重试") }
                    continue
                }
                records[key] = Record(window: window, process: process, original: current.frame, lastApplied: applied,
                                      revision: request.revision, number: number, appliedAt: ProcessInfo.processInfo.systemUptime,
                                      previous: previous)
                candidates[key] = nil
                counts.adjustmentCount += 1
            }
        }
        // 只清理本次完整列出的应用，不能把未轮询的其他应用恢复资格误删。
        // 全屏的屏上，桌面窗口不在这份列表里，不等于关了，接管记录要留着。
        if permitted(lease, deadline: deadline), windows.count <= 32 {
            for key in Array(records.keys) where key.hasPrefix(prefix) && !visibleKeys.contains(key)
                && !(records[key].map { request.isPaused($0.lastApplied) } ?? false) { records[key] = nil }
            candidates = candidates.filter { !$0.key.hasPrefix(prefix) || visibleKeys.contains($0.key) }
            released = released.filter { !$0.hasPrefix(prefix) || visibleKeys.contains($0) }
            snappedBack = snappedBack.filter { !$0.hasPrefix(prefix) || visibleKeys.contains($0) }
        }
    }

    /// 窗口离开眼前的桌面再回来，系统可能换一个新句柄，窗口编号不变：把原来的接管记录接过来，退出时才还原得了。
    private func adoptRecord(for window: AXUIElement, key: String, prefix: String) {
        guard records.keys.contains(where: { $0.hasPrefix(prefix) }), let number = DockFloatingAvoidance.windowNumber(window),
              let old = records.first(where: { $0.key.hasPrefix(prefix) && $0.value.number == number }) else { return }
        records[old.key] = nil
        records[key] = old.value
        records[key]?.window = window
    }

    /// 按优先级分三池：待第二眼确认的、窗口正伸进应用栏的、其余已接管的；每池按进程号排序供轮换。
    private func backgroundPools(for request: DockWorkAreaRequest, visibleFrames: [pid_t: [CGRect]]) -> [[DockWorkAreaProcess]] {
        let zones = request.activeZones
        guard !zones.isEmpty else { return [] }
        let managed = Set(records.values.map { $0.process.pid })
        let pending = Set(candidates.filter { !$0.value.coolingDown }.keys.compactMap { pid_t($0.prefix { $0 != ":" }) })
        var intruding = Set<pid_t>()
        let priorityPIDs = Set(request.priorityProcesses.map(\.pid))
        let eligible = request.regularProcesses.filter { process in
            guard process.pid != request.front?.pid, !priorityPIDs.contains(process.pid), process.isValid,
                  let frames = visibleFrames[process.pid] else { return false }
            if frames.contains(where: { DockWorkAreaGeometry.adjustedFrame($0, zones: zones, allowIntruding: true) != nil }) {
                intruding.insert(process.pid)
            }
            return managed.contains(process.pid) || intruding.contains(process.pid)
        }.sorted { $0.pid < $1.pid }
        // 只因已有接管记录入选的程序窗口已让好位置；若与它们平均轮换，待确认的第二眼会被挤到 4 秒兜底之后，
        // 非前台程序自己放大的窗口迟迟收不回。先轮已看过一次待确认的，再轮窗口正伸进应用栏的。
        return [eligible.filter { pending.contains($0.pid) }, eligible.filter { intruding.contains($0.pid) }, eligible]
    }

    /// 顺带记下不需要让位的窗口停稳的尺寸：每轮都会读整张列表，放大前不管是不是前台、有没有被扫描都能记到。
    private func visibleWindowFrames(for request: DockWorkAreaRequest) -> [pid_t: [CGRect]] {
        let zones = request.activeZones
        // 窗口列表向子进程现要（见 WindowFeed）：在本进程读会占住窗口服务连接锁，让主线程提交界面干等。
        let windows = WindowListFeed.shared.windows()
        var result: [pid_t: [CGRect]] = [:]
        let time = ProcessInfo.processInfo.systemUptime
        var seen = Set<CGWindowID>()
        let applied = Dictionary(records.values.compactMap { record in record.number.map { ($0, record.lastApplied) } }) { first, _ in first }
        for item in windows {
            let bounds = item.bounds, pid = item.owner, number = item.number
            guard item.layer == 0, item.alpha > 0, bounds.width >= 280, bounds.height >= 160 else { continue }
            // 不读取窗口名；后台接管必须能与本轮公开的 onscreen 几何匹配。
            let frame = CGRect(x: bounds.minX, y: request.primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height)
            result[pid, default: []].append(frame)
            // 全屏时的尺寸不是放大前的尺寸，不记。
            guard !request.isPaused(frame), DockWorkAreaGeometry.adjustedFrame(frame, zones: zones, allowIntruding: true) == nil,
                  !(applied[number].map { DockWorkAreaGeometry.approximatelyEqual($0, frame) } ?? false) else { continue }
            seen.insert(number)
            if let last = unsettledFrames[number], DockWorkAreaGeometry.approximatelyEqual(last.frame, frame) {
                if time - last.firstSeen >= 0.12 { settledFrames[number] = frame }
            } else {
                unsettledFrames[number] = Candidate(frame: frame, firstSeen: time)
            }
        }
        // 铺满或伸进应用栏的窗口保留放大前的尺寸；关掉或不在屏上的窗口不再保留。
        let onScreen = Set(windows.map(\.number))
        settledFrames = settledFrames.filter { onScreen.contains($0.key) }
        unsettledFrames = unsettledFrames.filter { seen.contains($0.key) }
        return result
    }

    /// 启动前已处于满屏、不知道原小窗尺寸的窗口，在用户点击标题栏还原时退回应用栏上方的居中常规尺寸。
    private func unzoomFallbackFrame(for original: CGRect, zones: [DockWorkAreaZone]) -> CGRect? {
        guard let zone = zones.max(by: { $0.screenFrame.intersection(original).width * $0.screenFrame.intersection(original).height
                                       < $1.screenFrame.intersection(original).width * $1.screenFrame.intersection(original).height }),
              original.width >= zone.usableFrame.width * 0.9 else { return nil }
        var safe = zone.usableFrame
        switch zone.position {
        case .bottom:
            let top = safe.maxY
            safe.origin.y = max(safe.minY, zone.reservedFrame.maxY)
            safe.size.height = max(200, top - safe.origin.y)
        case .left:
            let right = safe.maxX
            safe.origin.x = max(safe.minX, zone.reservedFrame.maxX)
            safe.size.width = max(320, right - safe.origin.x)
        case .right:
            safe.size.width = max(320, min(safe.maxX, zone.reservedFrame.minX) - safe.minX)
        }
        let width = (max(640, safe.width * 0.72)).rounded()
        let height = (max(440, safe.height * 0.80)).rounded()
        guard width < safe.width - 20, height < safe.height - 20 else { return nil }
        return CGRect(x: (safe.minX + (safe.width - width) * 0.5).rounded(),
                      y: (safe.minY + (safe.height - height) * 0.5).rounded(),
                      width: width, height: height)
    }

    func restoreAll(primaryHeight: CGFloat, pointerIsReleased: Bool) -> DockWorkAreaReport {
        let deadline = ProcessInfo.processInfo.systemUptime + 1.6
        let lease = DockWorkAreaLease()
        if pointerIsReleased, AXIsProcessTrusted() {
            for record in records.values {
                guard permitted(lease, deadline: deadline) else { break }
                guard record.process.isValid,
                      let current = state(of: record.window, primaryHeight: primaryHeight), current.eligible,
                      DockWorkAreaGeometry.restoreFrame(original: record.original, lastApplied: record.lastApplied, current: current.frame) != nil,
                      let applied = write(record.original, to: record.window, expected: current.frame, process: record.process,
                                          primaryHeight: primaryHeight, lease: lease, deadline: deadline),
                      DockWorkAreaGeometry.approximatelyEqual(applied, record.original) else { counts.skippedCount += 1; continue }
                counts.restorationCount += 1
            }
        }
        records.removeAll(); candidates.removeAll(); lastBackgroundPID = nil
        settledFrames.removeAll(); unsettledFrames.removeAll()
        return report()
    }

    private func report() -> DockWorkAreaReport {
        var result = counts
        result.managedWindowCount = records.count
        return result
    }

    private func permitted(_ lease: DockWorkAreaLease, deadline: TimeInterval) -> Bool {
        lease.isValid && !Task.isCancelled && ProcessInfo.processInfo.systemUptime < deadline
    }

    private func state(of window: AXUIElement, primaryHeight: CGFloat) -> WindowState? {
        AXUIElementSetMessagingTimeout(window, timeout)
        let names = [kAXPositionAttribute, kAXSizeAttribute, kAXRoleAttribute, kAXSubroleAttribute,
                     kAXMinimizedAttribute, "AXFullScreen", kAXModalAttribute] as CFArray
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(window, names, [], &raw) == .success,
              let values = raw as? [Any], values.count == 7,
              let position = point(values[0]), let size = size(values[1]), size.width > 1, size.height > 1 else { return nil }
        let frame = CGRect(x: position.x, y: primaryHeight - position.y - size.height, width: size.width, height: size.height)
        let roleFits = (values[2] as? String) == kAXWindowRole && (values[3] as? String) == kAXStandardWindowSubrole
        let active = (values[4] as? Bool) != true && (values[5] as? Bool) != true && (values[6] as? Bool) != true
        // 先按几何和角色筛选；对普通小窗查两次 Settable 会耗尽后台扫描预算。
        return WindowState(frame: frame, eligible: roleFits && active)
    }

    private func write(_ target: CGRect, to window: AXUIElement, expected: CGRect, process: DockWorkAreaProcess,
                       primaryHeight: CGFloat, lease: DockWorkAreaLease, deadline: TimeInterval) -> CGRect? {
        // 连续读取后用户仍可能开始拖动，因此每次实际写入前再次检查公开按键状态。
        guard permitted(lease, deadline: deadline), process.isValid,
              pointerIsReleased,
              let before = state(of: window, primaryHeight: primaryHeight), before.eligible,
              DockWorkAreaGeometry.approximatelyEqual(before.frame, expected) else { return nil }
        var targetSize = target.size
        var targetPosition = CGPoint(x: target.minX, y: primaryHeight - target.maxY)
        guard let sizeValue = AXValueCreate(.cgSize, &targetSize), let positionValue = AXValueCreate(.cgPoint, &targetPosition) else { return nil }
        var observed = before.frame
        // 每一步回读后重新计算：有些 App 收短时会居中窗口，第二步要按真实左上角补齐位置。
        // 每轮最多两次写入，余下差额交给后续轮次，避免窗口约束反复触发时在一轮里较劲。
        for _ in 0..<2 {
            guard let step = DockWorkAreaGeometry.writeSteps(from: observed, to: target).first else { break }
            let (name, value) = step == .size
                ? (kAXSizeAttribute as CFString, sizeValue) : (kAXPositionAttribute as CFString, positionValue)
            guard permitted(lease, deadline: deadline), process.isValid, pointerIsReleased else { break }
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(window, name, &settable) == .success, settable.boolValue else { break }
            guard permitted(lease, deadline: deadline), process.isValid, pointerIsReleased else { break }
            let status = AXUIElementSetAttributeValue(window, name, value)
            guard status == .success || status == .cannotComplete,
                  let current = state(of: window, primaryHeight: primaryHeight), current.eligible else { break }
            let changed = !DockWorkAreaGeometry.approximatelyEqual(current.frame, observed, tolerance: 0.5)
            observed = current.frame
            guard changed else { break }
        }
        // 约束尺寸或布局取消可能只完成一部分；必须记录真实结果才有条件恢复的依据。
        let after = state(of: window, primaryHeight: primaryHeight)?.frame
        // 读取失败或用户开始拖动时不能推算成功，更不能把推算尺寸作为退出时恢复窗口的依据。
        return lease.isValid && pointerIsReleased ? after : nil
    }

    private var pointerIsReleased: Bool {
        [CGMouseButton.left, .right, .center].allSatisfy { !CGEventSource.buttonState(.combinedSessionState, button: $0) }
    }

    private func point(_ raw: Any) -> CGPoint? {
        let object = raw as AnyObject
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        var result = CGPoint.zero
        guard AXValueGetType(value) == .cgPoint, AXValueGetValue(value, .cgPoint, &result) else { return nil }
        return result
    }

    private func size(_ raw: Any) -> CGSize? {
        let object = raw as AnyObject
        guard CFGetTypeID(object) == AXValueGetTypeID() else { return nil }
        let value = object as! AXValue
        var result = CGSize.zero
        guard AXValueGetType(value) == .cgSize, AXValueGetValue(value, .cgSize, &result) else { return nil }
        return result
    }
}

/// 兼容工作区：通过公开 AX 调整符合条件的填充/平铺窗口；系统真正的 visibleFrame 保持不变。
@MainActor
final class DockWorkAreaService {
    var onEvent: ((DockWorkAreaEvent) -> Void)?
    private(set) var lastReport = DockWorkAreaReport()
    private let reader = DockWorkAreaReader()
    private var areas: [DockReservedArea] = []
    private var pausedDisplays = Set<String>()
    private var needsSweep = false
    private var revision: UInt64 = 0
    private var enabled = false
    private var observers: [NSObjectProtocol] = []
    private var clickMonitors: [Any] = []
    private var mouseDownState: (time: TimeInterval, point: CGPoint)?
    private var lastStationaryClickTime: TimeInterval = 0
    private var lastStationaryClickPoint: CGPoint = .zero
    private var timer: Timer?
    private var settleTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var mouseReleaseTask: Task<Void, Never>?
    private var regularProcesses: [pid_t: DockWorkAreaProcess] = [:]
    private var pendingPriorityPIDs = Set<pid_t>()
    private var frontProcess: DockWorkAreaProcess?
    private var workTask: Task<Void, Never>?
    private var lease: DockWorkAreaLease?
    private var needsPass = false
    private var startupPassesRemaining = 0

    func start() {
        guard !enabled else { return }
        enabled = true
        // 启动、150ms、300ms 三轮做全量扫描：DockApex 之前启动的 App 一次性收完，不靠后台逐进程轮换。
        startupPassesRemaining = 3
        for app in NSWorkspace.shared.runningApplications { updateProcess(app) }
        if let app = NSWorkspace.shared.frontmostApplication { frontProcess = regularProcesses[app.processIdentifier] }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            let invalidatesGeometry = name != NSWorkspace.didActivateApplicationNotification
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                let terminated = name == NSWorkspace.didTerminateApplicationNotification
                let activated = name == NSWorkspace.didActivateApplicationNotification
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let pid {
                        if terminated { self.regularProcesses[pid] = nil }
                        else if let app = NSRunningApplication(processIdentifier: pid) { self.updateProcess(app) }
                        if activated || self.frontProcess?.pid == pid { self.frontProcess = self.regularProcesses[pid] }
                        if terminated, self.frontProcess?.pid == pid { self.frontProcess = nil }
                    }
                    // 激活其他应用不会改变保留区；反复撤销正在进行的后台扫描会造成饥饿。
                    if invalidatesGeometry { self.invalidatePass() }
                    self.requestWindowUpdate()
                }
            })
        }
        // 记录原地点击位置（排除拖拽窗口贴边手势），用于区分“标题栏点击还原”和“分屏快捷键/贴边最大化”。
        if let downMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown, handler: { [weak self] _ in
            let point = NSEvent.mouseLocation
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in self?.mouseDownState = (now, point) }
        }) { clickMonitors.append(downMonitor) }
        if let upMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp, handler: { [weak self] _ in
            let point = NSEvent.mouseLocation
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self, let down = self.mouseDownState else { return }
                self.mouseDownState = nil
                if now - down.time <= 0.35, hypot(point.x - down.point.x, point.y - down.point.y) <= 8 {
                    self.lastStationaryClickTime = now
                    self.lastStationaryClickPoint = point
                }
            }
        }) { clickMonitors.append(upMonitor) }
        // AX 窗口事件负责即时处理；低频兜底只服务不发送窗口通知的应用。
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.requestPass() } }
        timer.tolerance = 0.4; self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        requestWindowUpdate()
    }

    /// areas 传平时的占位；pausedDisplays 是其中正在显示全屏的屏。进全屏时若把占位当成没有，桌面上的窗口会被放回铺满，
    /// 切回来又要重新收短，看着就是窗口被顶上去一次。
    func update(_ areas: [DockReservedArea], pausedDisplays: Set<String> = []) {
        guard self.areas != areas || self.pausedDisplays != pausedDisplays else { return }
        if self.areas != areas { self.areas = areas; revision &+= 1 }
        if !self.pausedDisplays.isSubset(of: pausedDisplays) { needsSweep = true }
        self.pausedDisplays = pausedDisplays
        invalidatePass(); requestWindowUpdate()
    }

    /// 标准铺满/平铺第一眼即收短；跟随窗口事件并优先扫描触发事件的进程，不在主线程反复枚举 LaunchServices。
    func requestWindowUpdate(priorityPIDs: Set<pid_t> = []) {
        guard enabled else { return }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for pid in priorityPIDs where pid > 0 && pid != selfPID {
            if regularProcesses[pid] == nil, let app = NSRunningApplication(processIdentifier: pid) {
                updateProcess(app)
            }
            if regularProcesses[pid] != nil { pendingPriorityPIDs.insert(pid) }
        }
        requestPass()
        settleTask?.cancel()
        // 事件后 25、55、110 毫秒快速复核：若系统平铺或缩放动画尾帧把窗口写回底边，约一帧内立即收回。
        settleTask = Task { @MainActor [weak self] in
            for delay in [25, 30, 55] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.enabled, !Task.isCancelled else { return }
                self.requestPass()
            }
            self?.settleTask = nil
        }
    }

    private func updateProcess(_ app: NSRunningApplication) {
        let pid = app.processIdentifier
        guard pid != ProcessInfo.processInfo.processIdentifier, !app.isTerminated, !app.isHidden,
              app.activationPolicy == .regular else { regularProcesses[pid] = nil; return }
        regularProcesses[pid] = DockWorkAreaProcess.capture(pid)
    }

    /// 恢复在后台有界执行。退出方应 await 返回，或在 completion 后回复 terminateLater。
    func stopAndRestore() async {
        enabled = false
        timer?.invalidate(); timer = nil
        settleTask?.cancel(); settleTask = nil
        retryTask?.cancel(); retryTask = nil
        mouseReleaseTask?.cancel(); mouseReleaseTask = nil
        regularProcesses.removeAll(); pendingPriorityPIDs.removeAll(); frontProcess = nil
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
        for monitor in clickMonitors { NSEvent.removeMonitor(monitor) }
        clickMonitors.removeAll(); mouseDownState = nil
        invalidatePass(); needsPass = false
        // 菜单选择退出时保留短暂的鼠标释放机会，仍按住拖动则放弃调整，不争抢用户手势。
        for _ in 0..<5 where NSEvent.pressedMouseButtons != 0 { try? await Task.sleep(for: .milliseconds(50)) }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let result = await reader.restoreAll(primaryHeight: primaryHeight, pointerIsReleased: NSEvent.pressedMouseButtons == 0)
        publish(result)
    }

    /// 应用栏占位区（左下原点）；窗口避让与悬浮条避让共用。
    static func zones(for areas: [DockReservedArea]) -> [DockWorkAreaZone] {
        let screens = NSScreen.screens
        return areas.map { area in
            let screen = screens.first { DockDisplayDescriptor.uuid(for: $0) == area.displayUUID }
            return DockWorkAreaZone(displayUUID: area.displayUUID, screenFrame: area.screenFrame,
                                    usableFrame: DockWorkAreaGeometry.normalizedUsableFrame(screenFrame: area.screenFrame,
                                        reportedVisibleFrame: screen?.visibleFrame ?? area.screenFrame),
                                    reservedFrame: area.reservedFrame, position: area.position,
                                    reportedVisibleFrame: screen?.visibleFrame)
        }
    }

    private func invalidatePass() { lease?.cancel(); workTask?.cancel(); if workTask != nil { needsPass = true } }

    private func requestPass() {
        guard enabled, !areas.isEmpty || lastReport.managedWindowCount > 0 else { return }
        if NSEvent.pressedMouseButtons != 0 {
            scheduleMouseReleasePass()
            return
        }
        mouseReleaseTask?.cancel(); mouseReleaseTask = nil
        if let app = NSWorkspace.shared.frontmostApplication {
            updateProcess(app)
            frontProcess = regularProcesses[app.processIdentifier]
        }
        guard workTask == nil else { needsPass = true; return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let zones = Self.zones(for: areas)
        let front = frontProcess
        let priority = pendingPriorityPIDs.compactMap { regularProcesses[$0] }
        pendingPriorityPIDs.removeAll()
        let regular = Array(regularProcesses.values)
        let fullScan = startupPassesRemaining > 0
        if fullScan { startupPassesRemaining -= 1 }
        let request = DockWorkAreaRequest(zones: zones, primaryHeight: primaryHeight, revision: revision,
            front: front, priorityProcesses: priority, regularProcesses: regular,
            lastStationaryClickTime: lastStationaryClickTime, lastStationaryClickPoint: lastStationaryClickPoint,
            fullScan: fullScan, pausedDisplays: pausedDisplays, sweepsAll: needsSweep)
        needsSweep = false
        let lease = DockWorkAreaLease(); self.lease = lease
        workTask = Task { [weak self, reader] in
            let result = await reader.synchronize(request, lease: lease)
            let events = await reader.takeEvents()
            let retry = await reader.nextRetry()
            guard let self else { return }
            for event in events { onEvent?(event) }
            if let retry { scheduleRetry(at: retry) }
            workTask = nil; self.lease = nil
            if !lease.isValid, request.sweepsAll { needsSweep = true }
            if lease.isValid, enabled { publish(result) }
            if needsPass { needsPass = false; requestPass() }
        }
    }

    private func scheduleMouseReleasePass() {
        guard mouseReleaseTask == nil else { return }
        mouseReleaseTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
                guard let self, self.enabled else { return }
                if NSEvent.pressedMouseButtons == 0 {
                    self.mouseReleaseTask = nil
                    self.requestWindowUpdate()
                    return
                }
            }
        }
    }

    private func scheduleRetry(at time: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, time - ProcessInfo.processInfo.systemUptime) + 0.01)) } catch { return }
            self?.retryTask = nil
            self?.requestPass()
        }
    }

    private func publish(_ result: DockWorkAreaReport) {
        guard result != lastReport else { return }
        lastReport = result
    }
}
