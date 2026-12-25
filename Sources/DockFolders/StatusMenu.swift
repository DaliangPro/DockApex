import AppKit

/// 菜单栏菜单：设置、撤销、Dock 位置、退出；其余设置都在设置窗口里，不要往这里加。
/// 应用栏空白处的右键菜单在这份上面多一项“添加小组件”。
@MainActor
enum StatusMenu {
    static let title = "DockApex 设置"

    static func make(position: DockPosition?, settings: @escaping () -> Void, undo: @escaping () -> Void,
                     move: @escaping (DockPosition) -> Void, quit: @escaping () -> Void) -> NSMenu {
        let undo = ShelfMenuItem("撤销布局更改", key: "z", handler: undo)
        undo.keyEquivalentModifierMask = [.command, .option]
        let choices = [(DockPosition.left, "左侧"), (.bottom, "底部"), (.right, "右侧")].map { value, title in
            let item = ShelfMenuItem(title) { move(value) }
            item.state = position == value ? .on : .off
            return item
        }
        let menu = NSMenu(title: title)
        // 能不能点由这里定；交给系统判断的话，有动作的项目一律可点，停用就不起作用。
        menu.autoenablesItems = false
        for item in [ShelfMenuItem("设置…", key: ",", handler: settings), undo, .separator(),
                     submenu("Dock 位置", choices), .separator(),
                     ShelfMenuItem("退出", key: "q", handler: quit)] { menu.addItem(item) }
        return menu
    }

    /// 应用栏空白处的右键菜单。再放会一模一样的小组件变灰。
    static func bar(_ menu: NSMenu, kinds: [DockWidgetKind], modules: [ShelfModule], add: @escaping (DockWidgetKind) -> Void) -> NSMenu {
        // 换个名字：这份菜单每次右键现建，不参加菜单栏菜单的原地更新。
        menu.title = "应用栏"
        let choices = kinds.map { kind in
            let item = ShelfMenuItem(kind.name + (kind.appears.map { "（\($0)时出现）" } ?? "")) { add(kind) }
            item.isEnabled = DockWidgetController.canAdd(kind, to: modules)
            return item
        }
        menu.insertItem(submenu("添加小组件", choices), at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    /// 菜单追踪期间保留项目身份，AX 与鼠标当前指向的项目才不会失效。
    static func update(_ menu: NSMenu, from updated: NSMenu) {
        for (item, next) in zip(menu.items, updated.items) {
            item.state = next.state
            if let submenu = item.submenu, let fresh = next.submenu { update(submenu, from: fresh) }
        }
    }

    private static func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
        menu.autoenablesItems = false
        for choice in items { menu.addItem(choice) }
        item.submenu = menu
        return item
    }
}
