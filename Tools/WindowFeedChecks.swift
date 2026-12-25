import AppKit
import Darwin

/// 只读窗口元数据；暂停、结束的都是本检查自己创建的窗口列表子进程。不动用户窗口和系统偏好。
@main
struct WindowFeedChecks {
    @MainActor
    static func main() {
        if WindowFeed.runIfRequested() { return }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let feed = WindowListFeed.shared
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, reason); checks += 1 }
        func wait(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
            return condition()
        }
        // 最小化点按只能查被点应用：命中本应用或非普通窗口时必须没有结果，否则会在后台线程调用自己的界面而闪退。
        func window(_ number: CGWindowID, _ owner: pid_t, _ layer: Int, _ bounds: CGRect, alpha: Double = 1) -> WindowFeed.Window {
            .init(number: number, owner: owner, layer: layer, alpha: alpha, bounds: bounds)
        }
        let own: pid_t = 100, screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let list = [window(1, own, 25, CGRect(x: 900, y: 0, width: 40, height: 24)), window(2, 300, 24, CGRect(x: 0, y: 0, width: 1000, height: 24)),
                    window(3, 400, 3, CGRect(x: 0, y: 0, width: 1000, height: 800), alpha: 0), window(4, 200, 0, screen), window(5, 201, 0, screen)]
        func owner(_ x: CGFloat, _ y: CGFloat, _ number: CGWindowID = 0, _ windows: [WindowFeed.Window]? = nil) -> pid_t? {
            MinimizationClickTarget.owner(at: CGPoint(x: x, y: y), eventWindow: number, windows: windows ?? list, ownPID: own)
        }
        check(owner(910, 10, 1) == nil, "点在本应用的菜单栏图标上不得查询")
        check(owner(910, 10) == nil, "点在菜单栏上不得查询")
        check(owner(500, 400) == 200, "没有事件窗口编号时取最前面的可见窗口")
        check(owner(500, 400, 5) == 201, "有事件窗口编号时以它为准")
        check(owner(500, 400, 0, [window(1, own, 22, screen)]) == nil, "只有本应用窗口时不得查询")
        check(owner(5000, 400) == nil, "点在窗口外不得查询")

        // 直接检查协议：没有请求时不得定时扫描并推送窗口列表。
        let probe = Process(), input = Pipe(), output = Pipe()
        probe.executableURL = Bundle.main.executableURL
        probe.arguments = ["--window-feed"]
        probe.standardInput = input; probe.standardOutput = output
        do { try probe.run() } catch { preconditionFailure("无法启动协议检查：\(error)") }
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        check(poll(&descriptor, 1, 600) == 0, "空闲时不得输出心跳或窗口列表")
        input.fileHandleForWriting.write(Data("1\n".utf8))
        check(poll(&descriptor, 1, 2000) > 0, "收到请求后必须响应")
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
        check(count > 0 && String(decoding: bytes.prefix(max(0, count)), as: UTF8.self).hasPrefix("R1 "), "响应必须保留请求编号")
        try? input.fileHandleForWriting.close()
        check(wait(2) { !probe.isRunning }, "输入结束后协议子进程必须退出")
        try? output.fileHandleForReading.close()

        feed.start()
        check(wait(2) { feed.isRunning }, "按需列表服务必须启动")
        func request(_ timeout: TimeInterval = 0.5) -> [WindowFeed.Window] {
            let result = ResultBox()
            DispatchQueue.global(qos: .userInitiated).async { result.store(feed.windows(timeout: timeout)) }
            check(wait(3) { result.value != nil }, "窗口请求必须有界完成")
            return result.value ?? []
        }
        check(!request().isEmpty, "子进程必须按请求返回当下的窗口元数据")
        guard let child = feed.summary["pid"] as? pid_t, child > 0 else { preconditionFailure("没有自己的子进程") }
        check(kill(child, SIGSTOP) == 0, "只暂停本检查创建的子进程")
        check(!request(0.1).isEmpty, "子进程暂停时请求超时应退回本进程读取")
        check(kill(child, SIGCONT) == 0, "恢复本检查的子进程")
        check(!request().isEmpty, "恢复后应重新响应请求")
        check(kill(child, SIGTERM) == 0, "只结束本检查的子进程以验证重启")
        check(wait(3) { (feed.summary["restarts"] as? Int ?? 0) == 1 && feed.isRunning }, "意外退出后自动重启")
        check(!request().isEmpty, "替代子进程必须能够响应请求")
        let replacement = feed.summary["pid"] as? pid_t ?? 0
        feed.stop()
        check(wait(2) { kill(replacement, 0) != 0 }, "主进程停止后不得残留列表子进程")
        print("通过：窗口列表 \(checks) 项空闲、请求、超时、恢复和退出检查。")
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var windows: [WindowFeed.Window]?
        var value: [WindowFeed.Window]? { lock.withLock { windows } }
        func store(_ value: [WindowFeed.Window]) { lock.withLock { windows = value } }
    }
}
