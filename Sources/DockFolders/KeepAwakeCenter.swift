import AppKit
import IOKit.pwr_mgt

/// 防休眠的开关本身，由“快速控制”小组件使用。
/// 只在本应用运行时有效：退出、崩溃或重启后系统自动收回，不会一直开着。
@MainActor
final class KeepAwakeCenter {
    static let shared = KeepAwakeCenter()

    private var assertion: IOPMAssertionID?
    /// 到什么时候关；nil 为一直开着。
    private var until: Date?
    /// 这一次开多久（分钟）；nil 为一直开着。
    private(set) var minutes: Int?
    private var timer: Timer?
    private var watchers: [ObjectIdentifier: () -> Void] = [:]
    var isOn: Bool { assertion != nil }

    func watch(_ owner: AnyObject, _ changed: @escaping () -> Void) { watchers[ObjectIdentifier(owner)] = changed }
    /// 用它的小组件都移走了就关掉，不留下关不掉的开关。
    func unwatch(_ id: ObjectIdentifier) {
        watchers.removeValue(forKey: id)
        if watchers.isEmpty { stop() }
    }
    private func changed() { for watcher in Array(watchers.values) { watcher() } }

    func start(minutes: Int?) {
        release()
        var id = IOPMAssertionID(0)
        guard IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                          "DockApex 防休眠" as CFString, &id) == kIOReturnSuccess else {
            changed()
            ShelfAppActions.showError(title: "防休眠没有打开", message: "系统没有接受请求，请再试一次。"); return
        }
        assertion = id; self.minutes = minutes
        if let minutes {
            until = Date().addingTimeInterval(Double(max(1, minutes)) * 60)
            // 按钟点算：中途合盖睡过去，醒来已经到点就关掉。
            let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            timer.tolerance = 3
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        changed()
    }

    func stop() {
        guard isOn else { return }
        release(); changed()
    }
    private func release() {
        timer?.invalidate(); timer = nil; until = nil; minutes = nil
        if let assertion { IOPMAssertionRelease(assertion) }
        assertion = nil
    }
    private func tick() { if let until, until <= Date() { stop() } else { changed() } }

    /// 剩余时间：“2:59”，一直开着时为 nil。
    var remaining: String? {
        until.map { SystemStatusPanelView.duration(max(1, Int(($0.timeIntervalSinceNow / 60).rounded(.up)))) }
    }
}
