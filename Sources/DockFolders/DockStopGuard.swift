import Darwin
import Foundation

struct DockStopGuardIdentity: Codable, Equatable, Sendable {
    let version: Int
    let processID: Int32
    let userID: UInt32
    let executablePath: String
    let startSeconds: UInt64
    let startMicroseconds: UInt64

    static let dockExecutable = "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"

    var isAllowedForCurrentUser: Bool {
        version == 1 && processID > 1 && userID == getuid() && executablePath == Self.dockExecutable
            && startSeconds > 0 && startMicroseconds < 1_000_000
    }

    static func captureDock(_ pid: Int32) -> (identity: Self, stopped: Bool)? {
        var info = proc_bsdinfo()
        let length = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, length) == length,
              info.pbi_uid == getuid() else { return nil }
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = bytes.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        let path = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard count > 0, path == dockExecutable else { return nil }
        let identity = Self(version: 1, processID: pid, userID: info.pbi_uid, executablePath: path,
                            startSeconds: UInt64(info.pbi_start_tvsec), startMicroseconds: UInt64(info.pbi_start_tvusec))
        return (identity, info.pbi_status == UInt32(SSTOP))
    }
}

enum DockStopGuardError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}

enum DockStopGuardProtocol {
    static let pollingMilliseconds: Int32 = 25
    static let sessionLeaseIncrement: TimeInterval = 1.6
    static let sessionMaximumContinuousPause: TimeInterval = 45.0
    static let sessionIdlePollMilliseconds: Int32 = 400

    /// 纯判定供离线核验；只有本助手确实暂停过的同身份 Dock 才能收到恢复信号。
    static func shouldResume(expected: DockStopGuardIdentity, actual: DockStopGuardIdentity?,
                             isStopped: Bool, ownsPause: Bool) -> Bool {
        expected.isAllowedForCurrentUser && actual == expected && isStopped && ownsPause
    }

    /// 调度中心期间的有界心跳续期：单次续期不超过 1.6 秒，连续暂停总时长硬上限 45 秒。
    static func nextSessionPauseDeadline(now: TimeInterval, pauseStartedAt: TimeInterval) -> TimeInterval? {
        let cap = pauseStartedAt + sessionMaximumContinuousPause
        guard now < cap - 0.02 else { return nil }
        return min(cap, now + sessionLeaseIncrement)
    }

    static func selfTest() throws -> String {
        var count = 0
        func check(_ value: Bool, _ message: String) throws {
            guard value else { throw DockStopGuardError.message("暂停恢复检查失败：\(message)") }
            count += 1
        }
        let token = DockStopGuardIdentity(version: 1, processID: 3456, userID: getuid(), executablePath: DockStopGuardIdentity.dockExecutable,
                                         startSeconds: 100, startMicroseconds: 123)
        try check(shouldResume(expected: token, actual: token, isStopped: true, ownsPause: true), "父退出或期限到达时恢复自己暂停的 Dock")
        try check(!shouldResume(expected: token, actual: nil, isStopped: true, ownsPause: true), "目标已退出不发送信号")
        try check(!shouldResume(expected: token, actual: token, isStopped: false, ownsPause: true), "正常运行目标不发送信号")
        try check(!shouldResume(expected: token, actual: token, isStopped: true, ownsPause: false), "没有暂停所有权不恢复其他暂停")
        let reused = DockStopGuardIdentity(version: 1, processID: token.processID, userID: token.userID, executablePath: token.executablePath,
                                          startSeconds: 101, startMicroseconds: 123)
        try check(!shouldResume(expected: token, actual: reused, isStopped: true, ownsPause: true), "PID 复用不发送信号")
        let otherUser = DockStopGuardIdentity(version: 1, processID: token.processID, userID: token.userID &+ 1, executablePath: token.executablePath,
                                             startSeconds: 100, startMicroseconds: 123)
        try check(!otherUser.isAllowedForCurrentUser && !shouldResume(expected: otherUser, actual: otherUser, isStopped: true, ownsPause: true), "拒绝其他用户")
        let otherPath = DockStopGuardIdentity(version: 1, processID: token.processID, userID: token.userID, executablePath: "/usr/bin/sleep",
                                             startSeconds: 100, startMicroseconds: 123)
        try check(!otherPath.isAllowedForCurrentUser && !shouldResume(expected: otherPath, actual: otherPath, isStopped: true, ownsPause: true), "拒绝非系统 Dock 可执行路径")
        let badVersion = DockStopGuardIdentity(version: 2, processID: token.processID, userID: token.userID, executablePath: token.executablePath,
                                              startSeconds: 100, startMicroseconds: 123)
        try check(!badVersion.isAllowedForCurrentUser, "拒绝未知协议")
        let encoded = try JSONEncoder().encode(token)
        try check(try JSONDecoder().decode(DockStopGuardIdentity.self, from: encoded) == token, "身份编码保留全部字段")
        try check(DockStopGuardIdentity.captureDock(getpid()) == nil, "本检查进程不能冒充系统 Dock")
        try check(nextSessionPauseDeadline(now: 10.0, pauseStartedAt: 10.0) == 11.6, "调度中心单次心跳租约不超 1.6 秒")
        try check(nextSessionPauseDeadline(now: 54.2, pauseStartedAt: 10.0) == 55.0, "调度中心续期严格受总上限截断")
        try check(nextSessionPauseDeadline(now: 55.0, pauseStartedAt: 10.0) == nil, "调度中心超过连续上限拒绝续期并强制恢复")
        return "Dock 暂停恢复离线检查 \(count) 项通过；没有暂停或恢复任何系统进程。"
    }
}

/// 调度中心期间抑制隐藏系统 Dock 上滑的预热驻留守护助手：
/// 空闲时 0% CPU 阻塞于管道；收到 'P' 在亚毫秒内暂停已核验身份的 Dock，收到 'K' 续期有界租约（单次 1.6s，总上限 45s），
/// 收到 'R' 立即恢复；一旦主进程崩溃、关闭管道或心跳超时，defer 无条件发送 SIGCONT 保证系统 Dock 绝不残留暂停。
enum DockSessionStopGuardHelper {
    static func run(encodedIdentity: String) throws {
        guard encodedIdentity.count < 4_096, let data = Data(base64Encoded: encodedIdentity),
              let expected = try? JSONDecoder().decode(DockStopGuardIdentity.self, from: data), expected.isAllowedForCurrentUser,
              let initial = DockStopGuardIdentity.captureDock(expected.processID), initial.identity == expected, !initial.stopped else {
            throw DockStopGuardError.message("Dock 会话守护身份校验失败，未建立通道。")
        }
        signal(SIGPIPE, SIG_IGN)
        let flags = fcntl(STDIN_FILENO, F_GETFL)
        guard flags >= 0, fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw DockStopGuardError.message("无法建立有界会话暂停通道。")
        }
        var ownsPause = false
        var pauseStartedAt: TimeInterval?
        var pauseDeadline: TimeInterval = 0

        func resumeOwnedIfNeeded() {
            guard ownsPause else { return }
            if let current = DockStopGuardIdentity.captureDock(expected.processID),
               DockStopGuardProtocol.shouldResume(expected: expected, actual: current.identity, isStopped: current.stopped, ownsPause: ownsPause) {
                _ = kill(expected.processID, SIGCONT)
            }
            ownsPause = false
            pauseStartedAt = nil
            pauseDeadline = 0
        }

        defer { resumeOwnedIfNeeded() }
        try FileHandle.standardOutput.write(contentsOf: Data("READY \(ProcessInfo.processInfo.systemUptime)\n".utf8))

        while true {
            guard let observed = DockStopGuardIdentity.captureDock(expected.processID), observed.identity == expected else {
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            if ownsPause {
                if !observed.stopped {
                    ownsPause = false
                    pauseStartedAt = nil
                    pauseDeadline = 0
                } else if now >= pauseDeadline {
                    resumeOwnedIfNeeded()
                }
            }

            let timeoutMs: Int32
            if ownsPause {
                let remaining = max(0, pauseDeadline - ProcessInfo.processInfo.systemUptime)
                timeoutMs = max(1, min(DockStopGuardProtocol.pollingMilliseconds, Int32(ceil(remaining * 1_000))))
            } else {
                timeoutMs = DockStopGuardProtocol.sessionIdlePollMilliseconds
            }

            var descriptor = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let polled = poll(&descriptor, 1, timeoutMs)
            if polled == 0 || (polled < 0 && errno == EINTR) { continue }
            guard polled > 0 else { return }

            var commands = [UInt8](repeating: 0, count: 64)
            var sawAnyByte = false
            while true {
                let count = commands.withUnsafeMutableBytes { read(STDIN_FILENO, $0.baseAddress, $0.count) }
                if count > 0 {
                    sawAnyByte = true
                    for byte in commands.prefix(count) {
                        let tick = ProcessInfo.processInfo.systemUptime
                        switch byte {
                        case 0x50: // 'P' - Pause
                            if !ownsPause {
                                guard let live = DockStopGuardIdentity.captureDock(expected.processID),
                                      live.identity == expected, !live.stopped else { return }
                                if kill(expected.processID, SIGSTOP) == 0 {
                                    ownsPause = true
                                    pauseStartedAt = tick
                                    pauseDeadline = tick + DockStopGuardProtocol.sessionLeaseIncrement
                                }
                            } else if let started = pauseStartedAt,
                                      let next = DockStopGuardProtocol.nextSessionPauseDeadline(now: tick, pauseStartedAt: started) {
                                pauseDeadline = next
                            }
                        case 0x4B: // 'K' - Keepalive
                            if ownsPause, let started = pauseStartedAt {
                                if let next = DockStopGuardProtocol.nextSessionPauseDeadline(now: tick, pauseStartedAt: started) {
                                    pauseDeadline = next
                                } else {
                                    resumeOwnedIfNeeded()
                                }
                            }
                        case 0x52: // 'R' - Resume
                            resumeOwnedIfNeeded()
                        case 0x51: // 'Q' - Quit & Resume
                            return
                        default:
                            break
                        }
                    }
                } else if count == 0 {
                    return
                } else if [EAGAIN, EWOULDBLOCK, EINTR].contains(errno) {
                    break
                } else {
                    return
                }
            }
            if !sawAnyByte, (descriptor.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                return
            }
        }
    }
}

/// 供后台高优先级 SkyLight 探针线程直接驱动的预热暂停守护通道，无需跨主线程等待即可在亚毫秒内拦下调度中心里的系统 Dock。
final class DockSessionStopGuard: @unchecked Sendable {
    let targetPID: pid_t
    let identity: DockStopGuardIdentity
    private let lock = NSLock()
    private let process: Process
    private let input: Pipe
    private let output: Pipe
    private var closed = false
    private var paused = false
    private var pauseStartedAt: TimeInterval = 0
    private var lastKeepAliveAt: TimeInterval = 0

    private init(identity: DockStopGuardIdentity, process: Process, input: Pipe, output: Pipe) {
        self.targetPID = identity.processID
        self.identity = identity
        self.process = process
        self.input = input
        self.output = output
    }

    static func arm(processID: pid_t,
                    helperURL: URL? = Bundle.main.url(forResource: "DockRestoreAgent", withExtension: nil)) throws -> DockSessionStopGuard {
        guard let captured = DockStopGuardIdentity.captureDock(processID), !captured.stopped,
              let helper = helperURL, FileManager.default.isExecutableFile(atPath: helper.path) else {
            throw DockStopGuardError.message("无法启动调度中心 Dock 暂停守护助手。")
        }
        let process = Process(), input = Pipe(), output = Pipe()
        let inputFD = input.fileHandleForWriting.fileDescriptor
        let outputFD = output.fileHandleForReading.fileDescriptor
        let readFlags = fcntl(outputFD, F_GETFL)
        guard fcntl(inputFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(inputFD, F_SETFD, FD_CLOEXEC) == 0, readFlags >= 0,
              fcntl(outputFD, F_SETFL, readFlags | O_NONBLOCK) == 0 else {
            throw DockStopGuardError.message("无法配置调度中心 Dock 守护管道。")
        }
        process.executableURL = helper
        process.arguments = ["--guard-dock-session", try JSONEncoder().encode(captured.identity).base64EncodedString()]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()

        let instance = DockSessionStopGuard(identity: captured.identity, process: process, input: input, output: output)
        do {
            try instance.waitForReady(timeout: 0.5)
            return instance
        } catch {
            instance.shutdownAndWaitForResume(timeout: 0.05)
            throw error
        }
    }

    var isAlive: Bool {
        lock.withLock { !closed && process.isRunning }
    }

    var isPaused: Bool {
        lock.withLock { paused && !closed && process.isRunning }
    }

    @discardableResult
    func pause(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            guard !closed, process.isRunning else {
                paused = false
                return false
            }
            if paused, now - pauseStartedAt >= DockStopGuardProtocol.sessionMaximumContinuousPause - 0.1 {
                _ = writeByte(0x52)
                paused = false
                return false
            }
            guard writeByte(0x50) else {
                paused = false
                return false
            }
            if !paused { pauseStartedAt = now }
            paused = true
            lastKeepAliveAt = now
            return true
        }
    }

    func keepAliveIfNeeded(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            guard paused, !closed, process.isRunning else { return }
            if now - pauseStartedAt >= DockStopGuardProtocol.sessionMaximumContinuousPause - 0.1 {
                _ = writeByte(0x52)
                paused = false
                return
            }
            guard now - lastKeepAliveAt >= 0.35 else { return }
            if writeByte(0x4B) {
                lastKeepAliveAt = now
            } else {
                paused = false
            }
        }
    }

    func resume() {
        lock.withLock {
            guard !closed else { return }
            if paused, process.isRunning {
                _ = writeByte(0x52)
            }
            paused = false
        }
    }

    func shutdownAndWaitForResume(timeout: TimeInterval = 0.12) {
        let pidToVerify: pid_t = lock.withLock {
            let wasPaused = paused
            paused = false
            if !closed {
                closed = true
                if process.isRunning { _ = writeByte(0x51) }
                try? input.fileHandleForWriting.close()
                try? output.fileHandleForReading.close()
            }
            return wasPaused ? targetPID : 0
        }
        guard pidToVerify > 1 else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard let current = DockStopGuardIdentity.captureDock(pidToVerify), current.identity == identity else { return }
            if !current.stopped { return }
            Thread.sleep(forTimeInterval: 0.003)
        }
    }

    private func writeByte(_ value: UInt8) -> Bool {
        var byte = value
        return write(input.fileHandleForWriting.fileDescriptor, &byte, 1) == 1
    }

    private func waitForReady(timeout: TimeInterval) throws {
        let until = ProcessInfo.processInfo.systemUptime + timeout
        let fd = output.fileHandleForReading.fileDescriptor
        var buffer = Data()
        while ProcessInfo.processInfo.systemUptime < until {
            if let newline = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[..<newline], as: UTF8.self)
                if line.hasPrefix("READY ") { return }
                break
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP | POLLERR), revents: 0)
            let status = poll(&descriptor, 1, 10)
            if status == 0 || (status < 0 && errno == EINTR) { continue }
            guard status > 0 else { break }
            var bytes = [UInt8](repeating: 0, count: 128)
            let count = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                buffer.append(contentsOf: bytes.prefix(count))
                if buffer.count > 256 { break }
            } else if count < 0 && [EAGAIN, EINTR].contains(errno) {
                continue
            } else {
                break
            }
        }
        throw DockStopGuardError.message("调度中心 Dock 暂停守护助手准备超时。")
    }
}
