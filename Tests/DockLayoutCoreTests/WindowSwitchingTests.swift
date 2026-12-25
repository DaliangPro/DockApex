import CoreGraphics
import Foundation
import Testing
@testable import DockLayoutCore

struct WindowSwitchingTests {
    private let spaces: [DesktopWindowList.Space] = [
        .init(id: 1, isFullscreen: false, isCurrent: true), .init(id: 90, isFullscreen: true, isCurrent: false),
        .init(id: 5, isFullscreen: false, isCurrent: false), .init(id: 7, isFullscreen: false, isCurrent: true),
        .init(id: 8, isFullscreen: false, isCurrent: false)]
    private func window(_ number: UInt32, _ pid: Int32 = 10, space: UInt64 = 1, title: String = "窗", size: CGSize = CGSize(width: 800, height: 600)) -> DesktopWindowList.Window {
        .init(number: number, pid: pid, space: space, size: size, title: title)
    }

    @Test func listSurvivesTheTripThroughThePipe() {
        let list = DesktopWindowList(spaces: spaces, windows: [window(3, title: "带 空格;分号|竖线\n换行 😀"), window(4, title: "", size: CGSize(width: 640.5, height: 480))])
        #expect(DesktopWindowList(list.encoded) == list)
        #expect(!list.encoded.contains("\n"))
        #expect(DesktopWindowList(DesktopWindowList().encoded) == DesktopWindowList())
        #expect(DesktopWindowList("") == nil)
    }

    @Test func desktopsAreNumberedAcrossDisplaysWithoutFullscreenPages() {
        let list = DesktopWindowList(spaces: spaces)
        #expect(list.place(of: 1) == .here)
        #expect(list.place(of: 90) == .fullscreen)
        #expect(list.place(of: 5) == .desktop(2))
        #expect(list.place(of: 7) == .here)
        #expect(list.place(of: 8) == .desktop(4))
    }

    @Test func recentFirstThenStackingThenParked() {
        let list = DesktopWindowList(spaces: spaces, windows: [window(1), window(2), window(3, space: 5), window(4, 99), window(5, size: CGSize(width: 30, height: 30)), window(6, 11, title: "")])
        let parked = [SwitchableWindow(number: 20, pid: 10, title: "", size: .zero, place: .minimized), SwitchableWindow(number: 21, pid: 99, title: "x", size: .zero, place: .hidden)]
        let result = SwitchableWindow.arranged(list, parked: parked, names: [10: "甲", 11: "乙"], recent: [20, 3, 2])
        #expect(result.map(\.number) == [3, 2, 1, 6, 20], "用过的在前，没见过的按前后次序，最小化的即使刚用过也在最后；没有 Dock 图标的 App 和小碎窗不列")
        #expect(result.map(\.note) == ["桌面 2", nil, nil, nil, "已最小化"])
        #expect(result[3].title == "乙", "没有标题就写 App 名")
        #expect(result[4].title == "甲")
    }

    @Test func windowOnEveryDesktopIsListedOnceAsHere() {
        let list = DesktopWindowList(spaces: spaces, windows: [window(1, space: 5), window(1, space: 1)])
        let result = SwitchableWindow.arranged(list, parked: [], names: [10: "甲"], recent: [])
        #expect(result.count == 1)
        #expect(result[0].place == .here)
    }

    @Test func recentWindows() {
        var recent = RecentWindows()
        for number in [1, 2, 3, 2, 0, 2] as [UInt32] { recent.use(number) }
        #expect(recent.numbers == [2, 3, 1])
        for number in 1...300 { recent.use(UInt32(number)) }
        #expect(recent.numbers.count == 200)
        #expect(recent.numbers.first == 300)
    }

    @Test func gridKeepsTheAgreedSizes() {
        let area = CGSize(width: 1976, height: 1200)
        #expect(WindowSwitchGrid(count: 3, area: area).columns == 3)
        let full = WindowSwitchGrid(count: 12, area: area)
        #expect(full.columns == 5)
        #expect(full.rows == 3)
        #expect(full.scale == 1)
        #expect(full.tileSize == CGSize(width: 212, height: 161))
        #expect(full.frame(6) == CGRect(x: 220, y: 169, width: 212, height: 161))
        #expect(full.size == CGSize(width: 1076, height: 499))
    }

    @Test func manyWindowsStillFitSmallScreens() {
        for area in [CGSize(width: 1390, height: 820), CGSize(width: 1000, height: 600), CGSize(width: 2480, height: 1290)] {
            for count in 1...40 {
                let grid = WindowSwitchGrid(count: count, area: area)
                #expect(grid.size.width <= area.width + 12, "\(count) 个")
                #expect(grid.size.height <= area.height + 12, "\(count) 个")
                #expect(grid.columns * grid.rows >= count)
            }
        }
    }

    @Test func moves() {
        let grid = WindowSwitchGrid(count: 12, area: CGSize(width: 1976, height: 1200))
        #expect(grid.index(from: 11, .next) == 0)
        #expect(grid.index(from: 0, .previous) == 11)
        #expect(grid.index(from: 1, .down) == 6)
        #expect(grid.index(from: 8, .down) == 11, "下面那行短，停在最后一个")
        #expect(grid.index(from: 11, .down) == 1)
        #expect(grid.index(from: 1, .up) == 11)
        #expect(grid.index(from: 4, .up) == 11)
        #expect(grid.index(from: 7, .up) == 2)
        let row = WindowSwitchGrid(count: 3, area: CGSize(width: 1976, height: 1200))
        #expect(row.index(from: 1, .down) == 1, "只有一行时上下不动")
        #expect(WindowSwitchGrid(count: 1, area: .zero).index(from: 0, .next) == 0)
    }

    @Test func start() {
        #expect(WindowSwitchGrid.start(count: 5, backward: false, currentIsFirst: true) == 1)
        #expect(WindowSwitchGrid.start(count: 5, backward: false, currentIsFirst: false) == 0, "眼前没有窗口时直接选最近的")
        #expect(WindowSwitchGrid.start(count: 5, backward: true, currentIsFirst: true) == 4)
        #expect(WindowSwitchGrid.start(count: 1, backward: false, currentIsFirst: true) == 0)
    }

    @Test func optionIsOnUntilTurnedOff() throws {
        let old = try JSONDecoder().decode(ShelfOptions.self, from: JSONEncoder().encode(ShelfOptions()))
        #expect(old.windowSwitcher == nil)
    }
}
