import XCTest
@testable import DockLayoutCore

final class DockSwipeHoldTests: XCTestCase {
    func testVerticalSwipeHoldsFromTheFirstEvent() {
        var hold = DockSwipeHold()
        XCTAssertFalse(hold.isHolding(now: 1))
        hold.receive(direction: 2, phase: 1, now: 1)
        XCTAssertTrue(hold.isHolding(now: 1))
    }

    func testHoldOutlastsLiftingFingersThenLetsGo() {
        var hold = DockSwipeHold()
        hold.receive(direction: 2, phase: 1, now: 1)
        hold.receive(direction: 2, phase: 2, now: 3.5)
        XCTAssertTrue(hold.isHolding(now: 5))
        hold.receive(direction: 2, phase: 4, now: 5)
        XCTAssertTrue(hold.isHolding(now: 5.2))
        XCTAssertFalse(hold.isHolding(now: 5.5))
    }

    func testCancelledOrLostSwipeLetsGo() {
        var cancelled = DockSwipeHold()
        cancelled.receive(direction: 2, phase: 1, now: 1)
        cancelled.receive(direction: 2, phase: 8, now: 1.1)
        XCTAssertFalse(cancelled.isHolding(now: 1.6))
        var lost = DockSwipeHold()
        lost.receive(direction: 2, phase: 1, now: 1)
        XCTAssertFalse(lost.isHolding(now: 4.1))
    }

    func testHorizontalSwipeAndStrayEventsAreIgnored() {
        var hold = DockSwipeHold()
        hold.receive(direction: 1, phase: 1, now: 1)
        hold.receive(direction: 2, phase: 2, now: 1)
        hold.receive(direction: 2, phase: 4, now: 1)
        XCTAssertFalse(hold.isHolding(now: 1))
    }

    /// 关掉画面后马上再滑：新的一次从头算，不受上一次收尾影响。
    func testNextSwipeStartsOverDuringTheTail() {
        var hold = DockSwipeHold()
        hold.receive(direction: 2, phase: 1, now: 1)
        hold.receive(direction: 2, phase: 4, now: 1.1)
        hold.receive(direction: 2, phase: 1, now: 1.3)
        XCTAssertTrue(hold.isHolding(now: 2))
    }
}
