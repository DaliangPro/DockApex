import AppKit

/// 活动提示的离屏检查：时间、指针、铃声都是假的，窗口在屏幕外；下载进度用自己公布的假进度，不联网、不碰“下载”文件夹。
@main
@MainActor
struct DockNoticeChecks {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
        func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        let icon = CGRect(x: -20_000, y: -20_000, width: 37, height: 37), visible = CGRect(x: -21_000, y: -20_100, width: 2000, height: 1200)
        var time: TimeInterval = 0, pointer = CGPoint.zero
        enum Place { case blocked, wait, ready }
        var place = Place.ready, holds: [Bool] = [], opened: [DockNotice] = []
        let controller = DockNoticeController(host: .init(
            spot: { id in
                switch place {
                case .blocked: .blocked
                case .wait: .wait
                case .ready: .ready(anchor: icon, site: DockGrowthSite(surface: nil, id: id), position: .bottom, visible: visible)
                }
            }, claim: { _ in }, visibility: { holds.append($0) }, open: { opened.append($0) }))
        controller.now = { time }; controller.pointer = { pointer }
        func at(_ value: TimeInterval) { time = value; controller.tick() }
        func window() -> NSWindow? { NSApp.windows.first { $0.title == "DockApex · 提示" } }
        func view(_ root: NSView?) -> DockNoticeView? { root as? DockNoticeView ?? root?.subviews.lazy.compactMap { view($0) }.first }
        let file = DownloadedFile(url: URL(fileURLWithPath: "/示例/合同.pdf"), bytes: 2_000_000, isFetched: true)
        let download = DockNotice.download([file], anchorID: "module:篮"), timer = DockNotice.timer(length: 1500, anchorID: "module:钟")

        controller.add(download)
        check(controller.shown == download && holds == [true] && window()?.isVisible == true, "下载完成弹出，应用栏保持显示")
        at(3.9); check(controller.shown != nil, "不到四秒不收")
        pointer = CGPoint(x: window()!.frame.midX, y: window()!.frame.midY)
        at(4.5); at(20); check(controller.shown != nil, "指针停在上面不收")
        pointer = .zero; at(20.5); check(controller.shown != nil, "移开再留一会儿")
        at(22); check(controller.shown == nil && holds == [true, false], "随后收回，放开应用栏")

        // 点一下。
        time = 30; controller.add(download)
        check(view(window()?.contentView)?.accessibilityPerformPress() == true && opened == [download] && controller.shown == nil, "点一下打开并收回")

        // 开着面板时不弹；应用栏藏着时先叫出来。
        time = 40; place = .blocked; holds = []; controller.add(download)
        check(controller.shown == nil && holds.isEmpty, "开着面板时不弹")
        place = .ready; at(41); check(controller.shown == nil, "过后也不补弹")
        place = .wait; controller.add(download); check(controller.shown == nil && holds == [true], "应用栏藏着时先叫出来")
        place = .ready; at(41.5); check(controller.shown == download, "出来了再长出")
        controller.interrupt(); check(controller.shown == nil && holds == [true, false], "应用栏要让位时马上收起")
        time = 50; place = .wait; holds = []; controller.add(download); at(53); check(controller.shown == nil && holds == [true, false], "一直不出来就算了")

        time = 55; holds = []; controller.add(download); controller.remove(download.id)
        time = 58; controller.add(download); at(58.5); place = .ready; at(59)
        check(controller.shown == download, "上一条等到一半撤掉，不影响下一条的等待时间")
        controller.remove(download.id)

        // 响铃的等到能弹再弹，停了就收。
        time = 60; place = .blocked; controller.add(timer); at(70); check(controller.shown == nil, "全屏时响铃的先等着")
        place = .ready; at(71); at(100); check(controller.shown == timer, "能弹时长出来，一直挂着")
        controller.remove(timer.id); check(controller.shown == nil, "铃声停了就收回")

        // 设置里的“测试”：一直挂着，点它只收起，设置里的“停止”跟着变。
        var previews: [Bool] = []; controller.onPreviewChange = { previews.append($0) }
        let preview = DockNotice.agent(AgentFinish(["source": "claude", "name": "Claude", "host": "x", "title": "测试提示"])!,
                                       application: URL(fileURLWithPath: "/System/Applications/Notes.app"), anchorID: "a", isPreview: true)
        at(110); controller.add(preview); at(400); check(controller.shown == preview && previews == [true], "测试的小条一直挂着")
        controller.remove { $0.isPreview }; controller.add(preview); check(controller.shown == nil, "再点一次先收回")
        at(401); check(controller.shown == preview && previews.last == true, "随后重新长出来")
        controller.remove { $0.isPreview }; check(controller.shown == nil && previews.last == false, "点“停止”收起")

        // 计时器的铃声和提示。
        var clock = Date(timeIntervalSince1970: 1_000_000), rings: [Bool] = [], notices: [TimeInterval?] = []
        var module = ShelfModule(kind: "timer", span: 1); module.seconds = 60
        let widget = TimerWidget(module: module)
        widget.now = { clock }; widget.ring = { rings.append($0) }; widget.onRing = { notices.append($0) }
        widget.toggle(); clock += 61; widget.tick()
        check(rings == [true] && notices == [60], "到点响铃并交出提示")
        widget.choose(.stopwatch); widget.stopRinging()
        check(rings == [true, false] && notices.count == 2 && notices[1] == nil && widget.countdown.phase == .ready && !widget.stopwatch.isRunning, "点停止只停铃，不误开秒表")
        widget.choose(.countdown); widget.toggle(); clock += 61; widget.tick(); widget.toggle()
        check(rings == [true, false, true, false] && notices.count == 4, "点图标停铃也收回提示")

        // 下载进度：自己公布一个假的。
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dockapex-notice-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.trashItem(at: folder, resultingItemURL: nil) }
        var values: [Double?] = []
        let watcher = DownloadProgressWatcher(folder: folder) { values.append($0) }
        func publish(_ kind: Progress.FileOperationKind) -> Progress {
            let progress = Progress(parent: nil, userInfo: nil)
            progress.kind = .file; progress.fileOperationKind = kind; progress.fileURL = folder.appendingPathComponent("示例.crdownload")
            progress.totalUnitCount = 100; progress.completedUnitCount = 50; progress.publish()
            return progress
        }
        let copying = publish(.copying); spin(1); check(values.isEmpty, "拷贝不算下载")
        copying.unpublish()
        let downloading = publish(.downloading); spin(1.2); check(values.last == .some(0.5), "显示下载进度")
        downloading.unpublish(); spin(0.8); check(values.last == .some(nil), "下完去掉进度")
        watcher.stop()

        controller.stop()
        print("通过 \(checks) 项")
        exit(0)
    }
}
