import CoreGraphics
import Foundation

/// 左右滑动换页的规则：触控板和妙控鼠标上页面跟着手指走，松手看位置和速度决定换不换；普通滚轮一格换一页。
struct PageSwipe {
    enum Phase { case began, changed, ended, cancelled, momentum, none }
    enum Action: Equatable {
        /// 不归换页管，交回系统。
        case pass
        /// 收下但什么都不做。
        case hold
        /// 页面从停稳的位置移开多少，右为正。
        case move(CGFloat)
        /// 松手：-1 上一页，1 下一页，0 弹回；velocity 是松手时每秒多少点。
        case settle(Int, velocity: CGFloat)
    }
    private enum Axis { case undecided, horizontal, vertical }

    /// 一页的宽度。
    var pitch: CGFloat
    private var axis = Axis.undecided, base: CGFloat = 0, sum = CGSize.zero, velocity: CGFloat = 0, last: TimeInterval = 0
    private var wheel: CGFloat = 0, stepped = -TimeInterval.infinity

    init(pitch: CGFloat) { self.pitch = pitch }

    /// offset 是此刻页面离停稳位置多远（上一次还没滑到位就接着滑时不为 0）。
    mutating func feed(dx: CGFloat, dy: CGFloat, phase: Phase, precise: Bool, time: TimeInterval, index: Int, count: Int, offset: CGFloat) -> Action {
        switch phase {
        case .began:
            axis = .undecided; base = offset; sum = CGSize(width: dx, height: dy); velocity = 0; last = time
            return .hold
        case .changed:
            sum.width += dx; sum.height += dy
            let gap = time - last; last = time
            if gap > 0 { velocity += (dx / gap - velocity) * min(1, gap / 0.03) }
            if axis == .undecided, hypot(sum.width, sum.height) >= 3 { axis = abs(sum.width) > abs(sum.height) ? .horizontal : .vertical }
            switch axis {
            case .undecided: return .hold
            case .vertical: return .pass
            case .horizontal: return .move(resisted(base + sum.width, index: index, count: count))
            }
        case .ended, .cancelled:
            defer { axis = .undecided }
            guard axis == .horizontal || base != 0 else { return .pass }
            // 停住再松手的不算甩。先看这一次划了多少：上一页还没滑到位就接着划，剩下的那段不能抵掉这一次。
            let speed = time - last > 0.08 ? 0 : velocity, place = base + sum.width, reach = sum.width + speed * 0.12
            let toward = phase == .cancelled ? 0 : abs(reach) >= pitch * 0.35 ? reach : abs(place) > pitch * 0.5 ? place : 0
            let step = toward == 0 ? 0 : toward > 0 ? -1 : 1
            return .settle((0..<count).contains(index + step) ? step : 0, velocity: speed)
        case .momentum: return .hold
        case .none:
            // 没有手指起落的滚轮：横竖都行，往下、往右是下一页。
            let delta = abs(dx) > abs(dy) ? dx : dy
            guard delta != 0 else { return .hold }
            if wheel * delta < 0 || time - last > 0.4 { wheel = 0 }
            last = time; wheel += precise ? delta : (delta > 0 ? 40 : -40)
            guard abs(wheel) >= 40, time - stepped >= 0.22 else { return .hold }
            let step = wheel > 0 ? -1 : 1
            wheel = 0
            guard (0..<count).contains(index + step) else { return .hold }
            stepped = time
            return .settle(step, velocity: 0)
        }
    }

    /// 两头没有页了：越拉越紧。
    private func resisted(_ offset: CGFloat, index: Int, count: Int) -> CGFloat {
        guard offset > 0 ? index == 0 : index == count - 1 else { return min(max(offset, -pitch), pitch) }
        let pull = abs(offset) * 0.55
        return (offset > 0 ? 1 : -1) * pull * pitch / (pull + pitch)
    }
}
