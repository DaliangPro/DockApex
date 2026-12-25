import CoreGraphics
import Testing
@testable import DockLayoutCore

private let bar = CGRect(x: 400, y: 6, width: 900, height: 50)

/// #expect 里不能直接调用会改自身的方法，包一层。
private final class Probe {
    private var dwell = DockDropZoneDwell()
    func update(at point: CGPoint, time: Double, eligible: Bool) -> Bool { dwell.update(at: point, time: time, eligible: eligible) }
}

@Test func `停够 0.3 秒才弹`() {
    let dwell = Probe()
    let point = CGPoint(x: 800, y: 100)
    #expect(!dwell.update(at: point, time: 0, eligible: true))
    #expect(!dwell.update(at: point, time: 0.29, eligible: true))
    #expect(dwell.update(at: point, time: 0.3, eligible: true))
}

@Test func `手抖不重新计时，挪开了重新计时`() {
    let dwell = Probe()
    _ = dwell.update(at: CGPoint(x: 800, y: 100), time: 0, eligible: true)
    #expect(!dwell.update(at: CGPoint(x: 806, y: 104), time: 0.2, eligible: true))
    #expect(dwell.update(at: CGPoint(x: 795, y: 98), time: 0.31, eligible: true))
    #expect(!dwell.update(at: CGPoint(x: 815, y: 100), time: 0.4, eligible: true))
    #expect(!dwell.update(at: CGPoint(x: 815, y: 100), time: 0.6, eligible: true))
    #expect(dwell.update(at: CGPoint(x: 815, y: 100), time: 0.71, eligible: true))
}

@Test func `一直慢慢移动不会弹`() {
    let dwell = Probe()
    for step in 0..<100 {
        #expect(!dwell.update(at: CGPoint(x: 500 + CGFloat(step) * 4, y: 90), time: Double(step) * 0.033, eligible: true))
    }
}

@Test func `正对着别的图标不计时，移开后从头算`() {
    let dwell = Probe()
    let point = CGPoint(x: 800, y: 30)
    _ = dwell.update(at: point, time: 0, eligible: true)
    #expect(!dwell.update(at: point, time: 0.5, eligible: false))
    #expect(!dwell.update(at: point, time: 0.6, eligible: true))
    #expect(!dwell.update(at: point, time: 0.8, eligible: true))
    #expect(dwell.update(at: point, time: 0.91, eligible: true))
}

@Test func `附近的范围，弹出后多留一点`() {
    #expect(DockDropZoneDwell.isNear(CGPoint(x: 800, y: 160), bar: bar))
    #expect(DockDropZoneDwell.isNear(CGPoint(x: 800, y: 0), bar: bar))
    #expect(!DockDropZoneDwell.isNear(CGPoint(x: 800, y: 162), bar: bar))
    #expect(!DockDropZoneDwell.isNear(CGPoint(x: 390, y: 100), bar: bar))
    let zone = CGRect(x: 1100, y: 56, width: 302, height: 91)
    #expect(DockDropZoneDwell.keeps(CGPoint(x: 800, y: 180), bar: bar, zone: zone))
    #expect(!DockDropZoneDwell.keeps(CGPoint(x: 800, y: 190), bar: bar, zone: zone))
    // 投放区伸出应用栏右端的那部分也要留着。
    #expect(DockDropZoneDwell.keeps(CGPoint(x: 1420, y: 100), bar: bar, zone: zone))
    #expect(!DockDropZoneDwell.keeps(CGPoint(x: 1430, y: 100), bar: bar, zone: zone))
}

@Test func `两格左右对称，中间和四周也能放`() {
    let size = DockDropZoneLayout.size, left = DockDropZoneLayout.cellFrame(0), right = DockDropZoneLayout.cellFrame(1)
    #expect(left.minX == size.width - right.maxX)
    #expect(right.minX - left.maxX == DockDropZoneLayout.gap)
    #expect(size.height - left.maxY == DockDropZoneLayout.top)
    #expect(DockDropZoneLayout.index(at: CGPoint(x: left.midX, y: left.midY)) == 0)
    #expect(DockDropZoneLayout.index(at: CGPoint(x: right.midX, y: 2)) == 1)
    #expect(DockDropZoneLayout.index(at: CGPoint(x: left.midX, y: size.height + 5)) == nil)
}
