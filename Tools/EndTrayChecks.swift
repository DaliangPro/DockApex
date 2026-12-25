import AppKit
import ObjectiveC

/// 两端图标的面板伸出应用栏端头时，留白里那几个按钮的检查。窗口放在壁纸后面，不抢键盘；废纸篓清单和打开文件夹都是假的。
@main
@MainActor
struct EndTrayChecks {
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let nothing: @convention(block) (NSWindow, Any?) -> Void = { _, _ in }
        method_setImplementation(class_getInstanceMethod(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)))!, imp_implementationWithBlock(nothing))
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }

        // 访达菜单带三个文件夹，各自打开对的位置；别的应用没有。
        var opened: [URL] = []
        ShelfAppActions.openFolder = { opened.append($0) }
        let finder = AppReference(path: "/System/Library/CoreServices/Finder.app", name: "访达", bundleIdentifier: "com.apple.finder")
        let menu = ShelfAppActions.applicationMenu(finder)
        let buttons = (menu as? ShelfApplicationMenu)?.endButtons ?? []
        check(buttons.map(\.title) == ["桌面", "文稿", "下载"], "访达菜单应有桌面、文稿、下载")
        for button in buttons { button.sendAction(button.action, to: button.target) }
        check(opened.map(\.lastPathComponent) == ["Desktop", "Documents", "Downloads"], "各自打开对应的文件夹，实际 \(opened)")
        // 自选的文件夹：名字和去处跟着变；找不到的不放，一个都不选就没有按钮。
        let custom = FileManager.default.temporaryDirectory.appendingPathComponent("端头按钮检查-\(ProcessInfo.processInfo.processIdentifier)/我的项目")
        try! FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: custom.deletingLastPathComponent()) }
        func chosen(_ folders: [String]) -> [GlassOptionButton] { (ShelfAppActions.applicationMenu(finder, folders: folders) as? ShelfApplicationMenu)?.endButtons ?? [] }
        let picked = chosen([custom.path, "/没有这个文件夹", "/Applications"])
        check(picked.map(\.title) == ["我的项目", "应用程序"], "按自选的来，找不到的不放，实际 \(picked.map(\.title))")
        opened = []; for button in picked { button.sendAction(button.action, to: button.target) }
        check(opened.map(\.path) == [custom.path, "/Applications"], "打开自选的文件夹，实际 \(opened)")
        check(chosen([]).isEmpty, "一个都不选时没有按钮")
        let other = ShelfAppActions.applicationMenu(AppReference(path: "/System/Applications/Notes.app", name: "备忘录", bundleIdentifier: "fixture.notes"))
        check((other as? ShelfApplicationMenu)?.endButtons.isEmpty == true, "别的应用不放按钮")

        // 菜单宽度跟着留白需要走，不低于它。
        let grown = DockGrownMenu(id: "finder", menu: menu)
        grown.minimumWidth = 264
        check(grown.size.width >= 264, "菜单要够宽，留白才放得下按钮")

        // 托盘：按钮在留白正中、互不重叠；玻璃还没盖到时点不中。
        let host = NSView(frame: CGRect(x: 0, y: 0, width: 600, height: 60)), tray = DockEndTray()
        host.addSubview(tray)
        let slot = CGRect(x: 20, y: 6, width: 110, height: 50)
        tray.place(buttons, slot: slot, visible: slot, alpha: 1)
        let frames = buttons.map { $0.frame.offsetBy(dx: tray.frame.minX, dy: tray.frame.minY) }
        check(zip(frames, frames.dropFirst()).allSatisfy { $0.maxX < $1.minX } && frames.allSatisfy { slot.contains($0) }, "按钮不重叠、不出留白")
        check(abs((frames[0].minX + frames[2].maxX) / 2 - slot.midX) <= 1, "按钮在留白正中")
        let middle = CGPoint(x: frames[0].midX, y: frames[0].midY)
        tray.hover(at: middle); check(tray.hovered === buttons[0] && buttons[0].hovered, "指针停在哪个就选中哪个")
        tray.hover(at: CGPoint(x: 400, y: 30)); check(tray.hovered == nil && !buttons[0].hovered, "移开就不选中")
        tray.place(buttons, slot: slot, visible: CGRect(x: 90, y: 6, width: 40, height: 50), alpha: 1)
        check(tray.button(at: middle) == nil, "玻璃没盖到的按钮点不中")
        tray.place(buttons, slot: slot, visible: slot, alpha: 0.2)
        check(tray.button(at: middle) == nil, "还没显出来的按钮点不中")

        // 废纸篓在应用栏最右端：清空按钮进留白、列表不再留底部那一行；放到中间就回到列表底部。
        guard let screen = NSScreen.screens.first else { print("没有屏幕，跳过面板部分；\(checks) 项通过"); return }
        func trashPlace(last: Bool, count: Int = 6) -> (inBar: Bool, overhead: CGFloat, visible: Bool, covered: Bool) {
            let size = CGSize(width: 1100, height: 90)
            let window = NSPanel(contentRect: CGRect(x: screen.frame.midX - 550, y: screen.frame.minY + 300, width: size.width, height: size.height),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow)) + 1)
            window.isReleasedWhenClosed = false; window.ignoresMouseEvents = true; window.isOpaque = false; window.backgroundColor = .clear
            let surface = DockMotionSurface(frame: CGRect(origin: .zero, size: size)); window.contentView = surface
            var items = (0..<14).map { DockDisplayItem(id: "app:\($0)", name: "应用 \($0)", icon: NSImage(size: CGSize(width: 64, height: 64)), isRunning: false, isGroup: false) }
            items.insert(DockDisplayItem(id: "system:trash", name: "废纸篓", icon: NSImage(size: CGSize(width: 64, height: 64)), isRunning: false, isGroup: false), at: last ? 14 : 7)
            surface.update(items: items, position: .bottom, metrics: .init(), appearance: .nativeDefaults)
            window.orderFront(nil)
            var now = ProcessInfo.processInfo.systemUptime
            func step(_ count: Int) { for _ in 0..<count { now += 1 / 60; _ = surface.advance(time: now, delta: 1 / 60, pointer: CGPoint(x: -9000, y: -9000)) } }
            step(30)
            let files = FileStackController(onVisibility: { _ in })
            files.readTrash = { _ in .success((0..<count).map { .init(url: URL(fileURLWithPath: "/假/\($0).txt"), name: "\($0).txt", trashed: Date(), directory: false) }) }
            files.whenTrashReady { files.showTrash(anchor: surface.screenRect(for: "system:trash")!, position: .bottom, site: DockGrowthSite(surface: surface, id: "system:trash")) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.15)); step(90)
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            let content = NSApp.windows.last { $0.title == "DockApex · 废纸篓" }!.contentView!
            content.layoutSubtreeIfNeeded()
            let inBar = all(surface).first { $0.identifier?.rawValue == "empty-trash" }, inPanel = all(content).first { $0.identifier?.rawValue == "empty-trash" }
            let list = all(content).first { $0.identifier?.rawValue == "files-scroll" }!
            // 玻璃要一直盖过按钮，按钮不能被玻璃边切掉。
            let covered = inBar.map { $0.superview!.bounds.insetBy(dx: 4, dy: 0).contains($0.frame) } ?? true
            let result = (inBar != nil, list.frame.minY, (inBar ?? inPanel)?.isHidden == false, covered)
            files.hide(animated: false); window.orderOut(nil)
            return result
        }
        let end = trashPlace(last: true), middlePlace = trashPlace(last: false)
        let short = trashPlace(last: true, count: 1)
        check(short.inBar && short.covered && end.covered, "只有一项、面板很矮时玻璃也要伸到位，实际 \(short)")
        check(end.inBar && end.visible && end.overhead == 8, "在最右端时清空按钮进应用栏留白，实际 \(end)")
        check(!middlePlace.inBar && middlePlace.visible && middlePlace.overhead == 40, "不在端头时清空按钮留在列表底部，实际 \(middlePlace)")
        print("端头按钮检查：\(checks) 项通过")
    }
}
