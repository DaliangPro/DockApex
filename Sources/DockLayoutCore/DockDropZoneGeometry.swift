import CoreGraphics
import Foundation

/// 拖着文件在应用栏附近停一会儿，才弹出投放区。只是路过不弹，正对着别的图标（要放进那个 App）也不弹。
struct DockDropZoneDwell: Equatable, Sendable {
    /// 停多久才弹。
    static let delay: TimeInterval = 0.3
    /// 手会微微抖动，挪动不超过这个距离仍算停着。
    static let tolerance: CGFloat = 10
    /// 应用栏上方多高以内算附近。
    static let reach: CGFloat = 105
    /// 弹出后再多留的余量，指针在边上来回时不会忽开忽关。
    static let slack: CGFloat = 26

    private var rest: CGPoint?
    private var since: TimeInterval = 0

    /// 每次指针移动或定时调用；eligible 表示此刻停在能弹的地方。返回是否该弹了。
    mutating func update(at point: CGPoint, time: TimeInterval, eligible: Bool) -> Bool {
        guard eligible else { rest = nil; return false }
        guard let rest, hypot(point.x - rest.x, point.y - rest.y) <= Self.tolerance else {
            rest = point; since = time
            return false
        }
        return time - since >= Self.delay
    }

    mutating func reset() { rest = nil }

    /// 应用栏附近：左右不超出应用栏，下面到屏幕边，上面留 reach。坐标以左下为原点。
    static func isNear(_ point: CGPoint, bar: CGRect) -> Bool {
        point.x >= bar.minX && point.x <= bar.maxX && point.y >= bar.minY - 12 && point.y <= bar.maxY + reach
    }

    /// 弹出后还要不要留着：在附近或投放区周围都算。
    static func keeps(_ point: CGPoint, bar: CGRect, zone: CGRect) -> Bool {
        let near = CGRect(x: bar.minX, y: bar.minY - 12, width: bar.width, height: bar.height + 12 + reach)
        return near.insetBy(dx: -slack, dy: -slack).contains(point) || zone.insetBy(dx: -slack, dy: -slack).contains(point)
    }
}

/// 投放区里两格的位置（以左下为原点）：左边放进收纳栏，右边隔空投送。
enum DockDropZoneLayout {
    static let cell = CGSize(width: 130, height: 70)
    static let gap: CGFloat = 10, side: CGFloat = 16, top: CGFloat = 11, bottom: CGFloat = 10
    static let radius: CGFloat = 17
    static let size = CGSize(width: side * 2 + cell.width * 2 + gap, height: top + cell.height + bottom)

    static func cellFrame(_ index: Int) -> CGRect {
        CGRect(x: side + CGFloat(index) * (cell.width + gap), y: bottom, width: cell.width, height: cell.height)
    }

    /// 指针落在哪一格；两格之间和四周一圈也算，不必对得很准。
    static func index(at point: CGPoint) -> Int? {
        guard CGRect(origin: .zero, size: size).contains(point) else { return nil }
        return point.x < size.width / 2 ? 0 : 1
    }
}
