import CoreGraphics
import Testing
@testable import DockLayoutCore

private let canvas = CGRect(x: 0, y: 0, width: 128, height: 128)

@Test func `两个成员落在底板上排左右两格`() {
    let plate = GroupIconGeometry.plate(in: canvas)
    let first = GroupIconGeometry.cell(0, memberCount: 2, in: canvas)
    let second = GroupIconGeometry.cell(1, memberCount: 2, in: canvas)
    #expect(plate == CGRect(x: 12, y: 12, width: 104, height: 104))
    #expect(first.minY == second.minY)
    #expect(first.maxX < second.minX)
    #expect(plate.contains(first) && plate.contains(second))
    // 左上格贴着底板左上角留白。
    #expect(abs(first.minX - (plate.minX + plate.width * 0.125)) < 0.001)
    #expect(abs(first.maxY - (plate.maxY - plate.width * 0.125)) < 0.001)
}

@Test func `五个成员起改为三列小格`() {
    let four = GroupIconGeometry.cell(3, memberCount: 4, in: canvas)
    let five = GroupIconGeometry.cell(3, memberCount: 5, in: canvas)
    #expect(four.width > five.width)
    // 4 个：第 4 个在第二行右格；5 个：第 4 个在第二行左格。
    #expect(four.minX > canvas.midX)
    #expect(five.minX < canvas.midX)
    let plate = GroupIconGeometry.plate(in: canvas)
    for index in 0..<9 { #expect(plate.contains(GroupIconGeometry.cell(index, memberCount: 9, in: canvas))) }
}

@Test func `成员看得见的部分四边留白一样且框比它大一圈`() {
    let plate = GroupIconGeometry.plate(in: canvas)
    for count in [4, 9] {
        let first = GroupIconGeometry.cell(0, memberCount: count, in: canvas), last = GroupIconGeometry.cell(count - 1, memberCount: count, in: canvas)
        #expect(abs((first.minX - plate.minX) - (plate.maxX - last.maxX)) < 0.001)
        #expect(abs((plate.maxY - first.maxY) - (last.minY - plate.minY)) < 0.001)
        // 图标自己的底板占画框 80.46%，画进框里正好落在格子上。
        let slot = GroupIconGeometry.slot(0, memberCount: count, in: canvas)
        #expect(abs(slot.width * 0.8046 - first.width) < 0.01 && abs(slot.midX - first.midX) < 0.001 && abs(slot.midY - first.midY) < 0.001)
    }
}
