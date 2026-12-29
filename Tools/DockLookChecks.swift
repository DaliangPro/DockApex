import AppKit
import ObjectiveC

/// Dock 的深浅色和玻璃不透明度检查。窗口放在壁纸后面，只拍本进程自己的窗口，不抢键盘、不改系统外观和真实布局。
/// 给一个目录作参数时，把拍到的图存进去。
@main
@MainActor
struct DockLookChecks {
    static var checks = 0
    static func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
    static func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    static let behind = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow)) + 1)

    typealias Grab = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
    static func shot(_ windows: [NSWindow], _ rect: CGRect) -> NSBitmapImageRep {
        let grab = unsafeBitCast(dlsym(dlopen(nil, RTLD_NOW), "CGWindowListCreateImageFromArray"), to: Grab.self)
        var ids = windows.map { UnsafeRawPointer(bitPattern: UInt($0.windowNumber)) }
        let area = CGRect(x: rect.minX, y: NSScreen.screens[0].frame.height - rect.maxY, width: rect.width, height: rect.height)
        return NSBitmapImageRep(cgImage: grab(area, CFArrayCreate(nil, &ids, ids.count, nil), 1 | 8)!.takeRetainedValue())
    }
    /// 一块地方的灰度，从左上角数的像素。
    static func gray(_ image: NSBitmapImageRep, _ xs: Range<Int>, _ ys: Range<Int>) -> [Double] {
        ys.flatMap { y in xs.map { x in let c = image.colorAt(x: x, y: y)!; return Double(c.redComponent + c.greenComponent + c.blueComponent) / 3 * 255 } }
    }

    final class Stripes: NSView {
        override func draw(_ dirty: NSRect) {
            NSColor.white.setFill(); bounds.fill()
            for x in stride(from: 0, to: bounds.width, by: 14) { NSColor(hue: x / bounds.width, saturation: 0.7, brightness: 0.45, alpha: 1).setFill(); CGRect(x: x, y: 0, width: 7, height: bounds.height).fill() }
            for y in stride(from: 0, to: bounds.height, by: 18) { NSColor.black.setFill(); CGRect(x: 0, y: y, width: bounds.width, height: 3).fill() }
        }
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let nothing: @convention(block) (NSWindow, Any?) -> Void = { _, _ in }
        method_setImplementation(class_getInstanceMethod(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)))!, imp_implementationWithBlock(nothing))
        let folder = CommandLine.arguments.dropFirst().first
        func save(_ image: NSBitmapImageRep, _ name: String) { if let folder { try! image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: folder + "/\(name).png")) } }
        let systemDark = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"

        // 设置窗口：配置是假的。
        var conf = ShelfConfiguration(items: [], position: .bottom); conf.options = ShelfOptions()
        conf.modules = [ShelfModule(kind: ShelfModule.clock, span: 1), ShelfModule(kind: ShelfModule.timer, span: 1)]
        let widgets = DockWidgetController(); widgets.sync(conf.modules!)
        let settings = SettingsWindowController(widgets: widgets, actions: .init(change: { _, _ in }, size: { _, _ in }, magnification: { _, _ in }, glass: { _, _ in }, display: { _, _ in }, groups: { _ in }, dissolve: { _ in },
            createGroup: { _ in nil }, addWidget: { _, _ in nil }, updateWidget: { _, _ in }, removeWidget: { _ in }, toggleLogin: {}, testAgentNotice: { _ in }))
        settings.model.configuration = conf
        let page = settings.makeWindow()
        page.level = behind; page.ignoresMouseEvents = true; page.setFrameOrigin(CGPoint(x: 1500, y: 300)); page.orderFrontRegardless()

        // 应用栏：真实的图标、小组件和右键菜单。
        let frame = CGRect(x: 200, y: 300, width: 900, height: 330)
        func window(_ view: NSView) -> NSPanel {
            let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.level = behind; window.isReleasedWhenClosed = false; window.ignoresMouseEvents = true; window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = false
            window.contentView = view; window.orderFrontRegardless(); return window
        }
        let back = window(Stripes(frame: CGRect(origin: .zero, size: frame.size)))
        let surface = DockMotionSurface(frame: CGRect(origin: .zero, size: frame.size)), bar = window(surface)
        surface.onContext = { _ in let menu = NSMenu(); for title in ["新建窗口", "显示所有窗口", "在访达中显示", "退出"] { menu.addItem(withTitle: title, action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "") }; return menu }
        let apps = ["Mail", "Calendar", "Notes", "Music", "Photos", "Maps", "Reminders", "App Store"]
        func items() -> [DockDisplayItem] {
            apps.map { DockDisplayItem(id: "app:\($0)", name: $0, icon: NSWorkspace.shared.icon(forFile: "/System/Applications/\($0).app"), isRunning: false, isGroup: false) }
                + [ShelfModule.clock, ShelfModule.weather, ShelfModule.systemStatus].map { kind in
                    DockDisplayItem(id: "module:\(kind)", name: kind, icon: DockWidgetController.sampleImage(DockWidgetController.kind(kind)!, span: 1, base: 37), isRunning: false, isGroup: false, section: .files) }
        }
        var now = ProcessInfo.processInfo.systemUptime
        func step(_ count: Int) { for _ in 0..<count { now += 1 / 60; _ = surface.advance(time: now, delta: 1 / 60, pointer: CGPoint(x: -9000, y: -9000)) } }
        func settle() { surface.update(items: items(), position: .bottom, metrics: .init(), appearance: .nativeDefaults); step(90); spin(0.35) }
        func isDark(_ owner: NSAppearanceCustomization) -> Bool { owner.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

        // 不透明度只收得到八成；设回零，画面与没调过时一样。
        for choice in [DockAppearanceChoice.light, .dark] {
            let name = choice == .dark ? "深色" : "浅色", dark = choice == .dark
            var options = ShelfOptions(); options.appearance = choice
            DockLook.apply(options)
            check(DockLook.isDark == dark && isDark(surface) == dark, "\(name)：应用栏换过去")
            check(isDark(page) == systemDark, "\(name)：设置窗口仍跟随系统")
            settle(); surface.showMenu(for: "app:Notes"); step(120); spin(0.4)
            let clear = shot([bar, back], frame); save(clear, "\(name)-0")
            // 菜单里没字的一条、应用栏上沿图标以上的一条（含折射带，避开最外面的亮边）。
            let icon = surface.convert(surface.screenRect(for: "app:Notes")!.offsetBy(dx: -frame.minX, dy: -frame.minY), from: nil)
            let top = Int((330 - icon.maxY) * 2), left = Int(icon.midX * 2)
            for percent in [40.0, 80, 100] {
                options.glassOpacity = percent; DockLook.apply(options); spin(0.4)
                let mixed = shot([bar, back], frame); save(mixed, "\(name)-\(Int(percent))")
                let share = min(percent, 80) / 100, base = dark ? 40.0 : 244
                for (place, xs, ys) in [("菜单右边", left + 90..<left + 104, top - 130..<top - 60), ("应用栏上沿", 1240..<1300, top - 7..<top - 2)] {
                    let before = gray(clear, xs, ys), after = gray(mixed, xs, ys)
                    let wrong = zip(before, after).map { abs($0 * (1 - share) + base * share - $1) }
                    let spread = before.max()! - before.min()!
                    print(name, Int(percent), place, "底图起伏 \(Int(spread))，最大偏差 \((wrong.max()! * 10).rounded() / 10)")
                    check(wrong.max()! < 14 && wrong.reduce(0, +) / Double(wrong.count) < 4, "\(name) \(Int(percent))%：\(place)只变淡、不挪位置")
                }
            }
            options.glassOpacity = nil; DockLook.apply(options); spin(0.4)
            let again = shot([bar, back], frame)
            let drift = zip(gray(clear, 0..<1800, 420..<640), gray(again, 0..<1800, 420..<640)).map { abs($0 - $1) }.max()!
            check(drift <= 2, "\(name)：设回透明与原来一样，实际差 \(drift)")
            surface.showMenu(for: "app:Notes"); step(120)

            options.glassOpacity = 40; conf.options = options; DockLook.apply(options)
            settings.model.configuration = conf
            settings.model.page = .dock; spin(0.7); save(shot([page], page.frame), "\(name)-设置-Dock")
            settings.model.dockItems = items().prefix(4) + conf.modules!.map { DockDisplayItem(id: $0.id, name: "", icon: NSImage(), isRunning: false, isGroup: false, section: .files) }
            settings.model.page = .widgets; settings.model.refreshStage(); spin(0.9); save(shot([page], page.frame), "\(name)-设置-小组件")
        }
        check(DockLook.apply(ShelfOptions()) == !systemDark, "换回跟随系统时，深浅真的变了才要重画")
        check(NSApp.appearance == nil && page.appearance == nil && DockGlassStyle.opacity == 0, "跟随系统时不另外指定外观")
        check(!DockLook.apply(ShelfOptions()), "没变时不重画")
        print("深浅色与不透明度检查：\(checks) 项通过")
    }
}
