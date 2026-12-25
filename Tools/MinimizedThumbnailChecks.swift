import AppKit

/// 最小化窗口缩略图的离屏检查：用假的截取函数和画出来的假窗口，不截取任何真实窗口、不显示窗口。
/// 带一个目录参数时，把合成效果写成 PNG 供人看。
@main
@MainActor
struct MinimizedThumbnailChecks {
    /// 按窗口编号决定多久后给结果、给不给图。
    static let slow: CGWindowID = 2, broken: CGWindowID = 3

    static func main() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
        guard let notes = AppReference(url: URL(fileURLWithPath: "/System/Applications/Notes.app")) else { fatalError("缺少备忘录") }
        let fallback = DockIconProvider.shared.minimizedWindowIcon(for: notes)
        func window(_ id: String, _ number: CGWindowID?) -> AppWindowInfo {
            AppWindowInfo(id: id, title: "示例", isMinimized: true, isMain: false, isFocused: false, cgWindowID: number,
                          quartzFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        }

        var batches = 0
        let sample = fakeWindow(CGSize(width: 1440, height: 900), dark: false)
        let store = MinimizedWindowThumbnails { targets, deliver in
            await MainActor.run { batches += 1 }
            for target in targets {
                try? await Task.sleep(for: .milliseconds(target.number == slow ? 600 : 40))
                await deliver(target.id, target.number == broken ? nil : sample)
            }
        }
        var changes: [String] = []
        store.onChange = { changes.append($0) }

        // 平时：先占位，截好换上，同一张图反复问到时不重画、不重截。
        check(store.icon(for: window("a", 1), app: notes, pid: 1).isPending, "刚最小化时应等画面")
        check(store.icon(for: window("a", 1), app: notes, pid: 1).isPending, "等的时候再问仍在等")
        try await Task.sleep(for: .milliseconds(150))
        let ready = store.icon(for: window("a", 1), app: notes, pid: 1)
        check(!ready.isPending && ready.image !== fallback, "截好后应换成窗口画面")
        check(store.icon(for: window("a", 1), app: notes, pid: 1).image === ready.image, "画面不变时应沿用同一张图")
        check(changes == ["a"] && batches == 1, "一个窗口只截一次、只通知一次")
        try await Task.sleep(for: .milliseconds(300))
        check(changes == ["a"], "已经截好的不应再触发超时")

        // 截得慢：先露出窗口框，截到再换。截不到：用窗口框。
        _ = store.icon(for: window("b", slow), app: notes, pid: 1)
        try await Task.sleep(for: .milliseconds(400))
        let late = store.icon(for: window("b", slow), app: notes, pid: 1)
        check(!late.isPending && late.image === fallback, "等太久应先露出窗口框")
        try await Task.sleep(for: .milliseconds(350))
        check(store.icon(for: window("b", slow), app: notes, pid: 1).image !== fallback, "晚到的画面仍应换上")
        _ = store.icon(for: window("c", broken), app: notes, pid: 1)
        try await Task.sleep(for: .milliseconds(150))
        let failed = store.icon(for: window("c", broken), app: notes, pid: 1)
        check(!failed.isPending && failed.image === fallback, "截不到应用窗口框")
        check(!store.icon(for: window("d", nil), app: notes, pid: 1).isPending, "没有窗口编号时直接用窗口框")

        // 同一次刷新问到的几个窗口只查一次窗口列表。
        let before = batches
        for index in 0..<5 { _ = store.icon(for: window("m\(index)", CGWindowID(100 + index)), app: notes, pid: 1) }
        try await Task.sleep(for: .milliseconds(300))
        check(batches == before + 1, "同时最小化的窗口应合成一批")

        // 还原后丢掉；再次最小化重新截；还原时还没截完的那张不要。
        store.keep([])
        check(store.summary["held"] as? Int == 0, "窗口都还原后不应留着画面")
        check(store.icon(for: window("a", 1), app: notes, pid: 1).isPending, "再次最小化应重新截")
        store.keep([])
        changes = []
        try await Task.sleep(for: .milliseconds(400))
        check(changes.isEmpty && store.summary["held"] as? Int == 0, "还原后才截到的画面应丢掉")

        // 应用栏：等画面时占着位置不露面，画面到了才淡入，其他图标不动。
        let panel = NSPanel(contentRect: CGRect(x: -20_000, y: -20_000, width: 700, height: 90), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let surface = DockMotionSurface(frame: CGRect(x: 0, y: 0, width: 700, height: 90))
        panel.contentView = surface
        func item(_ id: String, waiting: Bool = false) -> DockDisplayItem {
            DockDisplayItem(id: id, name: id, icon: waiting ? fallback : ready.image, isRunning: false, isGroup: false, section: .files, awaitsArtwork: waiting)
        }
        func render(_ items: [DockDisplayItem]) { surface.update(items: items, position: .bottom, metrics: .init(), appearance: .nativeDefaults) }
        func run(_ seconds: Double) async throws {
            let end = ProcessInfo.processInfo.systemUptime + seconds
            while ProcessInfo.processInfo.systemUptime < end {
                _ = surface.advance(time: ProcessInfo.processInfo.systemUptime, delta: 1.0 / 60, pointer: CGPoint(x: -30_000, y: -30_000))
                try await Task.sleep(for: .milliseconds(16))
            }
        }
        func alpha(_ id: String) -> CGFloat { surface.subviews.compactMap { $0 as? DockMotionIcon }.first { $0.item.id == id }!.alphaValue }
        let waiting = "system:window:w"
        render([item("system:trash")])
        try await run(0.1)
        render([item(waiting, waiting: true), item("system:trash")])
        try await run(0.25)
        check(alpha(waiting) == 0 && alpha("system:trash") == 1, "等画面时只有这一格不露面")
        surface.updateRuntime([item(waiting)])
        try await run(0.05)
        let middle = alpha(waiting)
        check(middle > 0 && (middle < 1 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion), "画面到了应淡入")
        try await run(0.25)
        check(alpha(waiting) == 1, "淡入后应完全露出")
        render([item("system:trash")])
        render([item(waiting), item("system:trash")])
        try await run(0.3)
        check(alpha(waiting) == 1, "画面现成的直接淡入")

        // 合成耗时在主线程上，要小。
        var times: [Double] = []
        for _ in 0..<20 {
            let start = ProcessInfo.processInfo.systemUptime
            _ = MinimizedWindowThumbnails.compose(sample, appIcon: DockIconProvider.shared.icon(for: notes), appearance: NSApp.effectiveAppearance)
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        print(String(format: "合成一张：第一次 %.1f 毫秒，之后中位数 %.1f 毫秒", times[0], times.sorted()[10]))
        if CommandLine.arguments.count > 1 { try writeSheet(to: CommandLine.arguments[1]) }
        print("通过 \(checks) 项")
    }

    static func fakeWindow(_ size: CGSize, dark: Bool) -> CGImage {
        let scale = 464 / max(size.width, size.height)
        let pixels = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        context.scaleBy(x: scale, y: scale)
        context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: 16, cornerHeight: 16, transform: nil)); context.clip()
        context.setFillColor(CGColor(gray: dark ? 0.14 : 1, alpha: 1)); context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(CGColor(gray: dark ? 0.2 : 0.94, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: size.width * 0.22, height: size.height))
        for (index, color) in [CGColor(red: 1, green: 0.37, blue: 0.34, alpha: 1), CGColor(red: 1, green: 0.74, blue: 0.18, alpha: 1), CGColor(red: 0.16, green: 0.78, blue: 0.25, alpha: 1)].enumerated() {
            context.setFillColor(color); context.fillEllipse(in: CGRect(x: 18 + CGFloat(index) * 22, y: size.height - 32, width: 14, height: 14))
        }
        context.setFillColor(CGColor(gray: dark ? 0.75 : 0.3, alpha: 1))
        for row in 0..<Int(size.height / 44) - 2 {
            context.fill(CGRect(x: size.width * 0.27, y: size.height - 100 - CGFloat(row) * 44, width: size.width * (row % 4 == 3 ? 0.35 : 0.66), height: 13))
        }
        return MinimizedWindowThumbnails.reduced(context.makeImage()!)!
    }

    /// 上排实际大小（37 点）、下排放大（62 点），左半浅色底、右半深色底，与 App 图标并排。
    static func writeSheet(to directory: String) throws {
        let apps = ["/System/Applications/Notes.app", "/System/Library/CoreServices/Finder.app", "/System/Applications/Calendar.app", "/System/Applications/Mail.app"]
            .compactMap { AppReference(url: URL(fileURLWithPath: $0)) }.map { DockIconProvider.shared.icon(for: $0) }
        let sizes = [CGSize(width: 1440, height: 900), CGSize(width: 1000, height: 1000), CGSize(width: 420, height: 900), CGSize(width: 1600, height: 500)]
        let sheet = DockIconProvider.bitmapImage(size: NSSize(width: 760, height: 150), appearance: NSAppearance(named: .aqua)!) { rect in
            for (half, dark) in [false, true].enumerated() {
                let origin = CGFloat(half) * rect.width / 2
                NSColor(white: dark ? 0.24 : 0.86, alpha: 1).setFill()
                NSRect(x: origin, y: 0, width: rect.width / 2, height: rect.height).fill()
                for (side, y) in [(CGFloat(37), CGFloat(100)), (62, 16)] {
                    var x = origin + 12
                    for (index, size) in sizes.enumerated() {
                        let icons = index == 0 ? [apps[0]] : []
                        for icon in icons + [MinimizedWindowThumbnails.compose(fakeWindow(size, dark: dark), appIcon: apps[index], appearance: NSAppearance(named: .aqua)!)] {
                            icon.draw(in: CGRect(x: x, y: y, width: side, height: side)); x += side + 2
                        }
                    }
                }
            }
        }
        let rep = sheet.representations[0] as! NSBitmapImageRep
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory).appendingPathComponent("缩略图效果.png"))
    }
}
