import AppKit

/// 只检查拦截区域，不建立事件监听、不移动指针、不读取用户画面。
@main
struct DockEdgeGuardChecks {
    @MainActor static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var checks = 0
        func check(_ value: Bool, _ reason: String) {
            precondition(value, reason); checks += 1
        }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let screens = NSScreen.screens
        for position in [DockPosition.bottom, .left, .right] {
            let zones = DockEdgeGuard.zones(excluding: nil, orientation: position)
            check(zones.count == screens.count, "平时每块屏都要拦")
            for (screen, zone) in zip(screens, zones) {
                let full = screen.frame, top = primaryHeight - full.maxY, bottom = primaryHeight - full.minY
                let edge: CGPoint, inside: CGPoint
                switch position {
                case .bottom: edge = CGPoint(x: full.midX, y: bottom - 1); inside = CGPoint(x: full.midX, y: bottom - 10)
                case .left: edge = CGPoint(x: full.minX, y: (top + bottom) / 2); inside = CGPoint(x: full.minX + 10, y: (top + bottom) / 2)
                case .right: edge = CGPoint(x: full.maxX - 1, y: (top + bottom) / 2); inside = CGPoint(x: full.maxX - 10, y: (top + bottom) / 2)
                }
                check(zone.contains(edge), "贴着 Dock 所在边的移动要拦下")
                check(!zone.contains(inside), "离开边缘就不拦")
                check(CGRect(x: full.minX, y: top, width: full.width, height: full.height).contains(zone), "拦截带不伸到相邻显示器")
            }
            check(DockEdgeGuard.zones(excluding: screens.first, orientation: position).count == screens.count - 1, "挪系统 Dock 时放开目标屏")
        }
        print("通过：Dock 所在边的鼠标拦截 \(checks) 项离线检查。")
    }
}
