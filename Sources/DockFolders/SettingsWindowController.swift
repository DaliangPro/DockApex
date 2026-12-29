import AppKit
import EventKit
import SwiftUI
import UniformTypeIdentifiers

/// 设置窗口：左边选页，右边是这一页的内容。只负责显示和把改动交给应用控制器，自己不存盘。
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    enum Page: String, CaseIterable, Identifiable {
        case dock, groups, widgets, general
        var id: String { rawValue }
        var title: String { switch self { case .dock: "Dock"; case .groups: "分组"; case .widgets: "小组件"; case .general: "通用" } }
    }

    struct Actions {
        /// 改一项布局或选项；message 记进活动日志。
        var change: (String, (inout ShelfConfiguration) -> Void) -> Void
        var size: (Double, Bool) -> Void
        var magnification: (Double, Bool) -> Void
        /// 玻璃的不透明度，百分之几。
        var glass: (Double, Bool) -> Void
        var display: (DockDisplayMode, String?) -> Void
        var groups: ([AppGroup]) -> Void
        var dissolve: (UUID) -> Void
        /// 新建分组，返回它的编号。
        var createGroup: ([AppReference]) -> UUID?
        /// 加一个小组件，返回它的条目 id；没指定几格的用默认大小。
        var addWidget: (DockWidgetKind, Int?) -> String?
        var updateWidget: (ShelfModule, String) -> Void
        var removeWidget: (String) -> Void
        var toggleLogin: () -> Void
        /// 弹一条某家“做完了”看看样子，一直挂着；nil 是收起。
        var testAgentNotice: (AIService?) -> Void
    }

    static let size = NSSize(width: 760, height: 620)
    let model: SettingsModel
    private var window: NSWindow?
    var isVisible: Bool { window?.isVisible == true }

    init(widgets: DockWidgetController, actions: Actions) {
        model = SettingsModel(widgets: widgets, actions: actions)
    }

    func show(_ page: Page? = nil, groupID: UUID? = nil, widgetID: String? = nil, configuration: ShelfConfiguration) {
        // 先给布局再切页：切到小组件页时就要按布局选中一个。
        model.configuration = configuration
        if let groupID { model.openGroupID = groupID }
        if let widgetID { model.selectedWidgetID = widgetID }
        // 窗口开着时与点侧栏一样滑过去。
        if let page { if isVisible { model.open(page) } else { model.page = page } }
        model.refreshDisplays(); model.refreshAccess(); model.refreshStage()
        if model.backdrop == nil { Task { [model] in model.backdrop = await DockStage.loadBackdrop() } }
        if window == nil {
            let window = makeWindow()
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = "DockApex 设置"
        window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: SettingsView(model: model))
        // 窗口尺寸由这里定；让内容去定会把标题栏的高度再加一遍。
        content.sizingOptions = []
        window.contentView = content
        window.setContentSize(Self.size)
        window.delegate = self
        DockLook.followSystem(window)
        return window
    }

    /// 布局或选项变了：窗口开着才更新，不打开窗口、不抢焦点。
    func refresh(_ configuration: ShelfConfiguration, items: [DockDisplayItem]) {
        model.dockItems = items
        guard isVisible else { return }
        if model.configuration != configuration { model.configuration = configuration }
        model.refreshStage()
    }

    /// 栏上小组件的内容变了（数值、新文件）：示意 Dock 跟着变。
    func widgetsChanged() { if isVisible { model.refreshStage() } }

    /// 从系统设置授权回来，或接上、拔掉显示器后。
    func windowDidBecomeKey(_ notification: Notification) { model.refreshDisplays(); model.refreshAccess() }
}

@MainActor
final class SettingsModel: ObservableObject {
    @Published var page = SettingsWindowController.Page.dock {
        willSet {
            let all = SettingsWindowController.Page.allCases
            if newValue != page { movesDown = all.firstIndex(of: newValue)! > all.firstIndex(of: page)! }
        }
        didSet { if page == .widgets { refreshStage() } }
    }
    /// 最近一次切页是不是往下走，新页从那一边滑入。
    private(set) var movesDown = true
    @Published var configuration = ShelfConfiguration()
    @Published var openGroupID: UUID?
    @Published var displays: [DockDisplayDescriptor] = []
    @Published var opensAtLogin = LoginItemService.isEnabled
    @Published var access: [Access] = []
    /// 测试的小条正挂着。
    @Published var isTestingAgentNotice = false
    /// 示意 Dock 上的条目：全部小组件，加上离它们最近的几个图标。
    @Published var stage: [DockStageItem] = []
    @Published var selectedWidgetID: String?
    /// 小组件页选中的种类；没放到栏上的也能选，看它的样子。
    @Published var selectedKindName: String?
    /// 选中的那一种，各种大小在栏上的样子。
    @Published var sizes: [WidgetSizePreview] = []
    /// 示意 Dock 垫的背景；开窗口时就准备，切到小组件页不会先后变一下。
    @Published var backdrop: NSImage?
    /// 应用栏此刻的条目，按栏上的顺序。
    var dockItems: [DockDisplayItem] = []
    let widgets: DockWidgetController

    /// 换到一页：侧栏的选中块和页面一起滑过去。
    func open(_ next: SettingsWindowController.Page) {
        guard next != page else { return }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { page = next }
    }

    let actions: SettingsWindowController.Actions
    /// 请求日历和提醒事项时要一直留着，放掉了系统就不弹窗。
    private lazy var events = EKEventStore()

    init(widgets: DockWidgetController, actions: SettingsWindowController.Actions) {
        self.widgets = widgets; self.actions = actions
    }

    var options: ShelfOptions { configuration.options ?? ShelfOptions() }

    func refreshDisplays() { displays = DockDisplayCoordinator.availableDisplays }

    // MARK: 登录项与权限

    enum AccessKind: String { case accessibility = "辅助功能", screen = "屏幕录制", calendar = "日历", reminders = "提醒事项" }
    struct Access: Identifiable, Equatable {
        let kind: AccessKind
        let note: String
        var granted: Bool
        var id: String { kind.rawValue }
    }

    func refreshAccess() {
        LoginItemService.refresh { [weak self] in self?.opensAtLogin = LoginItemService.isEnabled }
        opensAtLogin = LoginItemService.isEnabled
        let next = [
            Access(kind: .accessibility, note: "窗口给 Dock 让位、最小化和还原", granted: AXIsProcessTrusted()),
            Access(kind: .screen, note: "窗口预览、⌥Tab 和最小化缩略图", granted: CGPreflightScreenCaptureAccess()),
            Access(kind: .calendar, note: "“今天”小组件里的日程", granted: EKEventStore.authorizationStatus(for: .event) == .fullAccess),
            Access(kind: .reminders, note: "“今天”小组件里的待办", granted: EKEventStore.authorizationStatus(for: .reminder) == .fullAccess),
        ]
        if access != next { access = next }
    }

    /// 没问过的由系统弹窗问一次；问过又没给的，打开系统设置里对应的那一页。
    func allow(_ kind: AccessKind) {
        func open(_ pane: String) {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) { NSWorkspace.shared.open(url) }
        }
        switch kind {
        case .accessibility:
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            open("Privacy_Accessibility")
        case .screen:
            if !CGRequestScreenCaptureAccess() { open("Privacy_ScreenCapture") }
        case .calendar:
            guard EKEventStore.authorizationStatus(for: .event) == .notDetermined else { open("Privacy_Calendars"); return }
            events.requestFullAccessToEvents { [weak self] _, _ in Task { @MainActor in self?.refreshAccess() } }
        case .reminders:
            guard EKEventStore.authorizationStatus(for: .reminder) == .notDetermined else { open("Privacy_Reminders"); return }
            events.requestFullAccessToReminders { [weak self] _, _ in Task { @MainActor in self?.refreshAccess() } }
        }
    }

    // MARK: 分组

    func update(_ id: UUID, _ change: (inout AppGroup) -> Void) {
        var groups = configuration.groups
        guard let index = groups.firstIndex(where: { $0.id == id }) else { return }
        change(&groups[index])
        guard groups != configuration.groups else { return }
        actions.groups(groups)
    }

    func add(_ urls: [URL], to id: UUID) {
        update(id) { group in
            for app in urls.compactMap(AppReference.init(url:)) where !group.apps.contains(where: { $0.path == app.path }) { group.apps.append(app) }
        }
    }

    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        update(id) { $0.name = name }
    }

    func pickApps(for id: UUID?) {
        let picker = NSOpenPanel()
        picker.message = id == nil ? "选择要放进新分组的 App" : "选择要加进分组的 App"
        picker.prompt = id == nil ? "新建分组" : "添加"
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        picker.allowedContentTypes = [.applicationBundle]
        picker.canChooseDirectories = false; picker.canChooseFiles = true; picker.allowsMultipleSelection = true
        guard picker.runModal() == .OK else { return }
        if let id { add(picker.urls, to: id) }
        else if let created = actions.createGroup(picker.urls.compactMap(AppReference.init(url:))) { openGroupID = created }
    }

    // MARK: 访达旁的文件夹

    var finderFolders: FinderFolders { FinderFolders(saved: options.finderFolders) }

    func updateFinderFolders(_ change: (inout FinderFolders) -> Void) {
        var next = finderFolders
        change(&next)
        guard next != finderFolders else { return }
        actions.change("访达旁的文件夹已更新。") { [options] in
            var changed = $0.options ?? options; changed.finderFolders = next.paths; $0.options = changed
        }
    }

    /// 从访达里挑一个文件夹；取消时为 nil。
    func pickFolder() -> String? {
        let picker = NSOpenPanel()
        picker.message = "选择要放在访达旁的文件夹"
        picker.prompt = "选择"
        picker.canChooseDirectories = true; picker.canChooseFiles = false; picker.allowsMultipleSelection = false
        return picker.runModal() == .OK ? picker.url?.path : nil
    }

    func dissolve(_ group: AppGroup) {
        let alert = NSAlert()
        alert.messageText = "解散“\(group.name)”？"
        alert.informativeText = "里面的 App 会回到 Dock 上单独显示，不会被卸载。"
        alert.addButton(withTitle: "解散")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if openGroupID == group.id { openGroupID = nil }
        actions.dissolve(group.id)
    }
}

// MARK: - 公共样式

/// 四级字号和一套间距；底色中性，靠深浅分层，不画边框和分割线。
enum SettingsStyle {
    static let title = Font.system(size: 17, weight: .semibold)
    static let body = Font.system(size: 13)
    static let note = Font.system(size: 11)
    static let edge: CGFloat = 24
    static let inset: CGFloat = 14
    static let gap: CGFloat = 16
    static let boxRadius: CGFloat = 12
    /// 整扇窗的底：侧栏和页面同在一块底上、左右不分界，与 ProNotch 的窗框同色（#FFFFFF／#181818）。
    static let page = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(srgbRed: 24 / 255, green: 24 / 255, blue: 24 / 255, alpha: 1) : .white })
    /// 侧栏：选中项和其余项的字，选中的底，悬停的底（淡一半）。
    static let navOn = Color(nsColor: NSColor(name: nil) { NSColor(white: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.98 : 0.12, alpha: 1) })
    static let navOff = Color(nsColor: NSColor(name: nil) { NSColor(white: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.753 : 0.333, alpha: 1) })
    static let navSelected = Color(nsColor: NSColor(name: nil) { NSColor(white: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 1 : 0, alpha: 0.1) })
    static let navHover = Color(nsColor: NSColor(name: nil) { NSColor(white: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 1 : 0, alpha: 0.05) })
    static let box = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.06) : NSColor(white: 0, alpha: 0.038) })
    static let fill = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(white: 1, alpha: 0.12) : NSColor(white: 0, alpha: 0.075) })
}

struct SettingsBox<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(SettingsStyle.box, in: RoundedRectangle(cornerRadius: SettingsStyle.boxRadius, style: .continuous))
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    var note: String?
    @ViewBuilder var control: Control
    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(SettingsStyle.body)
                if let note { Text(note).font(SettingsStyle.note).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 12)
            control
        }
        .padding(.horizontal, SettingsStyle.inset)
        .frame(minHeight: note == nil ? 40 : 46)
    }
}

/// 指针停在图标上时左上角的小减号。
struct RemoveBadge: View {
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "minus").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                .frame(width: 17, height: 17).background(Color(nsColor: .systemGray), in: Circle()).contentShape(Circle())
        }.buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

/// 圆形加号、减号。
struct RoundSymbolButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 26
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size * 0.46, weight: .medium)).foregroundStyle(hovered ? Color.white : .primary)
                .frame(width: size, height: size)
                .background(hovered ? Color.accentColor : SettingsStyle.fill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }.accessibilityLabel(label).help(label)
    }
}

private struct CapsuleTextButton: View {
    let title: String
    let action: () -> Void
    @State private var hovered = false
    var body: some View {
        Button(action: action) {
            Text(title).font(.system(size: 12)).foregroundStyle(hovered ? Color.white : .primary)
                .padding(.horizontal, 12).frame(height: 26)
                .background(hovered ? Color.accentColor : SettingsStyle.fill, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
    }
}

/// 点开是一列可选项的文字按钮。
private struct CapsuleMenuButton<Items: View>: View {
    let title: String
    var symbol: String?
    /// 名字最多占多宽，再长就省略中间。
    var limit: CGFloat = .infinity
    var isDimmed = false
    @ViewBuilder let items: Items
    @State private var hovered = false
    var body: some View {
        Menu { items } label: {
            HStack(spacing: 5) {
                Group {
                    if let symbol { Image(systemName: symbol).font(.system(size: 12)) }
                    Text(title).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                        .frame(width: min(limit, ceil((title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width) + 1))
                }.opacity(isDimmed ? 0.4 : 1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(hovered ? Color.white : .primary)
            .padding(.horizontal, 12).frame(height: 26)
            .background(hovered ? Color.accentColor : SettingsStyle.fill, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().onHover { hovered = $0 }
    }
}

/// 圆形加号，点开是一列可选项。
private struct RoundMenuButton<Items: View>: View {
    let label: String
    @ViewBuilder let items: Items
    @State private var hovered = false
    var body: some View {
        Menu { items } label: {
            Image(systemName: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(hovered ? Color.white : .primary)
                .frame(width: 26, height: 26)
                .background(hovered ? Color.accentColor : SettingsStyle.fill, in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().onHover { hovered = $0 }.accessibilityLabel(label).help(label)
    }
}

// MARK: - 窗口

struct SettingsView: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(model: model)
            // 切页时新页从切换的方向滑入，旧页原地淡出，所以两页要叠着放。
            ZStack {
                SettingsPageView(model: model, page: model.page).id(model.page)
                    .transition(.asymmetric(insertion: .offset(y: model.movesDown ? 28 : -28).combined(with: .opacity), removal: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(SettingsStyle.page)
        .ignoresSafeArea()
    }
}

/// 一页的标题和内容。每页从头开始滚，不沿用上一页的位置；小组件页自己滚，上半截固定。
private struct SettingsPageView: View {
    @ObservedObject var model: SettingsModel
    let page: SettingsWindowController.Page

    var body: some View {
        if page == .widgets {
            VStack(alignment: .leading, spacing: 12) {
                Text(page.title).font(SettingsStyle.title).padding(.horizontal, SettingsStyle.edge).padding(.bottom, 2)
                WidgetSettingsPage(model: model)
            }.padding(.top, 20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: SettingsStyle.gap) {
                    Text(page.title).font(SettingsStyle.title)
                    switch page {
                    case .dock: DockSettingsPage(model: model)
                    case .groups: GroupSettingsPage(model: model)
                    case .widgets: EmptyView()
                    case .general: GeneralSettingsPage(model: model)
                    }
                }
                .padding(.horizontal, SettingsStyle.edge).padding(.top, 20).padding(.bottom, SettingsStyle.edge)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Dock

private struct DockSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let options = model.options
        SettingsBox {
            SettingsRow(title: "大小") {
                slider(value: options.iconSize, range: 16...128, low: "小", label: "大小", change: model.actions.size)
            }
            SettingsRow(title: "悬停放大") {
                // 最左端是图标现在的大小，也就是不放大。
                slider(value: options.magnification ? max(options.maximumIconSize, options.iconSize) : options.iconSize,
                       range: options.iconSize...max(options.iconSize + 1, 128), low: "关", label: "悬停放大", change: model.actions.magnification)
            }
        }
        SettingsBox {
            SettingsRow(title: "外观") {
                Picker("外观", selection: Binding(get: { options.appearance ?? .system }, set: { value in
                    model.actions.change("Dock 外观改为\(Self.name(value))。") {
                        var next = $0.options ?? options; next.appearance = value == .system ? nil : value; $0.options = next
                    }
                })) {
                    ForEach(DockAppearanceChoice.allCases, id: \.self) { Text(Self.name($0)).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            // 退回系统玻璃时调不了。
            if DockGlassBackdropView.isPreferred {
                SettingsRow(title: "玻璃") {
                    slider(value: options.glassShare * 100, range: 0...ShelfOptions.maximumGlassOpacity, low: "透明", high: "不透明", label: "玻璃不透明度", change: model.actions.glass)
                }
            }
        }
        SettingsBox {
            SettingsRow(title: "位置") {
                Picker("位置", selection: Binding(get: { model.configuration.position }, set: { value in
                    model.actions.change("应用栏位置已更新。") { $0.position = value }
                })) {
                    Text("左侧").tag(DockPosition.left); Text("底部").tag(DockPosition.bottom); Text("右侧").tag(DockPosition.right)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            SettingsRow(title: "显示器") { displayPicker }
            SettingsRow(title: "自动隐藏") {
                toggle("自动隐藏", model.configuration.autoHide) { on in
                    model.actions.change(on ? "应用栏已自动隐藏，移到屏幕边缘唤出。" : "应用栏已始终显示。") { $0.autoHide = on }
                }
            }
            SettingsRow(title: "显示最近使用的 App") {
                toggle("显示最近使用的 App", options.showRecentApplications) { on in
                    model.actions.change(on ? "没固定的 App 退出后会留在“最近使用”里。" : "没固定的 App 退出后不再留在应用栏。") {
                        var next = $0.options ?? options; next.showRecentApplications = on; $0.options = next
                    }
                }
            }
        }
        SettingsBox {
            SettingsRow(title: "访达旁的文件夹") { finderFolders }
            SettingsRow(title: "⌥Tab 切换窗口", note: options.windowSwitcher != false && WindowSwitcher.shared.isTaken ? "⌥Tab 已被别的 App 占用" : nil) {
                toggle("⌥Tab 切换窗口", options.windowSwitcher != false) { on in
                    model.actions.change(on ? "按 ⌥Tab 在窗口之间切换。" : "⌥Tab 不再切换窗口。") {
                        var next = $0.options ?? options; next.windowSwitcher = on; $0.options = next
                    }
                }
            }
            SettingsRow(title: "AI 做完时提醒") {
                HStack(spacing: 12) {
                    if model.isTestingAgentNotice { CapsuleTextButton(title: "停止") { model.actions.testAgentNotice(nil) } }
                    CapsuleMenuButton(title: "测试") {
                        ForEach(AIService.allCases, id: \.self) { service in Button(service.name) { model.actions.testAgentNotice(service) } }
                    }
                    toggle("AI 做完时提醒", options.agentNotices != false) { on in
                        model.actions.change(on ? "AI 做完时会从图标上弹提示。" : "AI 做完时不再提示。") {
                            var next = $0.options ?? options; next.agentNotices = on; $0.options = next
                        }
                    }
                }
            }
        }
    }

    /// 点文件夹换成别的或移除，加号再放一个。
    private var finderFolders: some View {
        let folders = model.finderFolders
        return HStack(spacing: 8) {
            ForEach(folders.entries, id: \.path) { entry in
                let name = ShelfAppActions.folderName(entry), exists = FileManager.default.fileExists(atPath: entry.path)
                CapsuleMenuButton(title: name, symbol: entry.symbol, limit: 64, isDimmed: !exists) {
                    choices(folders) { path in model.updateFinderFolders { $0.replace(entry.path, with: path) } }
                    Divider()
                    Button("移除") { model.updateFinderFolders { $0.remove(entry.path) } }
                }.help(exists ? (entry.path as NSString).abbreviatingWithTildeInPath : "“\(name)”已移动或不存在")
            }
            if !folders.isFull {
                RoundMenuButton(label: "添加文件夹") { choices(folders) { path in model.updateFinderFolders { $0.add(path) } } }
            }
        }
    }

    @ViewBuilder private func choices(_ folders: FinderFolders, _ choose: @escaping (String) -> Void) -> some View {
        ForEach(folders.remaining.filter { FileManager.default.fileExists(atPath: $0.path) }, id: \.path) { entry in
            Button { choose(entry.path) } label: { Label(ShelfAppActions.folderName(entry), systemImage: entry.symbol) }
        }
        Divider()
        Button("其他文件夹…") { if let path = model.pickFolder() { choose(path) } }
    }

    private static func name(_ choice: DockAppearanceChoice) -> String {
        switch choice { case .system: "跟随系统"; case .light: "浅色"; case .dark: "深色" }
    }

    private func slider(value: Double, range: ClosedRange<Double>, low: String, high: String = "大", label: String, change: @escaping (Double, Bool) -> Void) -> some View {
        SettingsSlider(value: value, range: range, low: low, high: high, label: label, change: change)
    }

    private func toggle(_ label: String, _ value: Bool, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle(label, isOn: Binding(get: { value }, set: { set($0) })).toggleStyle(.switch).labelsHidden()
    }

    private var displayPicker: some View {
        let mode = model.options.displayMode ?? .followPointer, uuid = model.options.displayUUID
        let selection = Binding<String>(get: { mode == .specific ? "uuid:" + (uuid ?? "") : mode.rawValue }, set: { value in
            if value.hasPrefix("uuid:") { model.actions.display(.specific, String(value.dropFirst(5))) }
            else if let mode = DockDisplayMode(rawValue: value) { model.actions.display(mode, nil) }
        })
        return Picker("显示器", selection: selection) {
            Text("主显示器").tag(DockDisplayMode.primary.rawValue)
            Text("所有显示器").tag(DockDisplayMode.all.rawValue)
            Text("跟随指针").tag(DockDisplayMode.followPointer.rawValue)
            Divider()
            ForEach(model.displays, id: \.uuid) { Text($0.name).tag("uuid:" + $0.uuid) }
            if mode == .specific, !model.displays.contains(where: { $0.uuid == uuid }) { Text("所选显示器未连接").tag("uuid:" + (uuid ?? "")) }
        }.labelsHidden().fixedSize()
    }
}

/// 拖动时用自己记的值，不等保存后的回传，滑块不会跳。
private struct SettingsSlider: View {
    let value: Double
    let range: ClosedRange<Double>
    let low: String
    let high: String
    let label: String
    let change: (Double, Bool) -> Void
    @State private var dragged: Double?

    var body: some View {
        HStack(spacing: 8) {
            Text(low).font(SettingsStyle.note).foregroundStyle(.secondary)
            Slider(value: Binding(get: { min(max(dragged ?? value, range.lowerBound), range.upperBound) },
                                  set: { dragged = $0; change($0.rounded(), false) }), in: range) { editing in
                guard !editing, let last = dragged else { return }
                change(last.rounded(), true); dragged = nil
            }
            .labelsHidden().accessibilityLabel(label)
            Text(high).font(SettingsStyle.note).foregroundStyle(.secondary)
        }.frame(width: 320)
    }
}

// MARK: - 分组

private struct GroupSettingsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        if model.configuration.groups.isEmpty {
            SettingsBox { SettingsRow(title: "还没有分组", note: "点加号新建，或在 Dock 上把一个 App 拖到另一个上面") { EmptyView() } }
        } else {
            SettingsBox {
                ForEach(orderedGroups) { group in GroupSettingsRow(model: model, group: group, isOpen: model.openGroupID == group.id) }
            }
        }
        RoundSymbolButton(symbol: "plus", label: "新建分组", size: 28) { model.pickApps(for: nil) }
    }

    /// 与 Dock 上从左到右的顺序一致。
    private var orderedGroups: [AppGroup] {
        model.configuration.items.compactMap { item in
            guard case .group(let id) = item else { return nil }
            return model.configuration.groups.first { $0.id == id }
        }
    }
}

private struct GroupSettingsRow: View {
    @ObservedObject var model: SettingsModel
    let group: AppGroup
    let isOpen: Bool
    @State private var name = ""
    @State private var dropTarget = false
    @FocusState private var naming: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: ShelfAppActions.groupIcon(group)).resizable().interpolation(.high).frame(width: 36, height: 36)
                if isOpen {
                    TextField("名称", text: $name).textFieldStyle(.plain).font(SettingsStyle.body).focused($naming)
                        .padding(.horizontal, 8).frame(width: 180, height: 26)
                        .background(SettingsStyle.fill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .padding(.leading, -8)
                        .onSubmit { naming = false }
                        .onChange(of: naming) { _, focused in if !focused { commitName() } }
                } else { Text(group.name).font(SettingsStyle.body) }
                Spacer()
                if isOpen { CapsuleTextButton(title: "解散") { model.dissolve(group) } }
                else { Text("\(group.apps.count) 个").font(SettingsStyle.note).foregroundStyle(.secondary) }
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
            }
            .padding(.horizontal, SettingsStyle.inset).frame(height: 44)
            .contentShape(Rectangle())
            .onTapGesture { toggle() }
            .accessibilityElement(children: .contain).accessibilityLabel(group.name).accessibilityAction { toggle() }
            if isOpen {
                GroupAppGrid(apps: group.apps,
                             reorder: { apps in model.update(group.id) { $0.apps = apps } },
                             remove: { app in model.update(group.id) { $0.apps.removeAll { $0.path == app.path } } },
                             add: { model.pickApps(for: group.id) })
                    .padding(.horizontal, 8).padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
        .background(dropTarget ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dropTarget) { providers in acceptApplicationURLs(providers) { model.add($0, to: group.id) } }
        .onAppear { name = group.name }
        .onChange(of: group.name) { _, next in name = next }
        .onDisappear { commitName() }
    }

    private func toggle() {
        commitName(); naming = false
        withAnimation(.snappy(duration: 0.28)) { model.openGroupID = isOpen ? nil : group.id }
    }

    private func commitName() {
        guard isOpen, name != group.name else { return }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { name = group.name } else { model.rename(group.id, to: name) }
    }
}

/// 组内 App 的格子：拖动排序，停在图标上出现减号，最后一格是添加。
struct GroupAppGrid: View {
    let apps: [AppReference]
    let reorder: ([AppReference]) -> Void
    let remove: (AppReference) -> Void
    let add: () -> Void
    static let columns = 7
    static let cell = CGSize(width: 73, height: 72)
    @State private var order: [AppReference] = []
    @State private var dragging: (path: String, location: CGPoint, grab: CGSize)?

    static func center(_ index: Int) -> CGPoint {
        CGPoint(x: (CGFloat(index % columns) + 0.5) * cell.width, y: (CGFloat(index / columns) + 0.5) * cell.height)
    }
    static func index(at point: CGPoint, count: Int) -> Int {
        let column = min(columns - 1, max(0, Int(point.x / cell.width))), row = max(0, Int(point.y / cell.height))
        return min(max(0, count - 1), row * columns + column)
    }

    var body: some View {
        let shown = dragging == nil ? apps : order
        let rows = shown.count / Self.columns + 1
        ZStack(alignment: .topLeading) {
            ForEach(shown, id: \.path) { app in
                let isDragged = dragging?.path == app.path
                let slot = Self.center(shown.firstIndex(of: app) ?? 0)
                GroupAppCell(app: app, lifted: isDragged) { remove(app) }
                    .frame(width: Self.cell.width, height: Self.cell.height)
                    .gesture(drag(app))
                    .position(isDragged ? CGPoint(x: dragging!.location.x - dragging!.grab.width, y: dragging!.location.y - dragging!.grab.height) : slot)
                    .zIndex(isDragged ? 1 : 0)
            }
            Button(action: add) {
                VStack(spacing: 5) {
                    Image(systemName: "plus").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                        .frame(width: 37, height: 37)
                        .background(SettingsStyle.fill, in: RoundedRectangle(cornerRadius: 8.4, style: .continuous))
                        .frame(width: 46, height: 46)
                    Text("添加").font(SettingsStyle.note)
                }.frame(width: Self.cell.width, height: Self.cell.height).contentShape(Rectangle())
            }.buttonStyle(.plain).position(Self.center(shown.count))
        }
        .coordinateSpace(name: "grid")
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .frame(height: CGFloat(rows) * Self.cell.height)
    }

    private func drag(_ app: AppReference) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("grid"))
            .onChanged { value in
                if dragging == nil {
                    order = apps
                    let start = Self.center(apps.firstIndex(of: app) ?? 0)
                    dragging = (app.path, value.location, CGSize(width: value.startLocation.x - start.x, height: value.startLocation.y - start.y))
                }
                dragging?.location = value.location
                let target = Self.index(at: value.location, count: order.count)
                if let from = order.firstIndex(of: app), from != target {
                    withAnimation(.snappy(duration: 0.24)) { order.insert(order.remove(at: from), at: target) }
                }
            }
            .onEnded { _ in
                let result = order
                if result != apps { reorder(result) }
                withAnimation(.snappy(duration: 0.24)) { dragging = nil }
            }
    }
}

private struct GroupAppCell: View {
    let app: AppReference
    let lifted: Bool
    let remove: () -> Void
    @State private var hovered = false

    var body: some View {
        let exists = FileManager.default.fileExists(atPath: app.path), name = ShelfAppActions.displayName(app)
        VStack(spacing: 5) {
            Image(nsImage: ShelfAppActions.icon(app)).resizable().interpolation(.high).frame(width: 46, height: 46).opacity(exists ? 1 : 0.35)
                .overlay(alignment: .topLeading) {
                    if hovered, !lifted {
                        RemoveBadge(label: "把\(name)移出分组", action: remove).offset(x: -3, y: -3)
                    }
                }
            Text(name).font(SettingsStyle.note).lineLimit(1).truncationMode(.tail).frame(maxWidth: 68)
        }
        .scaleEffect(lifted ? 1.08 : 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
        .onHover { hovered = $0 }
        .help(exists ? name : "“\(name)”已移动或不存在")
    }
}

// MARK: - 通用

private struct GeneralSettingsPage: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var updates = UpdateChecker.shared

    var body: some View {
        SettingsBox {
            SettingsRow(title: "登录时打开") {
                Toggle("登录时打开", isOn: Binding(get: { model.opensAtLogin }, set: { _ in model.actions.toggleLogin(); model.opensAtLogin = LoginItemService.isEnabled }))
                    .toggleStyle(.switch).labelsHidden()
            }
        }
        VStack(alignment: .leading, spacing: 7) {
            Text("权限").font(SettingsStyle.note).foregroundStyle(.secondary).padding(.leading, SettingsStyle.inset)
            SettingsBox {
                ForEach(model.access) { access in
                    // 用来做什么只在还没允许时写，帮着决定给不给。
                    SettingsRow(title: access.kind.rawValue, note: access.granted ? nil : access.note) {
                        if access.granted { Text("已允许").font(.system(size: 12)).foregroundStyle(.secondary) }
                        else { CapsuleTextButton(title: "去允许") { model.allow(access.kind) } }
                    }
                }
            }
        }
        SettingsBox {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Text("DockApex").font(SettingsStyle.body)
                    Text(updates.current).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                switch updates.state {
                case .current where updates.available == nil: Text("已是最新").font(.system(size: 12)).foregroundStyle(.secondary)
                case .failed where updates.available == nil: Text("没连上，稍后再试").font(.system(size: 12)).foregroundStyle(.secondary)
                default: EmptyView()
                }
                if updates.state == .checking { ProgressView().controlSize(.small) }
                else if let release = updates.available { CapsuleTextButton(title: "下载 \(release.version)") { updates.openPage() } }
                else { CapsuleTextButton(title: "检查更新") { updates.check(manual: true) } }
            }.padding(.horizontal, SettingsStyle.inset).frame(height: 40)
        }
        // 留白处居中：GitHub 标志和主页，与 ProNotch 同样的尺寸和间距。
        VStack(spacing: 14) {
            if let mark = AboutPanel.gitHubMark {
                Image(nsImage: mark).resizable().interpolation(.high).frame(width: 56, height: 56).foregroundStyle(SettingsStyle.navOff).accessibilityHidden(true)
            }
            CapsuleTextButton(title: "项目主页") { AboutPanel.openHomepage() }
        }.frame(maxWidth: .infinity).padding(.top, 36)
        // 在系统设置里开了权限，这里跟着变，不用重开窗口。
        .task { while !Task.isCancelled { model.refreshAccess(); try? await Task.sleep(for: .seconds(2)) } }
    }
}
