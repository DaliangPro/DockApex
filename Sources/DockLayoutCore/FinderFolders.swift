import Foundation

/// 右键访达时，图标旁边留白里的文件夹按钮：放哪几个、叫什么、用什么图标。
struct FinderFolders: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let path: String
        /// 常用文件夹的名字；别的文件夹为 nil，用访达里的名字。
        let name: String?
        let symbol: String
    }

    static let limit = 3
    /// 按显示顺序，不重复、不超过 limit；可以一个都没有。
    private(set) var paths: [String]
    private let home: String

    /// saved 是存下的路径，nil 表示没改过：桌面、文稿、下载。
    init(saved: [String]?, home: String = NSHomeDirectory()) {
        self.home = home
        paths = []
        for path in saved ?? ["Desktop", "Documents", "Downloads"].map({ home + "/" + $0 }) { add(path) }
    }

    /// 能直接点选的常用文件夹，名字和图标与访达边栏一致。
    static func common(home: String = NSHomeDirectory()) -> [Entry] {
        [Entry(path: home + "/Desktop", name: "桌面", symbol: "menubar.dock.rectangle"),
         Entry(path: home + "/Documents", name: "文稿", symbol: "doc"),
         Entry(path: home + "/Downloads", name: "下载", symbol: "arrow.down.circle"),
         Entry(path: home + "/Pictures", name: "图片", symbol: "photo"),
         Entry(path: home + "/Movies", name: "影片", symbol: "film"),
         Entry(path: home + "/Music", name: "音乐", symbol: "music.note"),
         Entry(path: "/Applications", name: "应用程序", symbol: "square.grid.2x2"),
         Entry(path: home, name: "个人", symbol: "house"),
         Entry(path: home + "/Library/Mobile Documents/com~apple~CloudDocs", name: "iCloud云盘", symbol: "icloud")]
    }

    var entries: [Entry] {
        let common = Self.common(home: home)
        return paths.map { path in common.first { $0.path == path } ?? Entry(path: path, name: nil, symbol: "folder") }
    }
    /// 还没放上去的常用文件夹。
    var remaining: [Entry] { Self.common(home: home).filter { !paths.contains($0.path) } }
    var isFull: Bool { paths.count >= Self.limit }

    mutating func add(_ path: String) {
        let path = Self.standardized(path)
        if !isFull, !path.isEmpty, !paths.contains(path) { paths.append(path) }
    }

    /// 把一个换成另一个，位置不变；另一个已经在上面时两个对调。
    mutating func replace(_ old: String, with new: String) {
        let new = Self.standardized(new)
        guard let index = paths.firstIndex(of: old), !new.isEmpty, new != old else { return }
        if let other = paths.firstIndex(of: new) { paths.swapAt(index, other) } else { paths[index] = new }
    }

    mutating func remove(_ path: String) { paths.removeAll { $0 == path } }

    private static func standardized(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
