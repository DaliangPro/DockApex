import Foundation
import Testing
@testable import DockLayoutCore

@Test func `LG上笔记本下时只使用LG右侧暴露底边`() {
    let lg = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let laptop = CGRect(x: -63, y: -1329, width: 2056, height: 1329)
    #expect(NativeDockPlacement.exposedSegments(on: lg, otherFrames: [laptop], position: .bottom) == [1993...2560])
}

@Test func `笔记本底边不与LG相接时整段可用`() {
    let lg = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let laptop = CGRect(x: -63, y: -1329, width: 2056, height: 1329)
    #expect(NativeDockPlacement.exposedSegments(on: laptop, otherFrames: [lg], position: .bottom) == [-63...1993])
}

@Test func `底边完全接另一屏时不伪造可归位区域`() {
    let upper = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let lower = CGRect(x: -100, y: -1200, width: 2200, height: 1200)
    #expect(NativeDockPlacement.exposedSegments(on: upper, otherFrames: [lower], position: .bottom).isEmpty)
}

@Test func `多个相邻屏幕遮挡区间取并集`() {
    let screen = CGRect(x: 0, y: 0, width: 2000, height: 1000)
    let a = CGRect(x: 200, y: -500, width: 700, height: 500)
    let b = CGRect(x: 700, y: -500, width: 800, height: 500)
    #expect(NativeDockPlacement.exposedSegments(on: screen, otherFrames: [a, b], position: .bottom) == [0...200, 1500...2000])
}

@Test func `左右侧的跨屏接缝同样不拦截`() {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    let left = CGRect(x: -1000, y: 200, width: 1000, height: 500)
    let right = CGRect(x: 1000, y: 300, width: 1000, height: 500)
    #expect(NativeDockPlacement.exposedSegments(on: screen, otherFrames: [left, right], position: .left) == [0...200, 700...1000])
    #expect(NativeDockPlacement.exposedSegments(on: screen, otherFrames: [left, right], position: .right) == [0...300, 800...1000])
}

@Test func `角点接触及远离边缘的显示器不挡住边缘`() {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 1000)
    let corner = CGRect(x: 1000, y: -500, width: 800, height: 500)
    let distant = CGRect(x: 0, y: -600, width: 800, height: 500)
    #expect(NativeDockPlacement.exposedSegments(on: screen, otherFrames: [corner, distant], position: .bottom) == [0...1000])
}
