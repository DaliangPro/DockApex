import CoreGraphics
import Foundation

/// 判断藏着的系统 Dock 是不是自己露了出来、该不该收回去（12-24 打开迅雷影音时露出约 6 秒，和应用栏重叠）。
/// 这时自动隐藏的开关仍是开的，读开关看不出来：先看它的窗口在不在屏上，再读它那一条的实际位置。
/// 有 App 的图标在弹跳提醒时窗口也会上屏，但整条没有滑出来，不用收。
struct StrayDockReveal: Sendable {
    /// 一上屏就核对；整条可能晚一两拍才滑出来，刚上屏的这段时间里接着勤看。
    static let watch: TimeInterval = 0.2
    static let quickRetry: TimeInterval = 0.016
    /// 之后还在屏上就隔这么久再核对一次。
    static let retry: TimeInterval = 0.8

    private var shownSince: TimeInterval?
    private var lastCheck: TimeInterval?

    init() {}

    /// 每次采样调用；返回 true 时应核对一次系统 Dock 的位置。
    /// - Parameter isExpected: 本应用自己在调整系统 Dock，或正在调度中心，此时露出是正常的。
    mutating func update(now: TimeInterval, isShown: Bool, isExpected: Bool) -> Bool {
        guard isShown else { self = Self(); return false }
        guard !isExpected else { shownSince = nil; return false }
        let since = shownSince ?? now
        shownSince = since
        let interval = now - since < Self.watch ? Self.quickRetry : Self.retry
        guard lastCheck.map({ now - $0 >= interval }) ?? true else { return false }
        lastCheck = now
        return true
    }

    /// 系统 Dock 那一条（AppKit 坐标）是否伸进了所在屏。藏着时整条在屏外；四舍五入的一两点不算。
    static func isBarVisible(_ bar: CGRect, on screen: CGRect, position: DockPosition) -> Bool {
        let depth: CGFloat
        switch position {
        case .bottom: depth = bar.maxY - screen.minY
        case .left: depth = bar.maxX - screen.minX
        case .right: depth = screen.maxX - bar.minX
        }
        return depth > 4
    }
}
