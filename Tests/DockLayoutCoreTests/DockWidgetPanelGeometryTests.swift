import Foundation
import CoreGraphics
import Testing
@testable import DockLayoutCore

private let screen = CGRect(x: 0, y: 0, width: 2560, height: 1410)

@Test func `四格小组件在底部展开时面板同宽对齐且不带箭头`() {
    let anchor = CGRect(x: 1200, y: 12, width: 154, height: 37)
    let layout = DockWidgetPanelGeometry.layout(anchor: anchor, contentHeight: 240, position: .bottom, visible: screen)
    #expect(!layout.showsArrow)
    #expect(layout.frame == CGRect(x: 1200, y: 57, width: 154, height: 240))
}

@Test func `窄小组件或侧边应用栏展开时面板取最小宽度居中并带箭头`() {
    let one = CGRect(x: 1200, y: 12, width: 37, height: 37)
    let narrow = DockWidgetPanelGeometry.layout(anchor: one, contentHeight: 200, position: .bottom, visible: screen)
    #expect(narrow.showsArrow)
    #expect(narrow.frame.width == DockWidgetPanelGeometry.minimumWidth)
    #expect(abs(narrow.frame.midX - one.midX) < 0.001)
    #expect(narrow.frame.minY == one.maxY + DockWidgetPanelGeometry.arrowGap)

    let side = CGRect(x: 12, y: 600, width: 37, height: 154)
    let left = DockWidgetPanelGeometry.layout(anchor: side, contentHeight: 200, position: .left, visible: screen)
    #expect(left.showsArrow)
    #expect(left.frame.minX == side.maxX + DockWidgetPanelGeometry.arrowGap)
    #expect(abs(left.frame.midY - side.midY) < 0.001)
}

@Test func `面板贴近屏幕边缘时夹回可见区域并限制高度`() {
    let anchor = CGRect(x: 2500, y: 12, width: 37, height: 37)
    let layout = DockWidgetPanelGeometry.layout(anchor: anchor, contentHeight: 5000, position: .bottom, visible: screen)
    #expect(layout.frame.maxX <= screen.maxX - 12)
    #expect(layout.frame.maxY <= screen.maxY - 12)
    #expect(layout.frame.height == screen.height - 24)
}

@Test func `小组件配置去重并把格数限定为一二四`() throws {
    let id = UUID()
    var configuration = ShelfConfiguration()
    configuration.modules = [ShelfModule(uuid: id, kind: ShelfModule.batteries, span: 3),
                             ShelfModule(uuid: id, kind: ShelfModule.fileShelf, span: 4),
                             ShelfModule(kind: "future-kind", span: 2)]
    configuration.normalize()
    let modules = try #require(configuration.modules)
    #expect(modules.count == 2)
    #expect(modules[0].span == 1)
    #expect(modules[1].kind == "future-kind")
    let data = try JSONEncoder().encode(configuration)
    let decoded = try JSONDecoder().decode(ShelfConfiguration.self, from: data)
    #expect(decoded.modules == modules)
    // 旧配置没有 modules 一项也能读。
    let legacy = try JSONDecoder().decode(ShelfConfiguration.self, from: Data(#"{"version":1,"items":[],"groups":[],"position":"bottom","autoHide":false}"#.utf8))
    #expect(legacy.modules == nil)
}

@Test func `旧布局里显示全部的系统状态改成全局状态`() throws {
    var configuration = ShelfConfiguration()
    var all = ShelfModule(kind: ShelfModule.systemStatus, span: 2); all.after = "app:/A"
    configuration.modules = [all, ShelfModule(kind: ShelfModule.systemStatus, span: 1, display: "cpu"), ShelfModule(kind: ShelfModule.systemStatus, span: 1)]
    configuration.normalize()
    let modules = try #require(configuration.modules)
    #expect(modules.map(\.kind) == [ShelfModule.systemOverview, ShelfModule.systemStatus, ShelfModule.systemOverview])
    #expect(modules.map(\.span) == [2, 1, 2])
    #expect(modules[0].uuid == all.uuid && modules[0].after == "app:/A")
    #expect(modules[1].display == "cpu")
    let once = configuration
    configuration.normalize()
    #expect(configuration == once)
}

@Test func `大号的收纳栏改成中号`() throws {
    var configuration = ShelfConfiguration()
    configuration.modules = [ShelfModule(kind: ShelfModule.fileShelf, span: 4, files: ["/a"]), ShelfModule(kind: ShelfModule.fileShelf, span: 1), ShelfModule(kind: ShelfModule.shortcuts, span: 4)]
    configuration.normalize()
    let modules = try #require(configuration.modules)
    #expect(modules.map(\.span) == [2, 1, 4])
    #expect(modules[0].files == ["/a"])
}
