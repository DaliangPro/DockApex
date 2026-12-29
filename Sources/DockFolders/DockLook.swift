import AppKit

/// Dock 自己的样子：深浅色跟随系统或固定一种，玻璃有多不透明。应用栏、菜单、面板和小组件都用这一份。
/// 深浅色直接设在 NSApp 上：玻璃、文字、小组件位图和图标都按它画，才会一起换。
/// 设置窗口、“关于”和菜单栏菜单不属于 Dock，照旧跟随系统。
@MainActor
enum DockLook {
    private static var choice = DockAppearanceChoice.system
    private static let systemOwners = NSHashTable<NSObject>.weakObjects()

    /// 返回深浅色有没有换：换了要把按旧外观画好的位图重画。
    @discardableResult
    static func apply(_ options: ShelfOptions?) -> Bool {
        DockGlassStyle.opacity = options?.glassShare ?? 0
        let next = options?.appearance ?? .system
        guard next != choice else { return false }
        let before = isDark
        choice = next
        NSApp.appearance = switch next { case .system: nil; case .light: NSAppearance(named: .aqua); case .dark: NSAppearance(named: .darkAqua) }
        syncSystemOwners()
        return isDark != before
    }

    static var isDark: Bool { NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }

    /// 这扇窗口或菜单跟随系统，不管 Dock 选了哪种。
    static func followSystem(_ owner: NSObject & NSAppearanceCustomization) {
        systemOwners.add(owner)
        owner.appearance = systemAppearance
    }

    /// 选了固定的深浅色后，跟随系统的窗口要自己换；系统切换深浅色时调用。
    static func syncSystemOwners() {
        for case let owner as NSObject & NSAppearanceCustomization in systemOwners.allObjects { owner.appearance = systemAppearance }
    }

    /// nil 表示不用另外指定，本来就跟着系统。
    private static var systemAppearance: NSAppearance? {
        guard choice != .system else { return nil }
        return NSAppearance(named: UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .darkAqua : .aqua)
    }
}
