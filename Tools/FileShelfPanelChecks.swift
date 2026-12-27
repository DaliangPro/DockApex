import AppKit

/// 收纳栏展开面板的离屏检查：用临时文件，不显示窗口、不碰真实收纳栏。带一个目录参数时把面板画成 PNG。
@main
@MainActor
struct FileShelfPanelChecks {
    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("收纳栏检查-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let files = (1...6).map { folder.appendingPathComponent("示例文稿 \($0).txt") }
        for file in files { try Data("示例".utf8).write(to: file) }

        var removed: [String] = []
        let panel = FileShelfPanelView(width: 320, actions: .init(remove: { removed = $0 }, keep: { _ in }, airDrop: { _ in }, compress: { _ in }, move: { _ in }, dragEnded: {}))
        // 前三个今天放的，其余更早。
        var dates: [String: Double] = [:]
        for (index, file) in files.enumerated() { dates[file.path] = Date().timeIntervalSince1970 - (index < 3 ? 0 : Double(index) * 86_400) }
        panel.update(mine: Array(files.prefix(4)), recent: Array(files.suffix(2)), unseen: [files[4].path], dates: dates)
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 352, height: panel.fittingSize.height + 32), styleMask: .borderless, backing: .buffered, defer: false)
        let back = NSView(frame: CGRect(origin: .zero, size: window.frame.size)); back.wantsLayer = true
        window.contentView = back; back.addSubview(panel)
        panel.frame = CGRect(x: 16, y: 16, width: 320, height: panel.fittingSize.height)
        back.layoutSubtreeIfNeeded()

        let buttons = panel.subviews.compactMap { $0 as? GlassOptionButton }
        func button(_ name: String) -> GlassOptionButton { buttons.first { $0.title == name }! }
        let texts = { panel.subviews.compactMap { ($0 as? NSTextField)?.stringValue } }
        for name in ["隔空投送", "压缩", "移动"] {
            check(button(name).accessibilityLabel() == name, "图标按钮应有旁白名称")
            check(button(name).fittingWidth == 32, "图标按钮应等宽")
        }
        check(texts().contains("6 个文件"), "平时写文件数")
        // 标题 22、两区各一行区名、六行，每行 26、行间 2。
        let list = panel.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? FileShelfListView }[0]
        // 每行四周另留 8 点画柔影。
        let rows = list.subviews.filter { $0.accessibilityLabel()?.hasPrefix("示例文稿") == true }.map { $0.frame.insetBy(dx: 8, dy: 8) }.sorted { $0.minY < $1.minY }
        check(rows.count == 6 && rows.allSatisfy { $0.height == 26 && $0.minX == 0 && $0.width == list.bounds.width } && rows[1].minY - rows[0].minY == 28, "一行一个文件")
        check(panel.fittingSize.height == 22 + 8 + 210 + 8 + 22, "面板高度")
        func click(_ y: CGFloat, _ flags: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(with: type, location: list.convert(CGPoint(x: 80, y: y), to: nil), modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { list.mouseDown(with: event) } else { list.mouseUp(with: event) }
            }
        }
        // 底色看那一行空白处的像素：没有底色时是透明的。
        func tinted(_ least: CGFloat = 0.3) -> [Int] {
            files.indices.filter { index in
                let row = list.subviews.first { $0.accessibilityLabel()?.hasPrefix("示例文稿 \(index + 1)") == true } as! GlassCanvasView
                let image = NSBitmapImageRep(cgImage: row.picture(of: row.bounds) { row.draw(row.bounds) }!)
                return image.colorAt(x: image.pixelsWide / 2 + 60, y: image.pixelsHigh / 2)!.alphaComponent > least
            }
        }
        func moved(_ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: .mouseMoved, location: list.convert(CGPoint(x: 80, y: y), to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)!
        }
        let left = NSEvent.enterExitEvent(with: .mouseExited, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        check(tinted().isEmpty, "刚展开哪一行都没有底色")
        list.mouseMoved(with: moved(20 + 28 + 13)); check(tinted() == [1], "指针停在哪一行，哪一行有底色")
        list.mouseExited(with: left); check(tinted().isEmpty, "指针离开就没有底色")
        list.selectAll(); check(tinted().isEmpty && list.selected.count == 6, "全选也不铺底色")
        list.mouseMoved(with: moved(20 + 13)); check(tinted() == [0], "选中着的，也只有指针停着的那一行有底色")
        list.draggingSession(unsafeBitCast(NSObject(), to: NSDraggingSession.self), endedAt: .zero, operation: []); check(tinted().isEmpty, "拖完按指针位置重新认，不留在原来那一行")
        click(20 + 110 + 6 + 20 + 28 + 13); click(20 + 110 + 6 + 20 + 28 + 13); check(list.selected.isEmpty, "点两下取消")
        click(20 + 13); check(list.selected == [files[0].path] && texts().contains("已选 1 个"), "点一行选中")
        click(20 + 28 + 13, .command); click(20 + 110 + 6 + 20 + 13, .shift); check(list.selected == [files[0].path, files[1].path, files[4].path], "按住 Command 或 Shift 多选，隔着区名也对得上")
        click(20 + 28 + 13); click(20 + 28 + 13); check(list.selected.isEmpty, "再点一下取消")
        let labels = list.subviews.compactMap { $0.accessibilityLabel() }.filter { $0.hasPrefix("示例文稿") }
        check(labels.count == 6 && labels.allSatisfy { $0.contains("，") }, "旁白读出名字和时间")
        let move = NSEvent.enterExitEvent(with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
        button("隔空投送").mouseEntered(with: move)
        check(texts().contains("隔空投送 6 个文件"), "停在图标上应写出动作和文件数")
        if CommandLine.arguments.count > 1 {
            for (name, label) in [(NSAppearance.Name.aqua, "浅色"), (.darkAqua, "深色")] {
                window.appearance = NSAppearance(named: name)
                back.layer?.backgroundColor = NSColor(white: name == .aqua ? 0.86 : 0.24, alpha: 1).cgColor
                for _ in 0..<8 { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
                func redraw(_ view: NSView) { view.needsDisplay = true; view.subviews.forEach(redraw) }
                redraw(back); back.displayIfNeeded()
                let size = back.bounds.size
                let context = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2), bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
                context.scaleBy(x: 2, y: 2); back.layer!.render(in: context)
                try NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
                    .write(to: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("收纳栏-\(label).png"))
            }
        }
        button("隔空投送").mouseExited(with: move)
        check(texts().contains("6 个文件"), "移开后恢复文件数")

        // 右键某一行：菜单撑开，那一行只有淡底，不是强调色。
        panel.menuRoom = { 900 }
        list.mouseMoved(with: moved(20 + 28 + 13))
        let press = NSEvent.mouseEvent(with: .rightMouseDown, location: list.convert(CGPoint(x: 80, y: 20 + 28 + 13), to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        check(list.menu(for: press) == nil && list.menus.active != nil, "右键在那一行上方撑开菜单")
        check(tinted().isEmpty && tinted(0.05) == [1], "撑开菜单时那一行只有淡底")
        panel.closeRowMenu()
        while !list.menus.isEmpty { _ = list.menus.step(1.0 / 60, reduceMotion: true) }
        panel.placeMenus()

        button("清空全部").performClick(nil)
        check(removed == files.map(\.path), "清空全部应把两个区的文件都去掉")
        check(files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) }, "清空不能动原文件")
        panel.update(mine: [], recent: [], unseen: [])
        check(buttons.allSatisfy(\.isHidden), "空的时候不显示按钮")
        try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
        print("通过 \(checks) 项")
    }
}
