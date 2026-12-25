import AppKit
import ObjectiveC

/// 废纸篓面板打开时机的检查：清单由假的读取给出，不问访达；窗口不真的上屏，也不抢键盘。
@main
@MainActor
struct TrashPanelChecks {
    /// 假的访达：每次读要多久、交出几项，读了几次。
    final class Fake: @unchecked Sendable {
        private let lock = NSLock()
        private var state = (delay: 0.12, count: 98, asks: [Bool](), denied: false)
        func set(delay: Double, count: Int, denied: Bool = false) { lock.withLock { state = (delay, count, [], denied) } }
        var asks: [Bool] { lock.withLock { state.asks } }
        func read(_ asking: Bool) -> Result<[TrashContents.Entry], TrashContents.Failure> {
            let now = lock.withLock { () -> (Double, Int, Bool) in state.asks.append(asking); return (state.delay, state.count, state.denied) }
            Thread.sleep(forTimeInterval: now.0)
            if now.2, !asking { return .failure(.notPermitted) }
            return .success((0..<now.1).map { .init(url: URL(fileURLWithPath: "/假的废纸篓/文件 \($0).txt"), name: "文件 \($0).txt", trashed: Date(), directory: false) })
        }
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let nothing: @convention(block) (NSWindow, Any?) -> Void = { _, _ in }
        method_setImplementation(class_getInstanceMethod(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)))!, imp_implementationWithBlock(nothing))
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let fake = Fake()

        /// 新建一个面板控制器，返回它、右键一次的动作、展开时的列表高度（没展开过为空）。
        @MainActor final class Bench {
            var heights: [CGFloat] = []
            var openedAfter = 0.0
            let files = FileStackController(onVisibility: { _ in })
            var height: CGFloat {
                let content = NSApp.windows.last { $0.title == "DockApex · 废纸篓" }?.contentView
                content?.layoutSubtreeIfNeeded()
                func find(_ view: NSView) -> NSView? { view.identifier?.rawValue == "files-scroll" ? view : view.subviews.lazy.compactMap(find).first }
                return content.flatMap(find)?.frame.height ?? -1
            }
            var texts: [String] {
                func all(_ view: NSView) -> [String] { ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(all) }
                return NSApp.windows.last { $0.title == "DockApex · 废纸篓" }?.contentView.map(all) ?? []
            }
            func rightClick() {
                let start = ProcessInfo.processInfo.systemUptime
                files.whenTrashReady { [self] in
                    openedAfter = ProcessInfo.processInfo.systemUptime - start
                    files.showTrash(anchor: CGRect(x: 600, y: 10, width: 40, height: 40), position: .bottom, site: nil)
                    heights.append(files.isVisible ? height : 0)
                }
            }
        }
        func bench() -> Bench { let bench = Bench(); bench.files.readTrash = { fake.read($0) }; return bench }
        let full: CGFloat = 460 - 88

        // 指针先停上去，清单备好后右键：当场按完整高度弹出，之后不再变。
        fake.set(delay: 0.12, count: 98)
        var one = bench()
        one.files.hoverTrash(true); wait(0.4)
        check(fake.asks == [false], "停在图标上只在后台读一次，不弹授权询问")
        one.rightClick()
        check(one.heights == [full] && one.openedAfter < 0.02, "清单备好时应当场按完整高度弹出，实际 \(one.heights)")
        wait(0.4)
        check(one.height == full && one.texts.contains("98 项"), "核对后高度不变")
        one.rightClick(); check(!one.files.isVisible, "再右键一次收起")

        // 只是路过：不读。
        fake.set(delay: 0.12, count: 98); one = bench()
        one.files.hoverTrash(true); one.files.hoverTrash(false); wait(0.2)
        check(fake.asks.isEmpty, "指针路过不应读清单")

        // 没预读、直接右键：等到清单再弹，一次到位。
        one.rightClick(); check(one.heights.isEmpty, "清单没到之前不弹")
        wait(0.25)
        check(one.heights == [full] && one.openedAfter < 0.25, "清单一到就按完整高度弹出，实际 \(one.heights)")
        one.files.hide()

        // 停上去马上右键：等正在进行的那一次，不重复去问。
        fake.set(delay: 0.12, count: 98); one = bench()
        one.files.hoverTrash(true); wait(0.1); one.rightClick(); wait(0.06)
        check(fake.asks == [false], "正在读时应等它，不再另问一次")
        wait(0.2); check(one.heights == [full], "等到后一次弹到位"); one.files.hide()

        // 访达很慢：最多等 0.3 秒，先显示“正在读取…”，读到再撑开。
        fake.set(delay: 0.8, count: 98); one = bench()
        one.rightClick(); wait(0.45)
        check(one.heights.count == 1 && one.heights[0] < full && one.openedAfter < 0.4 && one.texts.contains("正在读取…"), "访达很慢时不能一直不弹")
        wait(0.6); check(one.height == full && fake.asks.count == 1, "读到后补上，不重复去问")
        one.files.hide()

        // 等清单时改点别处：不再弹出来。
        fake.set(delay: 0.12, count: 98); one = bench()
        one.rightClick(); one.files.hide(); wait(0.4)
        check(one.heights.isEmpty && !one.files.isVisible, "等待途中收起后不应再弹出")

        // 清空后不用旧清单。
        one.files.hoverTrash(true); wait(0.3); fake.set(delay: 0.05, count: 0)
        one.files.reloadTrash(); one.rightClick(); wait(0.2)
        check(one.heights.count == 1 && one.texts.contains("废纸篓是空的"), "清空后不能再列出旧文件"); one.files.hide()

        // 还没授权：预读不问，右键时才问。
        fake.set(delay: 0.02, count: 3, denied: true); one = bench()
        one.files.hoverTrash(true); wait(0.2); one.rightClick(); wait(0.2)
        check(fake.asks.prefix(2) == [false, true] && one.heights == [84], "没授权时右键才弹询问，实际 \(fake.asks) \(one.heights)")
        one.files.hide()
        print("废纸篓面板检查通过：\(checks) 项")
    }
}
