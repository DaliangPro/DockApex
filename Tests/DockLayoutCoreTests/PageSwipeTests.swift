import CoreGraphics
import Foundation
import Testing
@testable import DockLayoutCore

/// 横着划 distance，每 8 毫秒一步共十步；held 为松手前停多久。返回途中最后的位置和松手的结果。
private func swipe(_ distance: CGFloat, dy: CGFloat = 0, held: TimeInterval = 0.2, from offset: CGFloat = 0, index: Int = 1, count: Int = 3, cancelled: Bool = false) -> (PageSwipe.Action, PageSwipe.Action) {
    var swipe = PageSwipe(pitch: 300), time = 10.0, moved = PageSwipe.Action.hold
    _ = swipe.feed(dx: 0, dy: 0, phase: .began, precise: true, time: time, index: index, count: count, offset: offset)
    for _ in 0..<10 { time += 0.008; moved = swipe.feed(dx: distance / 10, dy: dy / 10, phase: .changed, precise: true, time: time, index: index, count: count, offset: offset) }
    return (moved, swipe.feed(dx: 0, dy: 0, phase: cancelled ? .cancelled : .ended, precise: true, time: time + held, index: index, count: count, offset: offset))
}
private func step(_ action: PageSwipe.Action) -> Int? { if case .settle(let step, _) = action { step } else { nil } }

@Test func `页面跟着手指走，过三分之一才换`() {
    #expect(swipe(-120).0 == .move(-120))
    #expect(step(swipe(-120).1) == 1 && step(swipe(120).1) == -1)
    #expect(step(swipe(-60).1) == 0)
    #expect(step(swipe(-200, cancelled: true).1) == 0)
}

@Test func `快甩一下短距离也换`() {
    #expect(step(swipe(-60, held: 0).1) == 1)
    #expect(step(swipe(-20, held: 0).1) == 0)
}

@Test func `两头拉不动，也不换`() {
    guard case .move(let pulled) = swipe(200, index: 0).0 else { Issue.record("要跟着动"); return }
    #expect(pulled > 0 && pulled < 100)
    #expect(step(swipe(200, index: 0).1) == 0 && step(swipe(-200, index: 2).1) == 0)
}

@Test func `竖着划交回系统，接住没停稳的照样归位`() {
    #expect(swipe(20, dy: 120).0 == .pass && swipe(20, dy: 120).1 == .pass)
    #expect(step(swipe(0, from: 40).1) == 0)
    #expect(swipe(-50, from: -100).0 == .move(-150))
}

@Test func `上一页还没滑到位就接着划`() {
    #expect(step(swipe(-160, from: 150).1) == 1)
    #expect(step(swipe(-60, from: 150).1) == 0)
    #expect(step(swipe(60, from: 150).1) == -1)
}

@Test func `滚轮一格换一个，连着滚不会一下跑到头`() {
    var swipe = PageSwipe(pitch: 300)
    func wheel(_ dy: CGFloat, at time: TimeInterval, index: Int, precise: Bool = false) -> Int? {
        step(swipe.feed(dx: 0, dy: dy, phase: .none, precise: precise, time: time, index: index, count: 3, offset: 0))
    }
    #expect(wheel(-1, at: 1, index: 0) == 1)
    #expect(wheel(-1, at: 1.05, index: 1) == nil)
    #expect(wheel(-1, at: 1.3, index: 1) == 1)
    #expect(wheel(-1, at: 2, index: 2) == nil)
    #expect(wheel(1, at: 3, index: 2) == -1)
    #expect(wheel(-15, at: 5, index: 0, precise: true) == nil && wheel(-15, at: 5.01, index: 0, precise: true) == nil)
    #expect(wheel(-15, at: 5.02, index: 0, precise: true) == 1)
}
