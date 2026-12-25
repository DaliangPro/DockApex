import CoreGraphics
import Foundation

/// 窗口列表子进程一次交回的所有桌面和桌面上的窗口。只含真正的窗口，最小化的、隐藏的 App 的不在里面。
struct DesktopWindowList: Equatable, Sendable {
    struct Space: Equatable, Sendable {
        var id: UInt64
        var isFullscreen: Bool
        /// 某块屏现在显示的就是它。
        var isCurrent: Bool
    }
    struct Window: Equatable, Sendable {
        var number: UInt32
        var pid: Int32
        var space: UInt64
        var size: CGSize
        var title: String
    }
    var spaces: [Space] = []
    /// 眼前桌面上的在前，同一个桌面里前面的在前。
    var windows: [Window] = []

    /// 一行文字，标题按 Base64 写，不会和分隔符混淆。
    var encoded: String {
        let spaces = spaces.map { "\($0.id) \($0.isFullscreen ? 1 : 0) \($0.isCurrent ? 1 : 0)" }.joined(separator: ";")
        let windows = windows.map { "\($0.number) \($0.pid) \($0.space) \($0.size.width) \($0.size.height) \(Data($0.title.utf8).base64EncodedString())" }
        return spaces + "|" + windows.joined(separator: ";")
    }

    init(spaces: [Space] = [], windows: [Window] = []) { self.spaces = spaces; self.windows = windows }

    init?(_ text: some StringProtocol) {
        let halves = text.split(separator: "|", omittingEmptySubsequences: false)
        guard halves.count == 2 else { return nil }
        spaces = halves[0].split(separator: ";").compactMap { item in
            let parts = item.split(separator: " ")
            guard parts.count == 3, let id = UInt64(parts[0]) else { return nil }
            return Space(id: id, isFullscreen: parts[1] == "1", isCurrent: parts[2] == "1")
        }
        windows = halves[1].split(separator: ";").compactMap { item in
            let parts = item.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 6, let number = UInt32(parts[0]), let pid = Int32(parts[1]), let space = UInt64(parts[2]),
                  let width = Double(parts[3]), let height = Double(parts[4]) else { return nil }
            let title = Data(base64Encoded: String(parts[5])).map { String(decoding: $0, as: UTF8.self) } ?? ""
            return Window(number: number, pid: pid, space: space, size: CGSize(width: width, height: height), title: title)
        }
    }

    /// 窗口在哪儿：眼前、第几个桌面，还是某个全屏页面。桌面号按各屏依次往下数，和调度中心一样，不算全屏页面。
    func place(of space: UInt64) -> SwitchableWindow.Place {
        guard let found = spaces.first(where: { $0.id == space }) else { return .here }
        if found.isCurrent { return .here }
        if found.isFullscreen { return .fullscreen }
        return .desktop((spaces.filter { !$0.isFullscreen }.firstIndex { $0.id == space } ?? 0) + 1)
    }
}

/// ⌥Tab 列出的一个窗口。
struct SwitchableWindow: Equatable, Sendable {
    enum Place: Equatable, Sendable { case here, desktop(Int), fullscreen, minimized, hidden }
    var number: UInt32
    var pid: Int32
    var title: String
    var size: CGSize
    var place: Place
    /// 最小化、隐藏的窗口按辅助功能里的编号还原。
    var accessibilityID: String?

    var isParked: Bool { place == .minimized || place == .hidden }
    /// 标题右边的灰字；就在眼前的不写。
    var note: String? {
        switch place {
        case .here: nil
        case .desktop(let index): "桌面 \(index)"
        case .fullscreen: "全屏"
        case .minimized: "已最小化"
        case .hidden: "已隐藏"
        }
    }

    /// 合成要列的窗口：桌面上的，加最小化、隐藏的；names 是有 Dock 图标的 App（进程号对应名字），别的一律不列。
    /// 按最近用过的排，没见过的按前后次序跟在后面，最小化和隐藏的排最后。
    static func arranged(_ list: DesktopWindowList, parked: [SwitchableWindow], names: [Int32: String], recent: [UInt32]) -> [SwitchableWindow] {
        var seen = Set<UInt32>()
        let current = Set(list.spaces.filter(\.isCurrent).map(\.id))
        // 所有桌面都显示的窗口每个桌面各报一次，留眼前的那次。
        let listed = list.windows.filter { current.contains($0.space) } + list.windows.filter { !current.contains($0.space) }
        var windows = listed.compactMap { window -> SwitchableWindow? in
            guard let name = names[window.pid], window.size.width >= 60, window.size.height >= 60, seen.insert(window.number).inserted else { return nil }
            return SwitchableWindow(number: window.number, pid: window.pid, title: window.title.isEmpty ? name : window.title,
                                    size: window.size, place: list.place(of: window.space))
        }
        windows += parked.compactMap { window in
            guard let name = names[window.pid], seen.insert(window.number).inserted else { return nil }
            var window = window
            if window.title.isEmpty { window.title = name }
            return window
        }
        var rank: [UInt32: Int] = [:]
        for (index, number) in recent.enumerated() where rank[number] == nil { rank[number] = index }
        return windows.enumerated().sorted { a, b in
            if a.element.isParked != b.element.isParked { return b.element.isParked }
            let left = rank[a.element.number] ?? .max, right = rank[b.element.number] ?? .max
            return left == right ? a.offset < b.offset : left < right
        }.map(\.element)
    }
}

/// 最近用过的窗口，最新的在前。
struct RecentWindows: Equatable, Sendable {
    private(set) var numbers: [UInt32] = []

    mutating func use(_ number: UInt32) {
        guard number != 0, numbers.first != number else { return }
        numbers.removeAll { $0 == number }
        numbers.insert(number, at: 0)
        if numbers.count > 200 { numbers.removeLast(numbers.count - 200) }
    }
}

/// ⌥Tab 面板的排布和选中怎么移动。
struct WindowSwitchGrid: Equatable, Sendable {
    enum Move: Sendable { case next, previous, left, right, up, down }

    static let padding: CGFloat = 8, tilePadding: CGFloat = 7
    static let picture = CGSize(width: 198, height: 124)
    /// 画面以外的高度：上边 7、画面下 6、一行字 18、下边 6。
    static let captionHeight: CGFloat = 37
    static let captionLine: CGFloat = 18

    let count: Int
    let columns: Int
    /// 画面缩小了多少；文字不跟着缩。
    let scale: CGFloat

    /// 每行五个；放不下时加列并缩小画面，取画面最大的那种排法。
    init(count: Int, area: CGSize) {
        self.count = count
        let wanted = min(max(count, 1), 5)
        var best: (columns: Int, scale: CGFloat) = (wanted, 0)
        for columns in wanted...max(wanted, min(count, 12)) {
            let rows = CGFloat((max(count, 1) + columns - 1) / columns)
            let across = ((area.width - Self.padding * 2) / CGFloat(columns) - Self.tilePadding * 2) / Self.picture.width
            let down = ((area.height - Self.padding * 2) / rows - Self.captionHeight) / Self.picture.height
            let scale = min(1, across, down)
            if scale > best.scale + 0.001 { best = (columns, scale) }
        }
        columns = best.columns
        // 再多也留得下图标和几个字。
        scale = max(best.scale, 0.4)
    }

    var rows: Int { (max(count, 1) + columns - 1) / columns }
    var pictureSize: CGSize { CGSize(width: (Self.picture.width * scale).rounded(), height: (Self.picture.height * scale).rounded()) }
    var tileSize: CGSize { CGSize(width: pictureSize.width + Self.tilePadding * 2, height: pictureSize.height + Self.captionHeight) }
    var size: CGSize {
        CGSize(width: CGFloat(columns) * tileSize.width + Self.padding * 2, height: CGFloat(rows) * tileSize.height + Self.padding * 2)
    }
    /// 左上为原点。
    func frame(_ index: Int) -> CGRect {
        CGRect(x: Self.padding + CGFloat(index % columns) * tileSize.width, y: Self.padding + CGFloat(index / columns) * tileSize.height,
               width: tileSize.width, height: tileSize.height)
    }

    /// 前后左右都首尾相接；上下为一行，下面那行短就停在最后一个。
    func index(from index: Int, _ move: Move) -> Int {
        guard count > 1 else { return 0 }
        switch move {
        case .next, .right: return (index + 1) % count
        case .previous, .left: return (index - 1 + count) % count
        case .down:
            guard rows > 1 else { return index }
            return index / columns == rows - 1 ? index % columns : min(index + columns, count - 1)
        case .up:
            guard rows > 1 else { return index }
            return index >= columns ? index - columns : min((rows - 1) * columns + index, count - 1)
        }
    }

    /// 刚按下时选中谁：眼前这个窗口排第一时选下一个，往前则选最后一个。
    static func start(count: Int, backward: Bool, currentIsFirst: Bool) -> Int {
        guard count > 1 else { return 0 }
        return backward ? count - 1 : currentIsFirst ? 1 : 0
    }
}
