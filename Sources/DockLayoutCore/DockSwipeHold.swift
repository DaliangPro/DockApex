import Foundation

/// 三指竖滑（调度中心、当前 App 的所有窗口）一开始就先按住藏着的系统 Dock，不等画布上屏。
/// 12-27 实测：手势开始后 36～59 毫秒系统 Dock 就露出来；上滑的画布约 55 毫秒上屏；
/// 下滑的来得更晚，按日志推断要等手指离开。
/// 画布出来以后照旧等画布退场再放开；一直没有画布（系统关了这个手势、滑到一半取消）就自己放开。
struct DockSwipeHold: Sendable {
    /// 手势事件里的方向与阶段（系统未公开，与触控板事件实测一致）。
    static let vertical: Int64 = 2
    static let began: Int64 = 1, changed: Int64 = 2, ended: Int64 = 4, cancelled: Int64 = 8
    /// 手指离开后再等画布这么久。
    static let tail: TimeInterval = 0.4
    /// 收不到结束事件时的上限，从最后一次移动算起。
    static let stall: TimeInterval = 3

    private var deadline: TimeInterval?
    private var isTracking = false

    mutating func receive(direction: Int64, phase: Int64, now: TimeInterval) {
        guard direction == Self.vertical else { return }
        switch phase {
        case Self.began: isTracking = true; deadline = now + Self.stall
        case Self.changed where isTracking: deadline = now + Self.stall
        case Self.ended where isTracking, Self.cancelled where isTracking: isTracking = false; deadline = now + Self.tail
        default: break
        }
    }

    func isHolding(now: TimeInterval) -> Bool { deadline.map { now < $0 } ?? false }
}
