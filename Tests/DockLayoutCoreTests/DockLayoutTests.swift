import Foundation
import Testing
@testable import DockLayoutCore

private func tile(_ value: String, type: String = "file-tile") -> [String: Any] {
    ["tile-type": type, "tile-data": ["file-data": ["_CFURLString": value, "_CFURLStringType": 15]]]
}

@Test func 固定项路径支持网址和普通路径写法() {
    let app = URL(fileURLWithPath: "/Applications/测试 App.app")
    #expect(DockLayout.appURL(in: tile(app.absoluteString))?.path == app.path)
    #expect(DockLayout.appURL(in: tile(app.path))?.path == app.path)
}

@Test func 分隔项和认不出的固定项不算App() {
    #expect(DockLayout.appURL(in: ["tile-type": "spacer-tile", "GUID": 88]) == nil)
    #expect(DockLayout.appURL(in: tile("/Applications/A.app", type: "directory-tile")) == nil)
    #expect(DockLayout.appURL(in: tile("A.app")) == nil)
}
