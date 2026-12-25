import AppKit

/// 两端图标的面板伸出应用栏端头时，应用栏跟着加宽，多出来的那一截放这个面板最常用的一两个操作
/// （访达：自选的几个文件夹；废纸篓：清空）。放不下时不出现。
@MainActor
final class DockEndTray: NSView {
    static let gap: CGFloat = 6
    /// 按钮离玻璃边和图标至少留多少。
    static let margin: CGFloat = 10

    private(set) var buttons: [GlassOptionButton] = []
    private(set) var hovered: GlassOptionButton?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { nil }

    static func width(of buttons: [GlassOptionButton]) -> CGFloat {
        buttons.reduce(-gap) { $0 + $1.fittingWidth + gap }
    }

    /// slot 是停稳后留白的范围，visible 是玻璃此刻盖到的部分，都是上级视图坐标；按钮位置固定，玻璃长到哪里露到哪里。
    func place(_ next: [GlassOptionButton], slot: CGRect, visible: CGRect, alpha: CGFloat) {
        if next.map(ObjectIdentifier.init) != buttons.map(ObjectIdentifier.init) || next.contains(where: { $0.superview !== self }) {
            hover(at: nil)
            for button in buttons where button.superview === self { button.removeFromSuperview() }
            buttons = next
            for button in next { button.followsPointer = false; button.isOnBar = true; button.isHidden = false; addSubview(button) }
        }
        // 对齐到整像素：展开途中按钮是分次画的，交界落在半个像素上会留一条淡竖线。
        let visible = superview?.backingAlignedRect(visible, options: .alignAllEdgesNearest) ?? visible
        if frame != visible { frame = visible }
        if alphaValue != alpha { alphaValue = alpha }
        var x = slot.midX - Self.width(of: next) / 2 - visible.minX
        for button in next {
            let height = GlassOptionButton.height
            let rect = backingAlignedRect(CGRect(x: x, y: slot.midY - height / 2 - visible.minY, width: button.fittingWidth, height: height), options: .alignAllEdgesNearest)
            if button.frame != rect { button.frame = rect }
            x += button.fittingWidth + Self.gap
        }
    }

    /// point 是上级视图坐标。
    func button(at point: CGPoint) -> GlassOptionButton? {
        guard alphaValue > 0.5, frame.contains(point) else { return nil }
        let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        return buttons.first { $0.frame.contains(local) }
    }

    /// 按指针位置选中，不靠进入和离开通知：应用栏窗口平时让鼠标穿过去，通知会漏。
    func hover(at point: CGPoint?) {
        let next = point.flatMap { button(at: $0) }
        guard next !== hovered else { return }
        hovered?.point(false); next?.point(true)
        hovered = next
    }

    /// 右键点在按钮上不往下传，免得弹出应用栏空白处的菜单。
    override func rightMouseDown(with event: NSEvent) {}
}

/// 直接执行一段动作的按钮。
@MainActor
final class DockEndAction: NSObject {
    private let action: () -> Void
    private init(_ action: @escaping () -> Void) { self.action = action }
    @objc private func run() { action() }

    static func button(symbol: String, name: String, action: @escaping () -> Void) -> GlassOptionButton {
        let target = DockEndAction(action)
        let button = GlassOptionButton.make(symbol: NSImage(systemSymbolName: symbol, accessibilityDescription: name), name: name, target: target, action: #selector(run))
        button.retainedTarget = target
        return button
    }
}
