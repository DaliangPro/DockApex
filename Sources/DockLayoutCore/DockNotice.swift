import CoreGraphics
import Foundation

/// 刚存进“下载”文件夹的一个文件。
struct DownloadedFile: Equatable, Sendable {
    var url: URL
    /// 文件夹没有大小。
    var bytes: Int64?
    /// 文件上带着从哪个网址来的标记；解压、拷贝进来的没有，不能说成“已下载”。
    var isFetched: Bool
}

/// 从应用栏图标上长出的一小条：下载完成、倒计时到点、AI 做完了。
struct DockNotice: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case download, timer, agent }
    let kind: Kind
    /// 从哪个图标长出来。
    let anchorID: String
    private(set) var title: String
    private(set) var subtitle: String
    private(set) var downloads: [DownloadedFile] = []
    /// 哪家 AI（claude、codex…），和它所在的 App。
    private(set) var service: String?
    private(set) var application: URL?
    /// 设置里点“测试”弹的：一直挂着，点它或点“停止”才收，不打开 App。
    private(set) var isPreview = false

    /// 同一件事的后一条直接换掉前一条，不排队。
    var id: String {
        switch kind {
        case .download: "download"
        case .timer: "timer:" + anchorID
        case .agent where isPreview: "preview"
        case .agent: "agent:" + anchorID + ":" + (service ?? "")
        }
    }
    /// 响着铃，等人处理。
    var rings: Bool { kind == .timer }
    /// 响铃的和测试的一直挂着；其余停一会儿自己收。
    var stays: Bool { rings || isPreview }

    static func download(_ files: [DownloadedFile], anchorID: String) -> DockNotice {
        let sizes = files.compactMap(\.bytes)
        let size = sizes.count == files.count && !files.isEmpty ? " · " + ByteCountFormatter.string(fromByteCount: sizes.reduce(0, +), countStyle: .file) : ""
        return DockNotice(kind: .download, anchorID: anchorID, title: files.count == 1 ? files[0].url.lastPathComponent : "\(files.count) 个文件",
                          subtitle: (files.allSatisfy(\.isFetched) ? "已下载" : "已存到“下载”") + size, downloads: files)
    }

    static func timer(length: TimeInterval, anchorID: String) -> DockNotice {
        let seconds = Int(length.rounded()), minutes = seconds / 60, rest = seconds % 60
        let text = minutes == 0 ? "\(rest) 秒" : rest == 0 ? "\(minutes) 分钟" : "\(minutes) 分 \(rest) 秒"
        return DockNotice(kind: .timer, anchorID: anchorID, title: "时间到", subtitle: text + "倒计时")
    }

    static func agent(_ finish: AgentFinish, application: URL, anchorID: String, isPreview: Bool = false) -> DockNotice {
        let done = finish.name + " 做完了"
        return DockNotice(kind: .agent, anchorID: anchorID, title: finish.title ?? done, subtitle: finish.title == nil ? "点一下切过去" : done,
                          service: finish.source, application: application, isPreview: isPreview)
    }

    /// 还挂着或还没轮到时又来一条：下载的合成一条，其余换成新的。
    func merged(with next: DockNotice) -> DockNotice {
        guard kind == .download, next.kind == .download else { return next }
        let known = Set(next.downloads.map(\.url))
        return .download(downloads.filter { !known.contains($0.url) } + next.downloads, anchorID: next.anchorID)
    }
}

/// ProNotch 转告的“某家 AI 做完了”。任何程序都能发这种通知，只取要显示的几样，文字收短、去掉换行。
struct AgentFinish: Equatable, Sendable {
    static let notification = "io.daliang.dockfolders.agent-finished"
    let source: String
    let name: String
    /// 它所在 App 的标识（终端、编辑器或桌面版）。
    let host: String
    /// 对话名；没有就是 nil。
    let title: String?

    init?(_ info: [AnyHashable: Any]?) {
        func text(_ key: String, _ limit: Int) -> String? {
            guard let value = info?[key] as? String else { return nil }
            let line = value.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : String(line.prefix(limit))
        }
        guard let source = text("source", 24), let host = text("host", 200) else { return nil }
        self.source = source; self.host = host
        name = text("name", 24) ?? source
        title = text("title", 60)
    }
}

/// 小条一次只挂一条。普通的停 4 秒，指针停在上面不收；响铃的插到最前、一直挂着；测试的也一直挂着，真的来了先让开，过后再长出来。
struct DockNoticeQueue: Sendable {
    static let hold: TimeInterval = 4
    /// 指针移开后再留一会儿。
    static let linger: TimeInterval = 1.5
    /// 上一条收回应用栏后，下一条才长出来。
    static let gap: TimeInterval = 0.4

    private(set) var current: DockNotice?
    private var waiting: [DockNotice] = []
    private var deadline: TimeInterval = 0
    private var readyAt: TimeInterval = 0

    var isIdle: Bool { current == nil && waiting.isEmpty }
    var next: DockNotice? { waiting.first }
    var pending: [DockNotice] { waiting }

    mutating func add(_ notice: DockNotice, at time: TimeInterval) {
        if let current, current.id == notice.id {
            self.current = current.merged(with: notice); deadline = time + Self.hold
        } else if let index = waiting.firstIndex(where: { $0.id == notice.id }) {
            waiting[index] = waiting[index].merged(with: notice)
        } else { wait(notice) }
    }

    mutating func remove(_ id: String, at time: TimeInterval) {
        waiting.removeAll { $0.id == id }
        if current?.id == id { finish(at: time) }
    }

    private mutating func wait(_ notice: DockNotice) { if notice.rings { waiting.insert(notice, at: 0) } else { waiting.append(notice) } }

    /// 被别的面板顶掉或应用栏藏起来了：响铃的和测试的等会儿再长出来，其余算看过。
    mutating func interrupt(at time: TimeInterval) {
        if let current, current.stays { wait(current) }
        finish(at: time)
    }

    private mutating func finish(at time: TimeInterval) { current = nil; readyAt = time + Self.gap }

    /// blocked：下一条要长出的地方正开着菜单、面板，或应用栏没露着。这时普通的不再弹，响铃的等着。
    mutating func update(at time: TimeInterval, hovering: Bool, blocked: Bool) {
        if let current {
            if current.isPreview, !waiting.isEmpty { interrupt(at: time) }
            guard !current.stays else { return }
            if waiting.first?.rings == true { finish(at: time); return }
            if hovering { deadline = max(deadline, time + Self.linger) }
            if time >= deadline { finish(at: time) }
            return
        }
        if blocked { waiting.removeAll { !$0.stays }; return }
        guard time >= readyAt, !waiting.isEmpty else { return }
        current = waiting.removeFirst()
        deadline = time + Self.hold
    }
}

/// 小条里各样东西的位置（左下为原点）。
enum DockNoticeLayout {
    static let height: CGFloat = 52
    static let icon = CGRect(x: 13, y: 9, width: 34, height: 34)
    static let textX: CGFloat = 56, trailing: CGFloat = 18
    static let titleY: CGFloat = 33.5, subtitleY: CGFloat = 17
    static let button = CGSize(width: 46, height: 24)
    static let widths: ClosedRange<CGFloat> = 160...280

    static func width(text: CGFloat, hasButton: Bool) -> CGFloat {
        let tail = hasButton ? button.width + 12 + 12 : trailing
        return min(widths.upperBound, max(widths.lowerBound, (textX + text + tail).rounded(.up)))
    }
    static func buttonFrame(width: CGFloat) -> CGRect {
        CGRect(x: width - 12 - button.width, y: (height - button.height) / 2, width: button.width, height: button.height)
    }
    static func textWidth(width: CGFloat, hasButton: Bool) -> CGFloat {
        (hasButton ? buttonFrame(width: width).minX - 12 : width - trailing) - textX
    }
}

/// 收纳篮上的下载进度：几个一起下时合成一条。
enum DownloadMeter {
    struct Sample: Equatable, Sendable { var completed: Int64, total: Int64, fraction: Double, age: TimeInterval }
    /// 一眨眼就下完的不显示进度条。
    static let delay: TimeInterval = 0.5

    /// nil 是没有要显示的。取整到三十分之一，免得每次都重画。
    static func fraction(_ samples: [Sample]) -> Double? {
        let shown = samples.filter { $0.age >= delay }
        guard !shown.isEmpty else { return nil }
        let value: Double
        if shown.allSatisfy({ $0.total > 0 }) {
            let total = shown.reduce(0.0) { $0 + Double($1.total) }
            value = shown.reduce(0.0) { $0 + Double(min($1.completed, $1.total)) } / total
        } else { value = shown.reduce(0.0) { $0 + $1.fraction } / Double(shown.count) }
        return (min(1, max(0, value)) * 30).rounded(.down) / 30
    }
}

/// 下载途中的临时文件，下完会改成正式文件名。
enum PartialDownload {
    /// 浏览器、迅雷（xltd）、百度网盘（downloading）。
    private static let extensions: Set<String> = ["download", "crdownload", "part", "partial", "opdownload", "tmp", "xltd", "downloading"]
    static func matches(_ name: String) -> Bool {
        let name = name.lowercased()
        return extensions.contains((name as NSString).pathExtension) || name.hasSuffix(".xltd.cfg")
    }
}
