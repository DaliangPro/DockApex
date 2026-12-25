import AppKit

/// 只操作自己创建的屏外窗口，不模拟鼠标和键盘，不读用户窗口或捕捉画面。
@main
struct MenuAnimationChecks {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let frame = CGRect(x: -20000, y: -20000, width: 160, height: 160)
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderFrontRegardless()
        var checks = 0
        func check(_ value: Bool, _ reason: String) { precondition(value, reason); checks += 1 }
        check(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) }, "测试窗口必须完全在屏外")
        let animation = MenuGrowIn(window: window, tip: CGPoint(x: frame.midX, y: frame.minY))
        animation.step()
        check(window.alphaValue == 1, "第一拍应先缩到箭尖再显示，不以半透明和系统淡出竞争")
        animation.beginClosing()
        window.alphaValue = 0.6 // 模拟系统收起时自己的淡出
        animation.step()
        check(window.alphaValue == 0.6, "收起后展开回调不得再把菜单变亮")
        window.orderOut(nil)
        animation.step()
        check(window.alphaValue == 1, "收起结束后复原，以便系统复用窗口")
        window.alphaValue = 0
        window.orderFrontRegardless()
        let cancelled = MenuGrowIn(window: window, tip: CGPoint(x: frame.midX, y: frame.minY))
        cancelled.beginClosing() // 第一拍前就关闭
        cancelled.step()
        check(window.alphaValue == 0, "第一拍前关闭不得主动露出完整菜单")
        window.orderOut(nil)
        cancelled.step()
        check(window.alphaValue == 1, "早取消后同样复原窗口")
        print("通过：菜单动画 \(checks) 项屏外检查。")
    }
}
