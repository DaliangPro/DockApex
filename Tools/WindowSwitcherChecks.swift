import AppKit

/// ⌥Tab 切换窗口的离屏检查：窗口、按键、截图都是假的，面板放在壁纸后面；不登记热键、不切用户的窗口和桌面。
@main
@MainActor
struct WindowSwitcherChecks {
    static func main() {
        if WindowFeed.runIfRequested() { return }
        setvbuf(stdout, nil, _IONBF, 0)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
        func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

        WindowSwitchPanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow)) + 1)
        // 1、2 在眼前，3 在桌面 2，4 最小化。
        let spaces: [DesktopWindowList.Space] = [.init(id: 1, isFullscreen: false, isCurrent: true), .init(id: 2, isFullscreen: false, isCurrent: false)]
        let size = CGSize(width: 800, height: 500)
        func window(_ number: UInt32, space: UInt64 = 1) -> DesktopWindowList.Window { .init(number: number, pid: 10, space: space, size: size, title: "窗口 \(number)") }
        var list = DesktopWindowList(spaces: spaces, windows: [window(1), window(2), window(3, space: 2)])
        var parked = [SwitchableWindow(number: 4, pid: 10, title: "窗口 4", size: size, place: .minimized, accessibilityID: "4")]
        var current: UInt32? = 1, delay = 0.0, activated: [UInt32] = []
        let captured = Counter()
        func picture() -> CGImage {
            let context = CGContext(data: nil, width: 80, height: 50, bitsPerComponent: 8, bytesPerRow: 320, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 80, height: 50)); return context.makeImage()!
        }
        let image = picture()
        let switcher = WindowSwitcher()
        switcher.system = .init(windows: { recent in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            return (SwitchableWindow.arranged(list, parked: parked, names: [10: "示例"], recent: recent), current)
        }, activate: { window in
            activated.append(window.number)
            // 切过去以后它就在眼前了。
            current = window.number
            parked.removeAll { $0.number == window.number }
            list.windows.removeAll { $0.number == window.number }
            list.windows.insert(.init(number: window.number, pid: 10, space: 1, size: size, title: window.title), at: 0)
        }, capture: { windows, _, deliver in
            for window in windows where !Task.isCancelled { captured.add(window.number); await deliver(window.number, image) }
        }, icon: { _ in NSImage(size: CGSize(width: 32, height: 32), flipped: false) { NSColor.systemOrange.setFill(); $0.fill(); return true } },
           holdsOption: { true }, listensToKeys: false)

        switcher.press(backward: false); check(!switcher.isActive, "关着时不接 ⌥Tab")
        switcher.prepare(); switcher.setEnabled(true); spin(0.4)
        check(switcher.recentNumbers == [1], "打开后记下正在用的窗口")

        // 快速按一下：不弹面板、不截图，来回按在两个窗口间切换。
        for expected in [2, 1, 2, 1] as [UInt32] {
            switcher.press(backward: false); switcher.commit(); spin(0.06)
            check(activated.last == expected, "快速按一下回到上一个窗口")
        }
        check(captured.numbers.isEmpty && !switcher.isShown && !switcher.isActive, "快速按不弹面板、不截图")

        // 列表来得慢：先松手也照切，先按的方向键补上。
        delay = 0.1; activated = []
        switcher.press(backward: false); switcher.move(.next); switcher.commit()
        check(activated.isEmpty, "列表没到时先等着"); spin(0.25)
        check(activated == [3], "列表到了补上按过的键再切")
        delay = 0

        // 按住：弹出面板、截图，选别的，松手切过去。现在的次序是 3、1、2、4。
        activated = []
        switcher.press(backward: false); spin(0.05); check(!switcher.isShown, "刚按下先不弹")
        spin(0.3); check(switcher.isShown && switcher.selection?.number == 1, "按住后弹出，选中上一个窗口")
        check(captured.numbers == [1, 2, 4, 3] && switcher.thumbnailCount == 4, "弹出后从选中的开始各截一张")
        switcher.press(backward: false); check(switcher.selection?.number == 2, "再按往后一个")
        check(switcher.key(48, shift: true) && switcher.selection?.number == 1, "⇧ 往前一个")
        check(switcher.key(123, shift: false) && switcher.selection?.number == 3, "左方向键")
        check(switcher.key(123, shift: false) && switcher.selection?.number == 4, "首尾相接")
        check(switcher.key(0, shift: false) && switcher.selection?.number == 4, "别的键吞掉，不动选中")
        check(activated.isEmpty, "没松手不切")
        switcher.commit(); check(activated == [4] && !switcher.isShown, "松手切到最小化的窗口")
        check(!switcher.key(48, shift: false), "收起后按键不归它")
        spin(0.3)

        // Esc 不切；往前从最后一个开始。
        activated = []
        switcher.press(backward: true); spin(0.25)
        check(switcher.selection?.number == 2, "⌥⇧Tab 从最后一个开始")
        check(switcher.key(53, shift: false) && !switcher.isActive && !switcher.isShown && activated.isEmpty, "Esc 收起，不切")
        switcher.commit(); check(activated.isEmpty, "Esc 之后松开 ⌥ 也不切"); spin(0.2)

        // 窗口关了，画面就丢；新开的窗口还没记过，也算正在用的。
        list.windows.removeAll { $0.number == 3 }
        list.windows.insert(window(9), at: 0); current = 9
        let pressed = { switcher.press(backward: false); switcher.commit(); spin(0.06) }
        pressed(); check(activated == [4] && switcher.thumbnailCount == 3, "从刚打开的窗口切回上一个，关掉的窗口画面已丢")

        // 眼前没有窗口（例如点了桌面）时，直接选最近用过的。
        activated = []; current = nil
        pressed(); check(activated == [4], "眼前没有窗口时回到最近用过的那个")

        // 没有窗口、只有一个窗口。
        activated = []; list.windows = []; parked = []; current = nil
        pressed(); check(activated.isEmpty && !switcher.isActive, "一个窗口也没有时什么都不做")
        list.windows = [window(1)]; current = 1
        pressed(); check(activated == [1], "只有一个窗口时还是它")

        switcher.press(backward: false); spin(0.25); switcher.setEnabled(false)
        check(!switcher.isShown && !switcher.isActive && switcher.thumbnailCount == 0 && switcher.recentNumbers.isEmpty, "关掉开关时收起，画面和记录都丢掉")
        spin(0.2)

        // 面板内容：指针移动才选，画面和选中只对应一格。
        let grid = WindowSwitchGrid(count: 7, area: CGSize(width: 1900, height: 1100)), view = WindowSwitchGridView(frame: CGRect(origin: .zero, size: grid.size))
        let many = (1...7).map { SwitchableWindow(number: UInt32($0), pid: 10, title: "窗口 \($0)", size: size, place: $0 == 7 ? .desktop(2) : .here) }
        view.configure(many, icons: [:], thumbnails: [2: image], grid: grid, selected: 1)
        check(view.tileCount == 7 && view.pictureCount == 1 && view.selectedIndexes == [1], "有画面的先放画面，其余放图标")
        view.select(6); view.setThumbnail(image, for: 7); view.setThumbnail(image, for: 99)
        check(view.selectedIndexes == [6] && view.pictureCount == 2, "只有一格选中，陌生窗口的画面不收")
        var pointed: [Int] = [], picked: [Int] = []
        view.onPoint = { pointed.append($0) }; view.onPick = { picked.append($0) }
        let host = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: grid.size), styleMask: .borderless, backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false; host.contentView = view
        func mouse(_ type: NSEvent.EventType, _ index: Int) -> NSEvent {
            let center = CGPoint(x: grid.frame(index).midX, y: grid.size.height - grid.frame(index).midY)
            return NSEvent.mouseEvent(with: type, location: center, modifierFlags: .option, timestamp: 0, windowNumber: host.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        view.mouseMoved(with: mouse(.mouseMoved, 5)); view.mouseUp(with: mouse(.leftMouseUp, 0))
        check(pointed == [5] && picked == [0], "指针移到哪格选哪格，点哪格切哪格")

        // 真的读一次所有桌面：只核对结构，不打印标题。
        let real = DesktopWindowReader.read()
        check(real.spaces.contains(where: \.isCurrent) && Set(real.windows.map(\.space)).isSubset(of: Set(real.spaces.map(\.id))), "读得到桌面，窗口都有所在的桌面")
        check(DesktopWindowList(real.encoded) == real, "真实窗口列表来回传不变样")
        print("切换窗口检查通过：\(checks) 项；真实桌面 \(real.spaces.count) 个、窗口 \(real.windows.count) 个")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt32] = []
    var numbers: [UInt32] { lock.withLock { values } }
    func add(_ number: UInt32) { lock.withLock { values.append(number) } }
}
