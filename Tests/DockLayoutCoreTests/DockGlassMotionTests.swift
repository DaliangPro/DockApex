import CoreGraphics
import Testing
@testable import DockLayoutCore

struct DockGlassMotionTests {
    private let bar: ClosedRange<CGFloat> = 0...900
    private let frame = 1.0 / 120

    private func opened(_ height: CGFloat = 190, center: CGFloat = 400, width: CGFloat = 180, seconds: Double = 1) -> DockGlassMotion {
        var motion = DockGlassMotion(); motion.open(center: center, idle: true, fresh: true)
        for _ in 0..<Int(seconds / frame) { _ = motion.step(minX: center - width / 2, maxX: center + width / 2, height: height, closing: false, straight: false, delta: frame, reduceMotion: false) }
        return motion
    }

    @Test func 弹出冲过头约百分之九后停在目标() {
        for height in [CGFloat(120), 190, 400] {
            var motion = DockGlassMotion(), peak: CGFloat = 0
            motion.open(center: 400, idle: true, fresh: true)
            for _ in 0..<180 {
                do { let going = motion.step(minX: 310, maxX: 490, height: height, closing: false, straight: false, delta: frame, reduceMotion: false); #expect(going) }
                peak = max(peak, motion.height.value)
            }
            #expect(abs(peak / height - 1.09) < 0.015)
            #expect(peak < height * DockGlassMotion.headroom)
            #expect(motion.settled); #expect(motion.height.value == height); #expect(motion.reveal == 1)
            #expect(motion.waist(in: bar).left == 0); #expect(motion.waist(in: bar).right == 0)
            #expect(!motion.isOpening)
        }
    }

    @Test func 刚冒出时有细腰而内容还没出现() {
        let early = opened(seconds: 0.07)
        #expect(early.waist(in: bar).left > 8); #expect(early.reveal == 0)
        #expect(abs(early.waist(in: bar).left - (early.waist(in: bar).right)) < 0.01)
        #expect(early.waist(in: bar).left + early.waist(in: bar).right < early.right.value - early.left.value)
    }

    @Test func 贴着端头或伸出端头时没有细腰() {
        var motion = DockGlassMotion(); motion.open(center: 30, idle: true, fresh: true)
        for _ in 0..<14 { _ = motion.step(minX: -44, maxX: 180, height: 190, closing: false, straight: false, delta: frame, reduceMotion: false) }
        #expect(motion.left.value < 0)
        #expect(motion.waist(in: bar).right == 0)
    }

    @Test func 收起保持宽度且没有细腰() {
        var motion = opened(), frames = 0
        motion.beginClosing()
        while motion.step(minX: 310, maxX: 490, height: 190, closing: true, straight: false, delta: frame, reduceMotion: false) {
            frames += 1
            #expect(abs(motion.right.value - motion.left.value - 180) < 0.5)
            #expect(motion.waist(in: bar).left == 0)
            #expect(motion.height.value <= 190.01)
            #expect(frames < 60)
        }
        #expect(abs(Double(frames) * frame - 0.2) < 0.05)
        #expect(motion.height.velocity < -300)
    }

    @Test func 收到一半再展开接着走() {
        var motion = opened(); motion.beginClosing()
        for _ in 0..<12 { _ = motion.step(minX: 310, maxX: 490, height: 190, closing: true, straight: false, delta: frame, reduceMotion: false) }
        let height = motion.height.value, reveal = motion.reveal
        #expect(reveal > 0); #expect(reveal < 1)
        motion.open(center: 400, idle: false, fresh: false)
        #expect(motion.height.value == height); #expect(motion.reveal == reveal)
        for _ in 0..<180 { _ = motion.step(minX: 310, maxX: 490, height: 190, closing: false, straight: false, delta: frame, reduceMotion: false) }
        #expect(motion.settled); #expect(motion.height.value == 190)
    }

    @Test func 停稳后改高度用原来那组弹簧() {
        var motion = opened()
        motion.resize(to: 260); #expect(motion.height.stiffness == 462); #expect(motion.height.damping == 34)
        motion.resize(to: 100); #expect(motion.height.stiffness == 700)
        var opening = opened(seconds: 0.05)
        opening.resize(to: 260); #expect(opening.height.damping == 25.5)
    }

    @Test func 换成更矮的内容时不冲过头() {
        var motion = opened(300); motion.open(center: 500, idle: false, fresh: true); motion.resize(to: 120)
        for _ in 0..<180 {
            _ = motion.step(minX: 410, maxX: 590, height: 120, closing: false, straight: false, delta: frame, reduceMotion: false)
            #expect(motion.height.value > 119)
        }
        #expect(motion.settled)
    }

    @Test func 减弱动态效果时直接到位() {
        var motion = DockGlassMotion(); motion.open(center: 400, idle: true, fresh: true)
        do { let going = motion.step(minX: 310, maxX: 490, height: 190, closing: false, straight: false, delta: frame, reduceMotion: true); #expect(going) }
        #expect(motion.height.value == 190); #expect(motion.reveal == 1); #expect(motion.waist(in: bar).left == 0)
        do { let going = motion.step(minX: 310, maxX: 490, height: 190, closing: true, straight: false, delta: frame, reduceMotion: true); #expect(!going) }
    }

    @Test func 栏边凹下约四点再弹平() throws {
        var dent = try #require(DockGlassDent(minX: 310, maxX: 490, barWidth: 900, corner: 22, speed: 420))
        var peak: CGFloat = 0, low: CGFloat = 0, frames = 0
        while dent.step(frame) { peak = max(peak, dent.depth); low = min(low, dent.depth); frames += 1; #expect(frames < 100) }
        #expect(abs(peak - 4) < 0.6); #expect(low < -0.3); #expect(low > -1.6)
        #expect(Double(frames) * frame < 0.55)
    }

    @Test func 弹动不越过圆角且窄栏不弹() throws {
        var dent = try #require(DockGlassDent(minX: -44, maxX: 180, barWidth: 900, corner: 22, speed: 420))
        _ = dent.step(frame)
        #expect(dent.center - dent.halfWidth >= 25.9)
        #expect(dent.offset(at: dent.center - dent.halfWidth) == 0)
        #expect(dent.offset(at: dent.center) > 0)
        #expect(DockGlassDent(minX: 0, maxX: 80, barWidth: 120, corner: 22, speed: 420) == nil)
    }

    @Test func 两端伸出的部分跟着高度缩回端头() {
        #expect(DockGlassMotion.overhang(80, height: 200, full: 200) == 80)
        #expect(DockGlassMotion.overhang(44, height: 200, full: 200) == 44)
        #expect(DockGlassMotion.overhang(80, height: 30, full: 200) == 30)
        #expect(DockGlassMotion.overhang(80, height: 10, full: 200) == 10)
        #expect(DockGlassMotion.overhang(80, height: -3, full: 200) == 0)
        #expect(DockGlassMotion.overhang(12, height: 60, full: 200) == 12)
        // 矮菜单停稳后也要伸到位，途中仍按高度收小。
        #expect(DockGlassMotion.overhang(124, height: 65, full: 65) == 124)
        #expect(abs(DockGlassMotion.overhang(124, height: 13, full: 65) - 24.8) < 0.001)
        #expect(DockGlassMotion.overhang(124, height: 70, full: 65) == 124)
        // 端头以内离得很近时齐平，还远着时原样。
        #expect(DockGlassMotion.overhang(-8, height: 12, full: 200) == 0)
        #expect(DockGlassMotion.overhang(-60, height: 12, full: 200) == -60)
    }
}
