import AppKit
import Darwin

/// 收纳栏自动收件：盯住截图存放的文件夹和“下载”，新截的图、刚下载完的文件交给收纳栏。
/// 截图文件夹里只收系统截图（文件带 kMDItemIsScreenCapture 扩展属性），其余新文件不碰；“下载”里收所有下载完成的文件。
/// 两个文件夹多半受系统保护，第一次读取时系统会弹访问请求；用户拒绝后读不到，就不收件。
@MainActor
final class FileShelfIntake {
    var onFiles: (([URL]) -> Void)?
    /// 其中刚存进“下载”的（不含截图）。
    var onDownloads: (([DownloadedFile]) -> Void)?
    /// “下载”里正在下的总进度，nil 是没有。
    var onProgress: ((Double?) -> Void)?
    private var progress: DownloadProgressWatcher?
    private var watchers: [(folder: URL, screenshotsOnly: Bool, source: DispatchSourceFileSystemObject)] = []
    private var known: [URL: Set<String>] = [:]
    private var pending: DispatchWorkItem?

    /// 截图存放位置（系统设置里可改，默认“桌面”）。
    static var screenshotFolder: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let path = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !path.isEmpty {
            let expanded = (path as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), isDirectory.boolValue {
                return URL(fileURLWithPath: expanded, isDirectory: true)
            }
        }
        return home.appendingPathComponent("Desktop", isDirectory: true)
    }

    func start() {
        guard watchers.isEmpty else { return }
        let downloads = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        let screenshots = Self.screenshotFolder
        var folders: [(URL, Bool)] = [(downloads, false)]
        if screenshots.standardizedFileURL != downloads.standardizedFileURL { folders.append((screenshots, true)) }
        for (folder, screenshotsOnly) in folders {
            // 先记下现有文件：只收之后新出现的。这次读取也是触发系统访问请求的地方。
            guard let names = Self.names(in: folder) else { continue }
            known[folder] = names
            let descriptor = open(folder.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename], queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scheduleScan() } }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            watchers.append((folder, screenshotsOnly, source))
            if !screenshotsOnly { progress = DownloadProgressWatcher(folder: folder) { [weak self] in self?.onProgress?($0) } }
        }
    }

    func stop() {
        pending?.cancel(); pending = nil
        progress?.stop(); progress = nil
        watchers.forEach { $0.source.cancel() }
        watchers.removeAll(); known.removeAll()
    }

    /// 文件夹一有变化就合并成 0.8 秒后的一次扫描：截图和下载完成时会连着改名、写属性。
    private func scheduleScan() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.scan() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    private func scan() {
        pending = nil
        var found: [URL] = [], downloads: [DownloadedFile] = []
        for watcher in watchers {
            guard let names = Self.names(in: watcher.folder) else { continue }
            var seen = known[watcher.folder] ?? []
            for name in names.subtracting(seen).sorted() {
                let url = watcher.folder.appendingPathComponent(name)
                if PartialDownload.matches(name) { seen.insert(name); continue }
                // 有的浏览器先放一个空文件占名，下载完才写进内容：空文件先不记，下次再看。
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if values?.isDirectory != true, (values?.fileSize ?? 0) == 0 { continue }
                seen.insert(name)
                let isCapture = Self.isScreenCapture(url)
                if watcher.screenshotsOnly, !isCapture { continue }
                found.append(url)
                if !isCapture { downloads.append(DownloadedFile(url: url, bytes: values?.isDirectory == true ? nil : (values?.fileSize).map(Int64.init), isFetched: Self.isFetched(url))) }
            }
            known[watcher.folder] = seen.intersection(names)
        }
        if !found.isEmpty { onFiles?(found) }
        if !downloads.isEmpty { onDownloads?(downloads) }
    }

    private static func names(in folder: URL) -> Set<String>? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return Set(names.filter { !$0.hasPrefix(".") })
    }

    /// 系统截图（含录屏）会在文件上写 kMDItemIsScreenCapture 扩展属性。
    private static func isScreenCapture(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) > 0
    }
    /// 浏览器会在下载的文件上记从哪个网址来；解压出来、拷贝进来的没有。
    private static func isFetched(_ url: URL) -> Bool {
        getxattr(url.path, "com.apple.metadata:kMDItemWhereFroms", nil, 0, 0, 0) > 0
    }
}

/// “下载”文件夹里正在下的进度。浏览器用系统的 Progress 公布，Finder 图标上的进度条也是读它；不公布的 App 没有进度，下完照样提示。
@MainActor
final class DownloadProgressWatcher {
    private var active: [ObjectIdentifier: (progress: Progress, since: TimeInterval)] = [:]
    private var subscriber: Any?
    private var timer: Timer?
    private var last: Double?
    private let onChange: (Double?) -> Void

    init(folder: URL, onChange: @escaping (Double?) -> Void) {
        self.onChange = onChange
        subscriber = Progress.addSubscriber(forFileURL: folder) { [weak self] progress in
            // 拷贝、隔空投送接收也走这里，只要下载的。
            // 别的进程公布过来的，类型只在 userInfo 里、还是字符串，progress.fileOperationKind 读出来是空的。
            guard progress.userInfo[.fileOperationKindKey] as? String == Progress.FileOperationKind.downloading.rawValue else { return nil }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.began(progress) } }
            return { DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(progress) } } }
        }
    }

    func stop() {
        if let subscriber { Progress.removeSubscriber(subscriber) }
        subscriber = nil; active = [:]
        update()
    }

    private func began(_ progress: Progress) {
        guard subscriber != nil else { return }
        active[ObjectIdentifier(progress)] = (progress, ProcessInfo.processInfo.systemUptime)
        update()
    }
    private func ended(_ progress: Progress) { active[ObjectIdentifier(progress)] = nil; update() }

    private func update() {
        if active.isEmpty { timer?.invalidate(); timer = nil }
        else if timer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.update() } }
            timer.tolerance = 0.05
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        let now = ProcessInfo.processInfo.systemUptime
        let value = DownloadMeter.fraction(active.values.map {
            .init(completed: $0.progress.completedUnitCount, total: $0.progress.totalUnitCount, fraction: $0.progress.fractionCompleted, age: now - $0.since)
        })
        guard value != last else { return }
        last = value; onChange(value)
    }
}
