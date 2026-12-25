import Foundation

/// 使用 AppKit 坐标计算可推边的区域；相邻屏幕之间的通道始终放行。
enum NativeDockPlacement {
    static func exposedSegments(on frame: CGRect, otherFrames: [CGRect], position: DockPosition) -> [ClosedRange<CGFloat>] {
        guard frame.width > 0, frame.height > 0 else { return [] }
        let horizontal = position == .bottom
        var segments = [horizontal ? frame.minX...frame.maxX : frame.minY...frame.maxY]
        for other in otherFrames {
            let touches: Bool
            switch position {
            case .bottom: touches = abs(other.maxY - frame.minY) < 1
            case .left: touches = abs(other.maxX - frame.minX) < 1
            case .right: touches = abs(other.minX - frame.maxX) < 1
            }
            guard touches else { continue }
            let lower = horizontal ? max(frame.minX, other.minX) : max(frame.minY, other.minY)
            let upper = horizontal ? min(frame.maxX, other.maxX) : min(frame.maxY, other.maxY)
            guard upper > lower else { continue }
            segments = segments.flatMap { segment -> [ClosedRange<CGFloat>] in
                guard upper > segment.lowerBound, lower < segment.upperBound else { return [segment] }
                var remainder: [ClosedRange<CGFloat>] = []
                if lower > segment.lowerBound { remainder.append(segment.lowerBound...lower) }
                if upper < segment.upperBound { remainder.append(upper...segment.upperBound) }
                return remainder
            }
        }
        return segments
    }
}
