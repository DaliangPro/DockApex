import AppKit
import UserNotifications

/// 检查更新：只提醒，不下载也不安装，点了打开 GitHub 的发布页。
/// 启动时和之后每天静静查一次，发现新版在菜单顶上标出来并发一条系统通知，没查到、没连上都不出声；设置里可以自己查。
@MainActor
final class UpdateChecker: NSObject, ObservableObject {
    static let shared = UpdateChecker()

    enum State: Equatable { case idle, checking, current, failed }
    @Published private(set) var state = State.idle
    /// 比正在用的新的那一版。
    @Published private(set) var available: AppRelease? { didSet { if available != oldValue { onChange?(available) } } }
    /// 新版出现或没有了：菜单跟着改。
    var onChange: ((AppRelease?) -> Void)?

    // 检查程序换成假的，不联网、不发通知。
    var fetch: @Sendable () async -> AppRelease? = { await UpdateChecker.latest() }
    var notify: (AppRelease) -> Void = { UpdateChecker.post($0) }
    var current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    var defaults = UserDefaults.standard

    private static let notifiedKey = "updateNotifiedVersion"
    private var timer: Timer?, isRunning = false, succeededAt: Date?

    /// 每小时看一眼，离上次查到满一天才真的查；没连上的一小时后再试（开机时网络常常还没好）。
    func start() {
        UNUserNotificationCenter.current().delegate = self
        check(manual: false)
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        timer?.tolerance = 600
    }
    func checkIfDue(now: Date = Date()) {
        if let succeededAt, now.timeIntervalSince(succeededAt) < 86_400 { return }
        check(manual: false)
    }

    func check(manual: Bool) {
        if manual { state = .checking }
        guard !isRunning else { return }
        isRunning = true
        Task {
            let latest = await fetch()
            isRunning = false
            // 静静查的没连上，不改设置里写着的结果。
            guard let latest else { if state == .checking { state = .failed }; return }
            succeededAt = Date()
            let asked = state == .checking
            state = .current
            available = latest.isNewer(than: current) ? latest : nil
            guard let available, defaults.string(forKey: Self.notifiedKey) != available.version else { return }
            // 同一版只通知一次；在设置里自己查到的已经看见了，不再通知。
            defaults.set(available.version, forKey: Self.notifiedKey)
            if !asked { notify(available) }
        }
    }

    func openPage() { if let available { NSWorkspace.shared.open(available.page) } }

    // MARK: 来源

    /// 依次试三处，一处成了就停：GitHub 网页跳转（不限次数）、jsDelivr 上仓库里的 VERSION（国内连得上，会晚几小时）、GitHub 接口。
    nonisolated private static func latest() async -> AppRelease? {
        // 不留 Cookie 和缓存。
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        func load(_ address: String, method: String = "GET") async -> (Data, URL)? {
            var request = URLRequest(url: URL(string: address)!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
            request.httpMethod = method
            guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse,
                  http.statusCode == 200, let url = http.url else { return nil }
            return (data, url)
        }
        let repository = AppRelease.repository
        if let (_, landing) = await load("https://github.com/\(repository)/releases/latest", method: "HEAD"),
           let release = AppRelease(landing: landing) { return release }
        if let (data, _) = await load("https://cdn.jsdelivr.net/gh/\(repository)@main/VERSION"),
           let release = AppRelease(tag: String(decoding: data, as: UTF8.self)) { return release }
        if let (data, _) = await load("https://api.github.com/repos/\(repository)/releases/latest"),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tag = object["tag_name"] as? String {
            return AppRelease(tag: tag)
        }
        return nil
    }

    // MARK: 通知

    /// 第一次有新版要说时才问通知权限；不允许就只在菜单和设置里标出来。
    nonisolated private static func post(_ release: AppRelease) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "DockApex 有新版本"
            content.body = "\(release.version) 可以下载了，点这里打开下载页。"
            content.userInfo = ["version": release.version]
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "update", content: content, trigger: nil))
        }
    }
}

extension UpdateChecker: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let version = response.notification.request.content.userInfo["version"] as? String
        if let release = version.flatMap(AppRelease.init(tag:)) { DispatchQueue.main.async { NSWorkspace.shared.open(release.page) } }
        completionHandler()
    }
    /// 设置窗口开着、本应用在前台时也照样显示。
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }
}
