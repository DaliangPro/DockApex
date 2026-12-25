import AppKit

/// 问一家的结果：读到了，或者为什么没有。
enum AIUsageAnswer: Sendable {
    case reading(AIUsageReading)
    /// 没装，不显示这一家。
    case missing
    case failed(String)
}

/// 问各家自己的官方命令行用了多少。不碰登录信息，也不联网替它们查；结果只放在内存里。
/// Grok 的命令行眼下问不出用量，读它自己的运行日志里最近一次记下的数字。
enum AIUsageProbe {
    private static let home = NSHomeDirectory()
    /// 从图形界面启动时没有终端的 PATH，自己按常见位置找。
    private static let folders = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin", home + "/.claude/local"]
    private static func tool(_ name: String) -> String? {
        folders.map { $0 + "/" + name }.first(where: FileManager.default.isExecutableFile(atPath:))
    }

    static func ask(_ service: AIService) async -> AIUsageAnswer {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { continuation.resume(returning: answer(service)) }
        }
    }

    private static func answer(_ service: AIService) -> AIUsageAnswer {
        switch service {
        case .claude:
            guard let tool = tool("claude") else { return .missing }
            // 不载入用户自己的设置、钩子和工具，只问一句就走；/usage 不花额度。
            let output = run(tool, ["-p", "/usage", "--setting-sources", "project", "--settings", #"{"disableAllHooks":true}"#,
                                    "--strict-mcp-config", "--no-session-persistence"])
            guard var reading = AIUsageParser.claude(text(output), now: Date()) else { return .failed("在终端运行 claude auth login 登录后显示") }
            // 用量里不带套餐名，另问一句；回答里的账号信息不取。
            reading.plan = AIUsageParser.claudePlan(run(tool, ["auth", "status"], timeout: 10))
            return .reading(reading)
        case .codex:
            guard let tool = tool("codex") else { return .missing }
            let output = run(tool, ["app-server"], input: """
            {"method":"initialize","id":0,"params":{"clientInfo":{"name":"DockApex","title":"DockApex","version":"1"}}}
            {"method":"initialized","params":{}}
            {"method":"account/rateLimits/read","id":6}

            """, until: "\"id\":6,")
            return AIUsageParser.codex(text(output), now: Date()).map(AIUsageAnswer.reading) ?? .failed("没问到，请确认 Codex 命令行已登录")
        case .antigravity:
            guard let tool = tool("agy") else { return .missing }
            let output = run(tool, ["usage", "--json"], environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "1"])
            return AIUsageParser.antigravity(output, now: Date()).map(AIUsageAnswer.reading) ?? .failed("没问到，请确认 Antigravity 命令行已登录")
        case .grok:
            guard let log = tail(home + "/.grok/logs/unified.jsonl", bytes: 1_500_000) else { return .missing }
            return AIUsageParser.grok(log).map(AIUsageAnswer.reading) ?? .failed("用一次 Grok 命令行后显示")
        }
    }

    private static func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    private static func tail(_ path: String, bytes: UInt64) -> String? {
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(), (try? file.seek(toOffset: size > bytes ? size - bytes : 0)) != nil,
              let data = try? file.readToEnd() else { return nil }
        return text(data)
    }

    /// 收到的输出，由读取线程写、等待线程读。
    private final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private let done = DispatchSemaphore(value: 0)
        func append(_ chunk: Data, until marker: Data?) {
            lock.lock(); defer { lock.unlock() }
            data.append(chunk)
            // 等到带标记的那一行完整了为止。
            if let marker, let found = data.range(of: marker), data[found.upperBound...].contains(10) { done.signal() }
        }
        func finish() { done.signal() }
        func wait(_ seconds: TimeInterval) -> Data {
            _ = done.wait(timeout: .now() + seconds)
            lock.lock(); defer { lock.unlock() }
            return data
        }
    }

    /// 运行一条命令并取它的输出；给了 marker 时，读到带它的一行就收工。到点还没完就结束它。
    private static func run(_ tool: String, _ arguments: [String], environment extra: [String: String] = [:],
                            input: String? = nil, until marker: String? = nil, timeout: TimeInterval = 30) -> Data {
        let process = Process(), output = Pipe(), collected = Output()
        // 空目录：命令行会把所在的文件夹当成项目去读。
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DockApex-AIUsage", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        process.executableURL = URL(fileURLWithPath: tool); process.arguments = arguments; process.currentDirectoryURL = folder
        let own = ProcessInfo.processInfo.environment
        var environment = own.filter { ["HOME", "USER", "LOGNAME", "TMPDIR", "SHELL"].contains($0.key) || $0.key.lowercased().hasSuffix("_proxy") }
        environment["PATH"] = (folders + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]).joined(separator: ":")
        environment["LANG"] = "en_US.UTF-8"
        process.environment = environment.merging(extra) { $1 }
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        let source = input.map { _ in Pipe() }
        process.standardInput = source ?? FileHandle.nullDevice
        let mark = marker.map { Data($0.utf8) }
        output.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty { handle.readabilityHandler = nil; collected.finish() } else { collected.append(chunk, until: mark) }
        }
        do { try process.run() } catch { output.fileHandleForReading.readabilityHandler = nil; return Data() }
        if let writer = source?.fileHandleForWriting, let input {
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? writer.write(contentsOf: Data(input.utf8))
        }
        let data = collected.wait(timeout)
        output.fileHandleForReading.readabilityHandler = nil
        // 关掉输入，等着听命令的（Codex）自己退出；两秒还在就结束它。
        try? source?.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(marker == nil ? 0.2 : 2)
        while process.isRunning, Date() < deadline { usleep(50_000) }
        if process.isRunning {
            process.terminate()
            let last = Date().addingTimeInterval(2)
            while process.isRunning, Date() < last { usleep(50_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        return data
    }
}

/// 四家的用量：每 15 分钟问一次，展开面板时超过 2 分钟再问；问不到时留着上次的数字，直到它们过了恢复时间。
@MainActor
final class AIUsageStore {
    /// 栏上几个小组件共用一份，只问一遍；都移除了就停。
    static var shared: AIUsageStore {
        if let current { return current }
        let store = AIUsageStore(); current = store; return store
    }
    private static weak var current: AIUsageStore?
    private static let interval: TimeInterval = 15 * 60
    private(set) var readings: [AIService: AIUsageReading] = [:]
    /// 这一家为什么没有新数字。
    private(set) var problems: [AIService: String] = [:]
    private(set) var isRefreshing = false
    private(set) var updatedAt: Date?
    /// 有变化时逐个通知；返回 false 的已经不在了，去掉。
    private var listeners: [Int: () -> Bool] = [:]
    private var nextListener = 0
    private var startedAt = Date.distantPast
    private var timer: Timer?
    private let ask: @Sendable (AIService) async -> AIUsageAnswer

    init(ask: @escaping @Sendable (AIService) async -> AIUsageAnswer = AIUsageProbe.ask) {
        self.ask = ask
    }
    isolated deinit { timer?.invalidate() }

    /// 装了的几家，按固定顺序。
    var services: [AIService] { AIService.allCases.filter { readings[$0] != nil || problems[$0] != nil } }

    func listen(_ listener: @escaping () -> Bool) { listeners[nextListener] = listener; nextListener += 1 }
    private func changed() { for (key, listener) in listeners where !listener() { listeners[key] = nil } }

    func start() {
        guard timer == nil else { return }
        // 每分钟走一次：倒计时要跟着变，也看该不该再问。
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer.tolerance = 10
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        // 让开应用刚启动的那几秒。
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.refresh(olderThan: 60) }
    }

    private func tick() {
        // 屏幕睡着时没人看，不问。
        if CGDisplayIsAsleep(CGMainDisplayID()) == 0 { refresh(olderThan: Self.interval) }
        changed()
    }

    func refresh(olderThan age: TimeInterval = 0) {
        guard !isRefreshing, Date().timeIntervalSince(startedAt) > age else { return }
        startedAt = Date(); isRefreshing = true
        changed()
        let ask = ask
        Task { [weak self] in
            await withTaskGroup(of: (AIService, AIUsageAnswer).self) { group in
                for service in AIService.allCases { group.addTask { (service, await ask(service)) } }
                for await (service, answer) in group { self?.receive(answer, from: service) }
            }
            self?.finish()
        }
    }

    private func receive(_ answer: AIUsageAnswer, from service: AIService) {
        switch answer {
        case .reading(let reading): readings[service] = reading; problems[service] = nil
        case .failed(let reason): problems[service] = reason
        case .missing: readings[service] = nil; problems[service] = nil
        }
        changed()
    }

    private func finish() {
        isRefreshing = false; updatedAt = Date()
        changed()
    }
}
