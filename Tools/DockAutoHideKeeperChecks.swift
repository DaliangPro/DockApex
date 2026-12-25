import AppKit

/// 离线检查 DockAutoHideKeeper：用假的系统 Dock，不碰真实偏好。
@main struct DockAutoHideKeeperChecks {
    @MainActor static func main() {
        var on = true, fullscreen = false, allowed = true, sets = 0, logs: [String] = []
        /// 假系统 Dock：全屏页面上不理“重新打开自动隐藏”，与 12-22 实测一致；stubborn 时一直不理。
        var stubborn = false
        let keeper = DockAutoHideKeeper(interval: 0.02, set: { value in
            if value { sets += 1 }
            if !value || (!fullscreen && !stubborn) { on = value }
            return true
        }, get: { on }, isBlocked: { fullscreen }, isAllowed: { allowed }, onRetry: { logs.append($0) })
        func run(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        var passed = 0
        func check(_ value: Bool, _ text: String) { precondition(value, "失败：" + text); passed += 1 }

        _ = keeper.reveal(); check(!on, "临时露出"); keeper.hide(); run(0.1)
        check(on && !keeper.isPending && sets == 1 && logs.isEmpty, "平时一次就藏好，不重复设置、不写日志")

        _ = keeper.reveal(); fullscreen = true; keeper.hide(); run(0.2)
        check(!on && keeper.isPending && sets == 2, "全屏里没收下：记着，不反复试")
        keeper.retryIfPending(); check(sets == 2, "还在全屏时不试")
        fullscreen = false; keeper.retryIfPending(); run(0.1)
        check(on && !keeper.isPending && sets == 3 && logs.count == 1, "退出全屏后马上藏好，记一条日志")

        on = false; keeper.retryIfPending(); run(0.1)
        check(!on && sets == 3, "用户自己关掉自动隐藏时不干预")

        stubborn = true; logs = []; sets = 0; keeper.hide(); run(0.6)
        check(!on && !keeper.isPending && sets == 11 && logs.count == 2, "一直不收下时试够 10 次就停")

        stubborn = false; fullscreen = true; sets = 0; keeper.hide(); allowed = false; fullscreen = false; keeper.retryIfPending(); run(0.1)
        check(!on && !keeper.isPending && sets == 1, "开始退出后不再改系统 Dock")
        allowed = true; fullscreen = true; keeper.hide(); _ = keeper.reveal(); fullscreen = false; keeper.retryIfPending(); run(0.1)
        check(!on, "挪屏露出时撤掉之前的重试")
        print("通过：\(passed) 项自动隐藏核对检查。未改动真实系统 Dock。")
    }
}
