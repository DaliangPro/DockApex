import AppKit

/// 项目主页、“关于”窗口和 GitHub 标志，与 ProNotch 同一套规范，改一边要跟着改另一边。
@MainActor
enum AboutPanel {
    static let homepage = URL(string: "https://github.com/\(AppRelease.repository)")!
    static func openHomepage() { NSWorkspace.shared.open(homepage) }

    /// 系统标准的“关于”窗口：图标、名称、版本，下面是作者和能点的仓库地址。
    static func show() {
        NSApp.activate(ignoringOtherApps: true)
        let others = Set(NSApp.windows.map(ObjectIdentifier.init))
        NSApp.orderFrontStandardAboutPanel(options: options)
        // 系统建的窗口拿不到引用，第一次打开时多出来的那扇就是。
        for window in NSApp.windows where !others.contains(ObjectIdentifier(window)) { DockLook.followSystem(window) }
    }
    static var options: [NSApplication.AboutPanelOptionKey: Any] {
        let font = NSFont.systemFont(ofSize: 11)
        let credits = NSMutableAttributedString(string: "作者：Daliang\n", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor])
        credits.append(NSAttributedString(string: "github.com/\(AppRelease.repository)", attributes: [.font: font, .link: homepage]))
        // 构建号和版本号是同一个，留空就不会写成“1.0（1.0）”。
        return [.applicationName: "DockApex", .version: "", .credits: credits]
    }

    /// GitHub 官方圆形标志（Octicons mark-github）；模板图，颜色跟着文字走。
    static let gitHubMark: NSImage? = {
        let svg = """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" width="64" height="64"><path fill="#000" d="M8 0C3.58 0 0 3.58 0 8c0 3.54 2.29 6.53 5.47 7.59.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82.64-.18 1.32-.27 2-.27.68 0 1.36.09 2 .27 1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.013 8.013 0 0016 8c0-4.42-3.58-8-8-8z"/></svg>
        """
        guard let image = NSImage(data: Data(svg.utf8)), image.isValid else { return nil }
        image.isTemplate = true
        return image
    }()
}
