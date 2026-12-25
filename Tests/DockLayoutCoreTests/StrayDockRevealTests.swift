import XCTest
@testable import DockLayoutCore

final class StrayDockRevealTests: XCTestCase {
    /// 从 start 起每 2 毫秒采样一次，返回该核对的时刻。
    private func run(_ reveal: inout StrayDockReveal, from start: Double, to end: Double, shown: Bool = true, expected: Bool = false) -> [Double] {
        stride(from: start, to: end, by: 0.002).filter { reveal.update(now: $0, isShown: shown, isExpected: expected) }
    }

    func testRevealIsCheckedAtOnceThenWatchedClosely() {
        var reveal = StrayDockReveal()
        XCTAssertTrue(run(&reveal, from: 0, to: 1, shown: false).isEmpty)
        let hits = run(&reveal, from: 1, to: 1.2)
        XCTAssertEqual(hits[0], 1, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(hits.count, 10)
        XCTAssertLessThanOrEqual(hits.count, 14)
    }

    func testExpectedRevealIsLeftAloneUntilItOutstays() {
        var reveal = StrayDockReveal()
        XCTAssertTrue(run(&reveal, from: 0, to: 5, expected: true).isEmpty)
        XCTAssertEqual(run(&reveal, from: 5, to: 5.1).first ?? 0, 5, accuracy: 0.001)
    }

    func testLingeringRevealIsRecheckedSparingly() {
        var reveal = StrayDockReveal()
        _ = run(&reveal, from: 0, to: 0.2)
        XCTAssertEqual(run(&reveal, from: 0.21, to: 2).count, 2)
        XCTAssertTrue(run(&reveal, from: 2, to: 2.01, shown: false).isEmpty)
        XCTAssertEqual(run(&reveal, from: 3, to: 3.01).count, 1)
    }

    /// 数值取自本机：尺寸 37 时藏着在 y -51，露出时在 y 6，厚 51。
    func testBarVisibilityFollowsActualPosition() {
        let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        XCTAssertFalse(StrayDockReveal.isBarVisible(CGRect(x: 557, y: -51, width: 1446, height: 51), on: screen, position: .bottom))
        XCTAssertTrue(StrayDockReveal.isBarVisible(CGRect(x: 557, y: 6, width: 1446, height: 51), on: screen, position: .bottom))
        XCTAssertFalse(StrayDockReveal.isBarVisible(CGRect(x: -51, y: 100, width: 51, height: 900), on: screen, position: .left))
        XCTAssertTrue(StrayDockReveal.isBarVisible(CGRect(x: 6, y: 100, width: 51, height: 900), on: screen, position: .left))
        XCTAssertFalse(StrayDockReveal.isBarVisible(CGRect(x: 2560, y: 100, width: 51, height: 900), on: screen, position: .right))
        XCTAssertTrue(StrayDockReveal.isBarVisible(CGRect(x: 2503, y: 100, width: 51, height: 900), on: screen, position: .right))
    }
}
