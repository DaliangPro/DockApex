import CoreGraphics
import Foundation

/// 弹簧，按固定小步推进，帧率高低结果相同。
public struct DockSpring: Sendable {
    public var value: CGFloat, target: CGFloat, velocity: CGFloat = 0
    /// 默认这一组用在展开之后改尺寸，略微过冲；面板里撑开的菜单也用它，两边才始终齐平。
    public var stiffness: CGFloat = 462, damping: CGFloat = 34

    public init(value: CGFloat, target: CGFloat, stiffness: CGFloat = 462, damping: CGFloat = 34) {
        self.value = value; self.target = target; self.stiffness = stiffness; self.damping = damping
    }

    public var settled: Bool { abs(value - target) < 0.2 && abs(velocity) < 4 }

    public mutating func step(_ delta: TimeInterval) {
        var left = CGFloat(min(delta, 0.05))
        while left > 0 {
            let d = min(left, 1.0 / 480); left -= d
            velocity += ((target - value) * stiffness - velocity * damping) * d
            value += velocity * d
        }
        if settled { value = target; velocity = 0 }
    }

    public mutating func jump(to next: CGFloat) { value = next; target = next; velocity = 0 }
    public mutating func tune(_ stiffness: CGFloat, _ damping: CGFloat) { self.stiffness = stiffness; self.damping = damping }
}

/// 从应用栏玻璃里长出与收回的动作（12-23 用户在对比网页里选定）。
/// 弹出：高度冲过头约 9%，贴着应用栏的腰慢半拍跟上，内容等玻璃成形再显出来。
/// 收起：整块保持原来的宽度直接收进应用栏，不收细、不缩成小鼓包；收到底时应用栏上沿往下凹一下再弹平。
public struct DockGlassMotion: Sendable {
    public var left = DockSpring(value: 0, target: 0), right = DockSpring(value: 0, target: 0)
    public var neckLeft = DockSpring(value: 0, target: 0), neckRight = DockSpring(value: 0, target: 0)
    public var height = DockSpring(value: 0, target: 0)
    /// 内容显出多少，0…1。
    public private(set) var reveal: CGFloat = 0
    /// 刚展开、还没停稳：这段时间改尺寸仍按展开的弹簧走。
    public private(set) var isOpening = false

    /// 冲过头的部分连同一点余量，窗口要多留的倍数。
    public static let headroom: CGFloat = 1.12
    static let waistLimit: CGFloat = 36

    public init() { rest() }

    public var settled: Bool { left.settled && right.settled && neckLeft.settled && neckRight.settled && height.settled }

    /// 展开；idle 表示之前没有任何内容，从图标上方鼓起。fresh 表示换了内容，要重新显出来。
    public mutating func open(center: CGFloat, idle: Bool, fresh: Bool) {
        if idle {
            left.jump(to: center - 22); right.jump(to: center + 22)
            neckLeft.jump(to: center - 16); neckRight.jump(to: center + 16)
            height.jump(to: 0)
        }
        if idle || fresh { reveal = 0 }
        isOpening = true
        height.tune(445, 25.5)
        left.tune(520, 30); right.tune(520, 30)
        neckLeft.tune(300, 33); neckRight.tune(300, 33)
    }

    /// 上面又接了一截内容：只有高度弹，左右不收腰。
    public mutating func rise() { isOpening = true; height.tune(445, 25.5) }

    /// 展开着改高度，或换成别的内容：变矮时不回弹，免得切掉最上面一行。
    public mutating func resize(to next: CGFloat) {
        guard next != height.target else { return }
        if next < max(height.target, height.value) { height.tune(700, 53) } else if !isOpening { height.tune(462, 34) }
    }

    public mutating func beginClosing() {
        isOpening = false
        height.tune(230, 24)
        left.tune(230, 28); right.tune(230, 28)
        neckLeft.tune(1600, 80); neckRight.tune(1600, 80)
    }

    /// 推进一帧。straight 表示这一刻不能有细腰（旁边展开着子项）。收完时返回 false。
    public mutating func step(minX: CGFloat, maxX: CGFloat, height target: CGFloat, closing: Bool, straight: Bool,
                              delta: TimeInterval, reduceMotion: Bool) -> Bool {
        left.target = minX; right.target = maxX
        neckLeft.target = minX; neckRight.target = maxX
        height.target = closing ? (reduceMotion ? 0 : -16) : target
        if reduceMotion {
            for path in [\DockGlassMotion.left, \.right, \.neckLeft, \.neckRight, \.height] { self[keyPath: path].jump(to: self[keyPath: path].target) }
            reveal = closing ? 0 : 1; isOpening = false
            return !closing
        }
        left.step(delta); right.step(delta); height.step(delta)
        if straight {
            neckLeft.jump(to: left.value); neckRight.jump(to: right.value)
        } else {
            // 还没停稳就收起：腰很快撑直，不在一帧里跳直。
            if closing { neckLeft.target = left.value; neckRight.target = right.value }
            neckLeft.step(delta); neckRight.step(delta)
        }
        if closing {
            reveal = min(reveal, max(0, min(1, height.value / max(1, target))))
            return height.value > 0.5
        }
        if height.value > target * 0.62 || reveal > 0 { reveal = min(1, reveal + CGFloat(delta / 0.16)) }
        if settled { rest() }
        return true
    }

    private mutating func rest() {
        isOpening = false
        height.tune(462, 34); left.tune(620, 44); right.tune(620, 44); neckLeft.tune(620, 44); neckRight.tune(620, 44)
    }

    /// 腰比上半截窄多少（左、右）。靠近应用栏端头时跟着收小，端头那一侧要与应用栏的侧边连成一条线。
    public func waist(in bar: ClosedRange<CGFloat>) -> (left: CGFloat, right: CGFloat) {
        let edge = min(left.value - bar.lowerBound, bar.upperBound - right.value)
        let limit = max(0, min(Self.waistLimit, height.value * 0.34, edge, (right.value - left.value) * 0.3))
        return (min(limit, max(0, neckLeft.value - left.value)), min(limit, max(0, right.value - neckRight.value)))
    }

    /// 两端的图标：玻璃此刻伸出应用栏端头多少（负数是还在端头以内）。应用栏跟着加宽，刚冒出和快收完时按高度收小，不突然变宽；
    /// full 是停稳后的高度，长到这么高时一定伸到位：只有两三行的矮菜单也要伸得和高的一样宽，否则左边的内容会被切掉。
    /// 在端头以内又离得很近时直接齐平，不出现小豁口。
    public static func overhang(_ wanted: CGFloat, height: CGFloat, full: CGFloat) -> CGFloat {
        wanted > 0 ? min(wanted, max(0, height) * max(1, wanted / max(1, full))) : wanted > -14 ? 0 : wanted
    }

    /// 内容的不透明度：细腰还在时压着，免得两侧的内容露在玻璃外。
    public func contentAlpha(waist: CGFloat) -> CGFloat { reveal * max(0, 1 - waist / 26) }
}

/// 收到底时应用栏上沿的一下弹动：往下凹、弹回、停。
public struct DockGlassDent: Sendable, Equatable {
    /// 应用栏玻璃自己的坐标。
    public let center: CGFloat
    public let halfWidth: CGFloat
    public private(set) var depth: CGFloat = 0
    private var velocity: CGFloat

    /// speed 是收到底那一刻的速度，刚展开一点就收起的弹得轻；放不下时返回 nil。
    public init?(minX: CGFloat, maxX: CGFloat, barWidth: CGFloat, corner: CGFloat, speed: CGFloat) {
        let low = corner + 4, high = barWidth - corner - 4
        guard high - low >= 120 else { return nil }
        let half = min((maxX - minX) / 2 + 44, (high - low) / 2)
        halfWidth = half
        center = min(max((minX + maxX) / 2, low + half), high - half)
        velocity = 160 * min(1, max(0, speed) / 380)
    }

    /// 返回还在不在动。
    public mutating func step(_ delta: TimeInterval) -> Bool {
        var left = CGFloat(min(delta, 0.05))
        while left > 0 {
            let d = min(left, 1.0 / 480); left -= d
            velocity += (-depth * 480 - velocity * 18) * d
            depth += velocity * d
        }
        return abs(depth) > 0.12 || abs(velocity) > 4
    }

    /// 横向某处上沿往下移多少；两头平缓地回到原位。
    public func offset(at x: CGFloat) -> CGFloat {
        let u = (x - center) / halfWidth
        guard abs(u) < 1 else { return 0 }
        let k = 1 - u * u
        return depth * k * k
    }
}
