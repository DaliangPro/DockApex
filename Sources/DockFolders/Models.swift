import AppKit
import Foundation

@MainActor
struct DockDisplayItem {
    let id: String
    let name: String
    let icon: NSImage
    let isRunning: Bool
    let isGroup: Bool
    var section: DockDisplaySection = .applications
    var badge: String? = nil
    var acceptsFileDrops = true
    /// 分组的成员数；拖叠加入分组时据此算出新成员落在分组图标的哪一格。
    var memberCount = 0
    /// 占几格（小组件可为 2 格、4 格）；图标恒为 1。
    var span = 1
    /// 叠在图像上的动画（系统状态的水），按图像的点尺寸搭好，随条目缩放；动画由系统渲染进程跑，不占主线程。
    var liveSource: PondSource? = nil
    /// 画面马上就到（最小化窗口正在截图）：刚入栏时先占位不露面，等画面到了再淡入。
    var awaitsArtwork = false
}

struct DockExternalDrop: Sendable {
    let urls: [URL]
    let targetID: String?
    let isApplicationReference: Bool
    let copyFiles: Bool
    /// 没有落在某个图标上时，插入到应用栏的这个位置（显示顺序）；nil 表示放到末尾。
    var insertionIndex: Int? = nil
}

enum DockDisplaySection: Sendable { case applications, running, recent, files }

enum DockFoldersError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): text }
    }
}

/// 当前布局与可撤销布局在同一原子文件中提交，写入失败时两者一起保留。
private struct ShelfArchive: Codable {
    var configuration: ShelfConfiguration
    var previous: ShelfConfiguration?
}

@MainActor
final class ShelfStore {
    let root: URL
    private(set) var configuration: ShelfConfiguration
    private(set) var previous: ShelfConfiguration?
    private var fileURL: URL { root.appendingPathComponent("shelf.json") }

    init(root: URL, initial: @autoclosure () -> ShelfConfiguration) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("shelf.json")
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            if let archive = try? JSONDecoder().decode(ShelfArchive.self, from: data) {
                configuration = archive.configuration
                previous = archive.previous
            } else {
                configuration = try JSONDecoder().decode(ShelfConfiguration.self, from: data)
                previous = try? JSONDecoder().decode(ShelfConfiguration.self, from: Data(contentsOf: root.appendingPathComponent("shelf.previous.json")))
            }
            guard configuration.version == 1 else { throw DockFoldersError.message("应用栏配置版本较新，无法读取。") }
        } else {
            configuration = initial()
            previous = nil
        }
        configuration.normalize()
        if previous?.version == 1 { previous?.normalize() } else { previous = nil }
        backUpDaily()
    }

    func save(_ next: ShelfConfiguration, recordUndo: Bool = true) throws {
        guard next.version == 1 else { throw DockFoldersError.message("无法保存不支持的应用栏配置版本。") }
        var next = next
        next.normalize()
        guard next != configuration || !FileManager.default.fileExists(atPath: fileURL.path) else { return }
        let archive = ShelfArchive(configuration: next, previous: recordUndo ? configuration : previous)
        backUpDaily()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(archive).write(to: fileURL, options: .atomic)
        previous = archive.previous
        configuration = next
    }

    /// 收纳栏自己收进、移走文件，不算用户的一步操作：不占用撤销，撤销别的改动时也不会把它们退回去。
    /// 撤销快照里的收纳栏与现在不同，说明上一步就是用户改的收纳栏，快照保持不动，仍能撤销。
    func saveAutomaticChange(_ module: ShelfModule) throws {
        var next = configuration
        guard let index = next.modules?.firstIndex(where: { $0.uuid == module.uuid }), let old = next.modules?[index] else { return }
        next.modules?[index] = module
        let kept = previous
        if let place = previous?.modules?.firstIndex(where: { $0.uuid == module.uuid }), let snapshot = previous?.modules?[place],
           snapshot.hasSameShelfContent(as: old) { previous?.modules?[place].copyShelfContent(from: module) }
        do { try save(next, recordUndo: false) } catch { previous = kept; throw error }
    }

    func undo() throws {
        guard let previous else { return }
        try save(previous)
    }

    /// 撤销快照和当前布局存在同一个文件里，文件坏了两份一起丢。每天第一次保存前把现有文件复制到
    /// ShelfBackups/shelf-日期.json，只留最近 7 天。
    private func backUpDaily() {
        let folder = root.appendingPathComponent("ShelfBackups", isDirectory: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
        let target = folder.appendingPathComponent("shelf-\(formatter.string(from: Date())).json")
        let files = FileManager.default
        guard files.fileExists(atPath: fileURL.path), !files.fileExists(atPath: target.path) else { return }
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        guard (try? files.copyItem(at: fileURL, to: target)) != nil,
              let names = try? files.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names.filter({ $0.hasPrefix("shelf-") && $0.hasSuffix(".json") }).sorted().dropLast(7) {
            try? files.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}

@MainActor
final class ActivityLog {
    let url: URL
    init(root: URL) { url = root.appendingPathComponent("activity.jsonl") }

    /// 超过约 5 MB 就改名留档（activity-时间.jsonl），只留最近 3 份。
    static let rotationSize: UInt64 = 5_000_000
    static let keptArchives = 3

    func record(_ message: String) {
        let entry = ["time": ISO8601DateFormatter().string(from: Date()), "message": message]
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]) else { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            _ = FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        var size: UInt64 = 0
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data + Data([10]))
            size = try handle.offset()
        } catch { /* 日志失败不影响原生输入。 */ }
        try? handle.close()
        if size > Self.rotationSize { rotate() }
    }

    private func rotate() {
        let folder = url.deletingLastPathComponent()
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        guard (try? FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("activity-\(stamp).jsonl"))) != nil,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        // 时间戳按字典序即时间顺序。
        let archives = names.filter { $0.hasPrefix("activity-") && $0.hasSuffix(".jsonl") }.sorted()
        for name in archives.dropLast(Self.keptArchives) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
