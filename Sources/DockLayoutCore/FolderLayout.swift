import Foundation

enum DockPosition: String, Codable, Sendable { case bottom, left, right }

/// 显示器 UUID 在拔插和重新启动后保持身份，不用临时的 CGDirectDisplayID 存储设置。
enum DockDisplayMode: String, Codable, CaseIterable, Sendable {
    case primary
    case specific
    case followPointer
    case all
}

struct AppReference: Codable, Hashable, Identifiable, Sendable {
    var path: String
    var name: String
    var bundleIdentifier: String?
    var id: String { path }
    var appURL: URL { URL(fileURLWithPath: path) }

    init(path: String, name: String, bundleIdentifier: String?) {
        self.path = path
        self.name = name
        self.bundleIdentifier = bundleIdentifier
    }

    init?(url: URL) {
        let normalized = url.standardizedFileURL.resolvingSymlinksInPath()
        guard normalized.pathExtension.lowercased() == "app",
              let bundle = Bundle(url: normalized) else { return nil }
        path = normalized.path
        name = (bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle.localizedInfoDictionary?["CFBundleName"] as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? normalized.deletingPathExtension().lastPathComponent
        bundleIdentifier = bundle.bundleIdentifier
    }

    /// 启动器：名字相同、路径不同，标识是对方标识加“.后缀”（如 Hermes Setup 的 com.nousresearch.hermes.setup
    /// 拉起 com.nousresearch.hermes）。应用栏把启动器和它拉起的主程序当成同一个 App。
    func launches(_ app: AppReference) -> Bool {
        guard let own = bundleIdentifier, let target = app.bundleIdentifier, path != app.path else { return false }
        return name == app.name && own.hasPrefix(target + ".")
    }
}

/// 应用引用在磁盘变化后的处理：保留、换成新位置或新信息、移除（已卸载）。
enum AppReferenceUpdate: Equatable, Sendable {
    case keep
    case replace(AppReference)
    case remove
}

struct AppGroup: Codable, Identifiable, Equatable, Sendable {
    var id: UUID
    var name: String
    var apps: [AppReference]
}

struct ShelfFile: Codable, Equatable, Identifiable, Sendable {
    var path: String
    var name: String
    var isDirectory: Bool
    var id: String { "file:" + path }
    var url: URL { URL(fileURLWithPath: path) }

    init(url: URL) {
        let url = url.standardizedFileURL
        path = url.path
        name = FileManager.default.displayName(atPath: url.path)
        isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }
}

/// 未设置的选项沿用首次启动时读取的本机 Dock 偏好。
/// Dock 的深浅色：跟随系统，或固定一种。
enum DockAppearanceChoice: String, Codable, CaseIterable, Sendable { case system, light, dark }

struct ShelfOptions: Codable, Equatable, Sendable {
    var iconSize: Double = 37
    var maximumIconSize: Double = 62
    var magnification = true
    var showRunningIndicators = true
    var showRecentApplications = true
    var animateLaunching = true
    var minimizeToApplication: Bool?
    var displayMode: DockDisplayMode?
    var displayUUID: String?
    /// AI 做完时从图标上弹提示；nil 为开。
    var agentNotices: Bool?
    /// ⌥Tab 切换窗口；nil 为开。
    var windowSwitcher: Bool?
    /// 右键访达时图标旁边放哪几个文件夹（路径）；nil 为桌面、文稿、下载，见 FinderFolders。
    var finderFolders: [String]?
    /// 深浅色；nil 为跟随系统。
    var appearance: DockAppearanceChoice?
    /// 玻璃的不透明度，百分之几；nil 为 0，也就是全透明。
    var glassOpacity: Double?
    /// 最多到 80%：再高就看不出后面的画面和边缘的折射，不像玻璃了（用户 12-29 选定）。
    static let maximumGlassOpacity: Double = 80
    /// 混进多少底色，0～0.8。
    var glassShare: Double { min(max(glassOpacity ?? 0, 0), Self.maximumGlassOpacity) / 100 }
}


/// 应用栏上的小组件。种类用字符串保存：读到以后版本才有的种类时原样保留、只是不显示，配置照常可读。
extension ShelfModule {
    func hasSameShelfContent(as other: ShelfModule) -> Bool {
        files == other.files && fileDates == other.fileDates && autoFiles == other.autoFiles && unseen == other.unseen && autoIntake == other.autoIntake
    }
    mutating func copyShelfContent(from other: ShelfModule) {
        files = other.files; fileDates = other.fileDates; autoFiles = other.autoFiles; unseen = other.unseen; autoIntake = other.autoIntake
    }
}

struct ShelfModule: Codable, Equatable, Identifiable, Sendable {
    /// 只看一项（CPU 或内存）的水箱。
    static let systemStatus = "system-status"
    /// 几项一起看的圆环。
    static let systemOverview = "system-overview"
    static let fileShelf = "file-shelf"
    static let shortcuts = "shortcuts"
    static let nextMeeting = "next-meeting"
    static let disks = "disks"
    static let aiUsage = "ai-usage"
    static let quickControls = "quick-controls"
    static let sound = "sound"
    static let weather = "weather"
    static let clock = "clock"
    static let timer = "timer"
    static let batteries = "batteries"
    static let days = "days"

    var uuid: UUID
    var kind: String
    /// 占几格：1、2 或 4；只在应用栏位于底部时生效，左右两侧一律按 1 格显示。
    var span: Int
    /// 收纳栏里的文件路径（只记引用），最新收进的在前。
    var files: [String]?
    /// 收纳栏各文件收进的时间（1970 年起的秒数）。
    var fileDates: [String: Double]?
    /// 收纳栏里自动收进的文件（新截图、新下载）：放一段时间后自己移走；用户拖进来的不在这里，一直留着。
    var autoFiles: [String]?
    /// 收纳栏里还没看过的新文件：栏上和面板里带一个强调色小点。
    var unseen: [String]?
    /// 收纳栏是否已开始自动收件：第一次点开或拖入文件时打开，此后每次启动都收。
    var autoIntake: Bool?
    /// 快捷指令小组件上依次排列的快捷指令名称。
    var shortcuts: [String]?
    /// 各个按钮的图标（系统符号名）和颜色（按钮颜色表里的序号），与 shortcuts 同样排列；空字符串、-1 或缺少时用默认的。
    var shortcutIcons: [String]?
    var shortcutColors: [Int]?
    /// AI 用量栏上勾了哪几家（见 AIUsageChoice）；日期倒计时定住的那一个（id，nil 为最近的）；系统状态小组件显示什么："cpu"、"memory"；1.15 以前 nil 表示全部，读到时改成全局状态（见 normalize）。
    var display: String?
    /// AI 用量各家选定看哪个额度：家名对 AIUsageWindow.id；没写的那家看用得最多的。
    var usageWindows: [String: String]?
    /// 在 AI 用量面板里点一行换了看哪几家时，记下点之前的样子，取消时照它还原；没换过为 nil。
    var usageBefore: AIUsageBefore?
    /// 设备电量栏上不看的设备（名字）；新连上的默认都看。
    var hiddenDevices: [String]?
    /// 防休眠上次选的时长（分钟）；nil 为一直开着。
    var minutes: Int?
    /// 计时器上次用的时长（秒）；nil 为 5 分钟。
    var seconds: Int?
    /// 天气存下的城市（nil 为只看当前位置，没有坐标的那项是当前位置），或时钟里的城市（没有时区的那项是本机）；排第一的显示在栏上。
    var places: [ShelfPlace]?
    /// 1.37 以前天气正在看第几个城市，读到时换成排第一（见 settlePlaces）。
    var placeIndex: Int?
    /// 放在 App 之间时，前面最近的 App 或分组（固定项，或运行中、最近使用的 App）的条目 id；nil 表示排在分隔线右侧。
    /// 这只是存储方式：拖动、增删时按统一队列维护（见 ShelfConfiguration.applyLeftSequence），小组件不跟着某个 App 走。
    var after: String?

    var id: String { "module:" + uuid.uuidString }

    init(uuid: UUID = UUID(), kind: String, span: Int, files: [String]? = nil, shortcuts: [String]? = nil, display: String? = nil) {
        self.uuid = uuid; self.kind = kind; self.span = span; self.files = files; self.shortcuts = shortcuts; self.display = display
    }
}

enum ShelfItem: Codable, Equatable, Identifiable, Sendable {
    case app(AppReference)
    case group(UUID)

    var id: String {
        switch self {
        case .app(let app): "app:" + app.path
        case .group(let id): "group:" + id.uuidString
        }
    }
}

struct ShelfConfiguration: Codable, Equatable, Sendable {
    var version = 1
    var items: [ShelfItem] = []
    var groups: [AppGroup] = []
    var position: DockPosition = .bottom
    var autoHide = false
    var options: ShelfOptions?
    var files: [ShelfFile]?
    var recentApplications: [AppReference]?
    /// 小组件，排在分隔线右侧的文件夹与废纸篓之前；旧版本读到会忽略这一项。
    var modules: [ShelfModule]?
    /// 日期倒计时里的日子：几个小组件共用一份，小组件移除后仍留着。
    var days: [CountdownDay]?

    func apps(for id: String) -> [AppReference] {
        guard let item = items.first(where: { $0.id == id }) else { return [] }
        switch item {
        case .app(let app): return [app]
        case .group(let groupID): return groups.first(where: { $0.id == groupID })?.apps ?? []
        }
    }

    mutating func normalize() {
        if var list = modules {
            var seen = Set<UUID>()
            list = list.filter { seen.insert($0.uuid).inserted }
            for index in list.indices { list[index].span = [1, 2, 4].contains(list[index].span) ? list[index].span : 1 }
            // 1.16 起“全部”从系统状态里分出来，单独是全局状态。
            for index in list.indices where list[index].kind == ShelfModule.systemStatus && list[index].display == nil {
                list[index].kind = ShelfModule.systemOverview; list[index].span = max(2, list[index].span)
            }
            for index in list.indices where list[index].placeIndex != nil { list[index].settlePlaces() }
            // 1.16 起收纳栏没有大号，原来放大号的改成中号。
            for index in list.indices where list[index].kind == ShelfModule.fileShelf { list[index].span = min(2, list[index].span) }
            modules = list.isEmpty ? nil : list
        }
        var groupIDs = Set<UUID>()
        var memberPaths = Set<String>()
        groups = groups.compactMap { group in
            guard groupIDs.insert(group.id).inserted else { return nil }
            var group = group
            group.apps = group.apps.filter { memberPaths.insert($0.path).inserted }
            return group.apps.isEmpty ? nil : group
        }
        let validGroups = Set(groups.map(\.id))
        var itemIDs = Set<String>()
        items = items.filter { item in
            guard itemIDs.insert(item.id).inserted else { return false }
            switch item {
            case .app(let app): return !memberPaths.contains(app.path)
            case .group(let id): return validGroups.contains(id)
            }
        }
        let placed = Set(items.compactMap { item -> UUID? in
            if case .group(let id) = item { return id }; return nil
        })
        for group in groups where !placed.contains(group.id) { items.append(.group(group.id)) }
    }

    /// 两个入口在目标位置变成一个；所有运行状态由展示层计算，不改变成员关系。
    @discardableResult
    mutating func merge(sourceID: String, targetID: String) -> UUID? {
        guard sourceID != targetID,
              let targetIndex = items.firstIndex(where: { $0.id == targetID }),
              items.contains(where: { $0.id == sourceID }) else { return nil }
        let members = apps(for: targetID) + apps(for: sourceID)
        guard !members.isEmpty else { return nil }
        let targetGroup: AppGroup? = if case .group(let id) = items[targetIndex] {
            groups.first(where: { $0.id == id })
        } else { nil }
        let sourceGroupID: UUID? = if case .group(let id) = items.first(where: { $0.id == sourceID }) { id } else { nil }
        let memberPaths = Set(members.map(\.path))
        // 原生 Dock 会额外显示组内运行图标；虚拟提到顶层后，仍须转移真实成员归属。
        // 整组及自身成员、或恰好已组成同一组时保留原组身份和名称。
        if let existing = groups.first(where: { Set($0.apps.map(\.path)) == memberPaths }),
           sourceGroupID == existing.id || targetGroup?.id == existing.id || (sourceGroupID == nil && targetGroup == nil) {
            normalize()
            return existing.id
        }
        let group = AppGroup(id: targetGroup?.id ?? UUID(), name: targetGroup?.name ?? "新分组", apps: members)
        let insertion = items[..<targetIndex].filter { $0.id != sourceID }.count
        items.removeAll { $0.id == sourceID || $0.id == targetID }
        groups.removeAll { $0.id == sourceGroupID || $0.id == targetGroup?.id }
        for index in groups.indices { groups[index].apps.removeAll { memberPaths.contains($0.path) } }
        groups.append(group)
        items.insert(.group(group.id), at: min(insertion, items.count))
        normalize()
        return groups.contains(where: { $0.id == group.id }) ? group.id : nil
    }

    /// 应用栏左侧的统一队列：分隔线右侧那组小组件之前的所有条目（固定项、运行中和最近使用的 App、放在其中的小组件），
    /// 按显示顺序（`shown` 是栏上这些条目）；栏上没显示的固定项按配置顺序补在后面。
    func leftSequence(shown: [String]) -> [String] {
        let moduleIDs = Set((modules ?? []).map(\.id))
        let placed = Set((modules ?? []).filter { $0.after != nil }.map(\.id))
        let sequence = shown.filter { !moduleIDs.contains($0) || placed.contains($0) }
        let present = Set(sequence)
        return sequence + items.map(\.id).filter { !present.contains($0) }
    }

    /// 把统一队列写回：固定项按队列顺序排；队列里的小组件记下前面最近的 App 或分组（可以是运行中、最近使用的 App），
    /// 并按队列顺序排在配置最前；不在队列里的小组件排在分隔线右侧，保持原有先后。
    /// `hidden` 是此刻没显示在栏上的小组件（外接磁盘没插），不在队列里也保留原来的位置。
    mutating func applyLeftSequence(_ sequence: [String], hidden: Set<String> = []) {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let queued = Set(sequence)
        items = sequence.compactMap { byID[$0] } + items.filter { !queued.contains($0.id) }
        guard var modules else { return }
        let moduleIDs = Set(modules.map(\.id))
        var anchor = items.first?.id
        var placed: [String] = []
        for id in sequence {
            if !moduleIDs.contains(id) { anchor = id }
            else if let index = modules.firstIndex(where: { $0.id == id }) { modules[index].after = anchor; placed.append(id) }
        }
        for index in modules.indices where !placed.contains(modules[index].id) && !hidden.contains(modules[index].id) { modules[index].after = nil }
        self.modules = placed.compactMap { id in modules.first { $0.id == id } } + modules.filter { !placed.contains($0.id) }
    }

    /// 小组件前面的固定项被移走（移出应用栏、并进分组、分组解散）后，小组件留在原处：
    /// 原位置上换了新条目（如并成的分组）就接着跟它，否则跟再往前仍在的那一项。跟着运行中 App 的不在这里处理。
    mutating func keepModulesInPlace(previous: ShelfConfiguration) {
        guard var modules else { return }
        let remaining = Set(items.map(\.id)), old = previous.items.map(\.id), oldSet = Set(old)
        for index in modules.indices {
            guard let anchor = modules[index].after, oldSet.contains(anchor), !remaining.contains(anchor) else { continue }
            let before = old.firstIndex(of: anchor).flatMap { old[..<$0].last(where: remaining.contains) }
            let slot = before.flatMap { id in items.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
            if slot < items.count, !oldSet.contains(items[slot].id) { modules[index].after = items[slot].id }
            else { modules[index].after = before ?? items.first?.id }
        }
        self.modules = modules
    }

    mutating func reorder(id: String, insertionIndex: Int) {
        guard let oldIndex = items.firstIndex(where: { $0.id == id }) else { return }
        let item = items.remove(at: oldIndex)
        let adjusted = insertionIndex - (oldIndex < insertionIndex ? 1 : 0)
        items.insert(item, at: max(0, min(adjusted, items.count)))
    }

    /// 磁盘上的应用变了（卸载、移动、重装）之后，按 resolve 的结论原位替换或移除应用栏、分组与最近使用里的引用，
    /// 再整理掉空分组与重复入口。同一引用只问一次 resolve（同一路径的旧副本可能带着旧包名，要分开问）；
    /// 返回有变化的旧引用及结论。
    @discardableResult
    mutating func updateApplications(_ resolve: (AppReference) -> AppReferenceUpdate) -> [AppReference: AppReferenceUpdate] {
        var decided: [AppReference: AppReferenceUpdate] = [:]
        func updated(_ app: AppReference) -> AppReference? {
            let decision = decided[app] ?? resolve(app)
            decided[app] = decision
            switch decision {
            case .keep: return app
            case .replace(let next): return next
            case .remove: return nil
            }
        }
        items = items.compactMap { item in
            guard case .app(let app) = item else { return item }
            return updated(app).map(ShelfItem.app)
        }
        for index in groups.indices { groups[index].apps = groups[index].apps.compactMap(updated) }
        var recentPaths = Set<String>()
        recentApplications = recentApplications?.compactMap(updated).filter { recentPaths.insert($0.path).inserted }
        normalize()
        return decided.filter { $0.value != .keep }
    }

    mutating func dissolve(_ id: UUID) {
        guard let group = groups.first(where: { $0.id == id }) else { return }
        let index = items.firstIndex(of: .group(id)) ?? items.count
        items.removeAll { $0 == .group(id) }
        groups.removeAll { $0.id == id }
        items.insert(contentsOf: group.apps.map(ShelfItem.app), at: min(index, items.count))
        normalize()
    }
}

/// 自动移除前应用在应用栏或分组里的位置。它很快又装回来时（例如更新程序先删旧包、再放新包）放回这里。
/// 分组记下名字和它在应用栏里的位置：成员都被移除、分组随之消失后，装回来时按原名原位重建。
enum ShelfPlacement: Equatable, Sendable {
    case pinned(index: Int)
    case group(UUID, name: String, slot: Int, index: Int)
}

extension ShelfConfiguration {
    private func contains(_ app: AppReference) -> Bool {
        items.contains { if case .app(let pinned) = $0 { return pinned.path == app.path }; return false }
            || groups.contains { $0.apps.contains { $0.path == app.path } }
    }

    func placement(of app: AppReference) -> ShelfPlacement? {
        if let index = items.firstIndex(where: { if case .app(let pinned) = $0 { return pinned.path == app.path }; return false }) {
            return .pinned(index: index)
        }
        for group in groups {
            guard let index = group.apps.firstIndex(where: { $0.path == app.path }) else { continue }
            let slot = items.firstIndex(of: .group(group.id)) ?? items.count
            return .group(group.id, name: group.name, slot: slot, index: index)
        }
        return nil
    }

    /// 放回原处；已经在应用栏或分组里就不重复放。分组已随成员移除而消失时，按原名原位重建。
    @discardableResult
    mutating func restore(_ app: AppReference, at placement: ShelfPlacement) -> Bool {
        guard !contains(app) else { return false }
        switch placement {
        case .pinned(let index):
            items.insert(.app(app), at: min(index, items.count))
        case .group(let id, let name, let slot, let index):
            if let group = groups.firstIndex(where: { $0.id == id }) {
                groups[group].apps.insert(app, at: min(index, groups[group].apps.count))
            } else {
                groups.append(AppGroup(id: id, name: name, apps: [app]))
                items.insert(.group(id), at: min(slot, items.count))
            }
        }
        normalize()
        return true
    }
}

enum FolderLayout {
    /// 应用所在文件夹的监视是递归的：开发目录里的构建、App 自己写缓存等无关写入也会报上来，每次都要重读几十个
    /// Info.plist、刷新应用栏。只认引用的应用包本身及其内部，和各监视文件夹第一层的 .app（装上、移走、改名）。
    static func relevantApplicationChanges(_ paths: [String], applications: Set<String>, extraFolders: [String]) -> [String] {
        let folders = Set(applications.map { ($0 as NSString).deletingLastPathComponent } + extraFolders)
        return paths.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }.filter { path in
            applications.contains { path == $0 || path.hasPrefix($0 + "/") }
                || (path.hasSuffix(".app") && folders.contains((path as NSString).deletingLastPathComponent))
        }
    }
}
