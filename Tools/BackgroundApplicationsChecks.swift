import AppKit
import Darwin

/// “停止在后台运行”的真实检查：在临时目录自建一个小程序，它自己退出、留下一个辅助进程，核对能认出、菜单里有这一项、
/// 能结束干净，并且不会误伤别的 App。夹具不激活、没有窗口，只会在应用栏上短暂出现图标。不点确认框，不碰其他 App。
@main
@MainActor
enum BackgroundApplicationsChecks {
    static func main() async {
        switch CommandLine.arguments.dropFirst().first {
        case "--helper": sleep(40); return
        default: break
        }
        if Bundle.main.bundleIdentifier == fixtureID { runFixture(); return }
        do { try await check() } catch { print("检查失败：\(error)"); exit(1) }
    }

    private static let fixtureID = "io.daliang.dockfolders.background-fixture"

    private static func runFixture() {
        NSApplication.shared.setActivationPolicy(.regular)
        let helper = Process()
        helper.executableURL = Bundle.main.executableURL; helper.arguments = ["--helper"]
        try? helper.run()
        // 辅助进程沿用夹具的程序文件，先等它起来再退出。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { exit(0) }
        NSApplication.shared.run()
    }

    private struct Failure: Error, CustomStringConvertible { let description: String }

    private static func check() async throws {
        var passed = 0
        func expect(_ condition: Bool, _ message: String) throws {
            guard condition else { throw Failure(description: message) }
            passed += 1
        }
        func wait(_ seconds: Double, until condition: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { if condition() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
            return condition()
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dockfolders-background-\(getpid())")
        let bundle = root.appendingPathComponent("BackgroundFixture.app")
        let binary = bundle.appendingPathComponent("Contents/MacOS/BackgroundFixture")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: Bundle.main.executableURL!, to: binary)
        let info: [String: Any] = ["CFBundleIdentifier": fixtureID, "CFBundleName": "BackgroundFixture",
                                   "CFBundleExecutable": "BackgroundFixture", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("Contents/Info.plist"))

        let running = ShelfRunningApplications.shared, background = BackgroundApplications.shared
        var changes = 0
        background.onChange = { changes += 1 }
        running.onChange = { background.refresh() }
        let others = Set(running.regularReferences.map(\.path))

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false; configuration.addsToRecentItems = false
        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
        guard let reference = AppReference(url: bundle) else { throw Failure(description: "夹具应能建立引用") }
        try expect(await wait(3) { running.running(reference) != nil }, "夹具应能启动")
        try expect(background.entry(for: reference) == nil, "前台程序还在时不算后台运行")
        try expect(!ShelfAppActions.applicationMenu(reference).items.contains { $0.title == "停止在后台运行" }, "运行中不出现这一项")

        try expect(await wait(6) { background.entry(for: reference) != nil }, "退出后留下进程应认出后台运行")
        let entry = background.entry(for: reference)!
        try expect(running.running(reference) == nil, "此时前台程序应已退出")
        try expect(entry.processes.count == 1, "只应圈出一个残留进程，实际 \(entry.processes.count)")
        try expect(background.references.contains(reference), "栏上应保留它的图标")
        let titles = ShelfAppActions.applicationMenu(reference).items.filter { !$0.isSeparatorItem }.map(\.title)
        try expect(titles.suffix(2) == ["打开", "停止在后台运行"], "菜单末尾应是打开、停止在后台运行，实际 \(titles)")
        try expect(background.references.allSatisfy { running.running($0) == nil }, "运行中的 App 不得算后台运行")

        try expect(await BackgroundApplications.terminate(entry.processes), "残留进程应全部结束")
        try expect(await wait(2) { background.references.contains(reference) == false }, "结束后应自动撤掉，不用等别的事件")
        try expect(!ShelfAppActions.applicationMenu(reference).items.contains { $0.title == "停止在后台运行" }, "结束后不再出现这一项")
        try expect(changes == 2, "只应通知出现与消失各一次，实际 \(changes)")
        let left = Set(running.regularReferences.map(\.path))
        try expect(others.subtracting(left).isEmpty, "其他 App 不受影响，少了 \(others.subtracting(left))")

        let started = Date()
        for _ in 0..<50 { _ = BackgroundApplications.scan() }
        print("通过 \(passed) 项；读取一次平均 \(String(format: "%.2f", Date().timeIntervalSince(started) * 20)) ms；菜单：\(titles)")
        background.stop(); running.stop()
    }
}
