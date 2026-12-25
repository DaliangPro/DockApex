import AppKit

/// 更新检查的离线核对：来源和通知都是假的，不联网、不发通知，也不碰真实偏好。
@main
@MainActor
struct UpdateCheckerChecks {
    static var checks = 0
    static func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
    static func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let suite = "io.daliang.dockfolders.update-checks", defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        func checker(_ version: String?) -> UpdateChecker {
            let one = UpdateChecker(); one.current = "1.44.0"; one.defaults = defaults
            one.fetch = { version.flatMap(AppRelease.init(tag:)) }
            return one
        }
        var notified: [String] = [], changes: [String?] = []

        let same = checker("1.44.0"); same.notify = { notified.append($0.version) }
        same.check(manual: true); check(same.state == .checking, "自己查时写正在查")
        settle(); check(same.state == .current && same.available == nil && notified.isEmpty, "一样新就是最新")
        same.fetch = { nil }; same.checkIfDue(); settle(); check(same.state == .current, "一天内不再查")
        same.checkIfDue(now: Date().addingTimeInterval(90_000)); settle(); check(same.state == .current, "静静查的没连上不改结果")
        same.check(manual: true); settle(); check(same.state == .failed, "自己查没连上要说")
        same.fetch = { AppRelease(tag: "1.43.1") }; same.check(manual: true); settle(); check(same.available == nil, "线上更旧不算新版")

        let new = checker("1.45.0"); new.notify = { notified.append($0.version) }; new.onChange = { changes.append($0?.version) }
        new.check(manual: false); settle()
        check(new.available?.version == "1.45.0" && notified == ["1.45.0"] && changes == ["1.45.0"], "有新版就标出来并通知")
        new.check(manual: false); settle(); check(notified.count == 1 && changes.count == 1, "同一版不重复通知")
        let again = checker("1.45.0"); again.notify = { notified.append($0.version) }; again.check(manual: false); settle()
        check(again.available != nil && notified.count == 1, "重开后同一版只标出来，不再通知")
        new.fetch = { AppRelease(tag: "1.46.0") }; new.check(manual: true); settle()
        check(new.available?.version == "1.46.0" && notified.count == 1, "自己查到的不再通知")
        new.check(manual: false); new.check(manual: true); settle(); check(new.state == .current, "正在静静查时点了也有结果")

        // 菜单：没有新版时与原来一样；开着时原地更新，各项次序不变。
        var opened = 0
        func menu(_ version: String?) -> NSMenu { StatusMenu.make(position: .bottom, newVersion: version, download: { opened += 1 }, settings: {}, undo: {}, move: { _ in }, about: {}, quit: {}) }
        func titles(_ menu: NSMenu) -> [String] { menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "—" : $0.title } }
        let plain = ["设置…", "撤销布局更改", "—", "Dock 位置", "—", "关于 DockApex", "—", "退出"], old = menu(nil)
        check(titles(old) == plain, "没有新版时菜单不变")
        StatusMenu.update(old, from: menu("1.45.0")); check(titles(old) == ["下载新版本 1.45.0", "—"] + plain, "有新版时多在最上面")
        DockGrownMenu.perform(old.items[0]); check(opened == 1, "点了打开下载页")
        StatusMenu.update(old, from: menu(nil)); check(titles(old) == plain, "更新后又去掉")
        func bar(_ version: String?) -> NSMenu { StatusMenu.bar(menu(version), kinds: DockWidgetController.kinds, modules: []) { _ in } }
        check(titles(bar(nil)) == ["添加小组件", "—"] + plain && bar(nil).items.allSatisfy { !$0.isHidden }, "应用栏的菜单不带藏着的项")
        check(titles(bar("1.45.0")) == ["添加小组件", "—", "下载新版本 1.45.0", "—"] + plain, "应用栏的菜单也有")
        print("通过 \(checks) 项")
    }
}
