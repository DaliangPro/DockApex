import AppKit

/// 投放区的离屏检查：指针、拖动内容都是假的，窗口在屏幕外，不碰真实收纳栏，也不打开隔空投送。
@main
@MainActor
struct DockDropZoneChecks {
    final class Drag: NSObject, NSDraggingInfo {
        var draggingDestinationWindow: NSWindow?
        var draggingSourceOperationMask: NSDragOperation = [.copy, .move]
        var draggingLocation = CGPoint.zero
        var draggedImageLocation = CGPoint.zero
        var draggedImage: NSImage?
        let draggingPasteboard: NSPasteboard
        var draggingSource: Any?
        var draggingSequenceNumber = 1
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight = NSSpringLoadingHighlight.none
        @MainActor init(_ pasteboard: NSPasteboard) { draggingPasteboard = pasteboard; super.init() }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                    searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
        func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        let bar = CGRect(x: -20_000, y: -20_000, width: 900, height: 400), shelf = "module:收纳栏"
        let icon = CGRect(x: bar.midX, y: bar.minY + 6, width: 37, height: 37)
        var hit: String?, busy = false, hasShelf = true
        var shown: [Bool] = [], drops: [(DockDropAction, [URL])] = []
        let controller = DockDropZoneController(host: .init(
            shelfID: { hasShelf ? shelf : nil },
            spot: { _, _ in DockDropZoneSpot(bar: bar, icon: icon, site: DockGrowthSite(surface: nil, id: shelf), isBusy: busy, hitID: hit) },
            claim: { _, _ in }, visibility: { shown.append($0) }, drop: { drops.append(($0, $1)) }))
        let file = URL(fileURLWithPath: "/示例/合同.pdf")
        controller.readPayload = { .init(urls: [URL(fileURLWithPath: "/示例/合同.pdf")], icons: [:]) }
        let point = CGPoint(x: bar.midX, y: bar.maxY + 60), away = CGPoint(x: bar.midX, y: bar.maxY + 300)
        func rest(_ point: CGPoint, _ seconds: Double) {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            while ProcessInfo.processInfo.systemUptime < end { controller.update(at: point, pressed: true); spin(0.02) }
        }

        rest(point, 0.2); check(!controller.isVisible, "停得不够久不弹")
        rest(point, 0.2); check(controller.isVisible && shown == [true], "停够了弹出，并让应用栏保持显示")
        rest(CGPoint(x: point.x, y: bar.maxY + 120), 0.05); check(controller.isVisible, "弹出后稍微出界仍留着")
        rest(away, 0.05); check(!controller.isVisible && shown == [true, false], "拖远了收回")
        rest(point, 0.4); check(controller.isVisible, "回来停住可以再弹")
        controller.update(at: point, pressed: false); check(!controller.isVisible, "没停在格子上松手就收回")

        hit = "app:示例"; rest(point, 0.45); check(!controller.isVisible, "正对着别的图标不弹")
        hit = shelf; rest(point, 0.4); check(controller.isVisible, "正对着收纳栏可以弹")
        controller.hide(animated: false)
        hit = nil; busy = true; rest(point, 0.45); check(!controller.isVisible, "正展开着菜单或面板时不弹")
        busy = false; hasShelf = false; rest(point, 0.45); check(!controller.isVisible, "栏上没有收纳栏不弹")
        hasShelf = true

        let app = URL(fileURLWithPath: "/Applications/Safari.app")
        check(!DockDropZoneController.accepts([app]), "App 不触发")
        check(!DockDropZoneController.accepts([file, app]), "文件里混着 App 不触发")
        check(!DockDropZoneController.accepts([TrashContents.folder.appendingPathComponent("旧稿.txt")]), "废纸篓里的不触发")
        check(DockDropZoneController.accepts([file]) && !DockDropZoneController.accepts([]), "普通文件触发，空的不触发")

        // 格子接收文件。
        let pasteboard = NSPasteboard(name: .init("io.daliang.dockfolders.drop-check-\(UUID().uuidString)"))
        pasteboard.clearContents(); pasteboard.writeObjects([file as NSURL])
        defer { pasteboard.releaseGlobally() }
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 400, height: 200), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = DockDropZoneView(frame: CGRect(origin: .zero, size: DockDropZoneLayout.size))
        window.contentView?.addSubview(view)
        view.onDrop = { drops.append(($0, $1)) }
        let drag = Drag(pasteboard), left = DockDropZoneLayout.cellFrame(0), right = DockDropZoneLayout.cellFrame(1)
        drag.draggingLocation = CGPoint(x: left.midX, y: left.midY)
        check(view.draggingEntered(drag) == .copy && view.target == .shelf, "左边是放进收纳栏")
        drag.draggingLocation = CGPoint(x: right.midX, y: right.midY)
        check(view.draggingUpdated(drag) == .copy && view.target == .airDrop, "右边是隔空投送")
        drag.draggingSourceOperationMask = .link
        check(view.draggingUpdated(drag) == .link, "来源只许链接时也能放")
        view.alphaValue = 0.3
        check(view.draggingUpdated(drag) == [] && view.target == nil && !view.prepareForDragOperation(drag), "没显出来时不接")
        view.alphaValue = 1
        _ = view.draggingUpdated(drag); view.draggingExited(drag)
        check(!view.isTargeted, "拖着离开后不再亮着")
        check(view.prepareForDragOperation(drag) && view.performDragOperation(drag), "松手接收")
        check(drops.count == 1 && drops[0].0 == .airDrop && drops[0].1.map(\.path) == [file.path], "交出动作和文件")
        view.draggingEnded(drag); check(view.target == .airDrop, "文件飞过去的时候那一格一直亮着")
        view.endTargeting(); check(!view.isTargeted, "收起时熄灭")
        controller.stop()
        print("通过 \(checks) 项")
        exit(0)
    }
}
