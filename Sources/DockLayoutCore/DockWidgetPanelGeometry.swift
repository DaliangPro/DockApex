import CoreGraphics
import Foundation

/// 小组件展开面板的位置（AppKit 屏幕坐标）。不依赖 AppKit，便于单测。
/// 应用栏在底部且小组件够宽（4 格）时，面板与小组件左右对齐、同宽，浮在玻璃上方，不带箭头，从小组件处长出来；
/// 小组件太窄（1、2 格）或应用栏在左右两侧时，面板取最小宽度、居中对准小组件并带箭头（与文件堆栈一致）。
enum DockWidgetPanelGeometry {
    struct Layout: Equatable, Sendable {
        /// 面板主体（不含箭头）。
        var frame: CGRect
        var showsArrow: Bool
    }

    /// 面板最小宽度：约等于 tilesize 37 时 4 格的宽度（154 点），再留一点余量放文字。
    static let minimumWidth: CGFloat = 160
    /// 同宽面板离小组件上沿的距离。
    static let alignedGap: CGFloat = 8
    /// 带箭头面板主体离入口的距离（与 PopupPresentation 的箭头深度配合，箭尖离入口约 2 点）。
    static let arrowGap: CGFloat = 12

    static func layout(anchor: CGRect, contentHeight: CGFloat, position: DockPosition, visible: CGRect,
                       minimumWidth: CGFloat = Self.minimumWidth) -> Layout {
        let margin: CGFloat = 12
        let height = max(1, min(contentHeight, visible.height - margin * 2))
        let aligned = position == .bottom && anchor.width >= minimumWidth * 0.9
        let width = min(aligned ? anchor.width : max(minimumWidth, anchor.width), max(1, visible.width - margin * 2))
        let desired: CGPoint
        switch position {
        case .bottom:
            desired = CGPoint(x: aligned ? anchor.minX : anchor.midX - width / 2,
                              y: anchor.maxY + (aligned ? alignedGap : arrowGap))
        case .left: desired = CGPoint(x: anchor.maxX + arrowGap, y: anchor.midY - height / 2)
        case .right: desired = CGPoint(x: anchor.minX - arrowGap - width, y: anchor.midY - height / 2)
        }
        let origin = CGPoint(x: min(max(visible.minX + margin, desired.x), visible.maxX - width - margin),
                             y: min(max(visible.minY + margin, desired.y), visible.maxY - height - margin))
        return Layout(frame: CGRect(origin: origin, size: CGSize(width: width, height: height)), showsArrow: !aligned)
    }
}
