import AppKit
import CoreImage
import ImageIO
import SwiftUI

/// 示意 Dock 上的一个条目。
struct DockStageItem: Identifiable, Equatable {
    let id: String
    let name: String
    let image: NSImage
    let span: Int
    let isWidget: Bool
    /// 前面有分隔线。
    var startsSection = false
}

/// 一种大小在 Dock 上的样子。
struct WidgetSizePreview: Identifiable {
    let span: Int
    let image: NSImage
    var id: Int { span }
}

extension SettingsModel {
    /// 示意 Dock 的图标边长上限；东西多时整条等比缩小。
    static let stageBase: CGFloat = 46
    /// 各种大小的样子按 Dock 默认的图标大小画。
    static let previewBase: CGFloat = 37

    var modules: [ShelfModule] { (configuration.modules ?? []).filter { DockWidgetController.kind($0.kind) != nil } }
    var selectedModule: ShelfModule? { modules.first { $0.id == selectedWidgetID } }
    var selectedKind: DockWidgetKind { DockWidgetController.kind(selectedModule?.kind ?? selectedKindName ?? "") ?? DockWidgetController.kinds[0] }

    func refreshStage() {
        guard page == .widgets else { return }
        let ids = modules.map(\.id)
        // 选中的被移除了：还有同一种的就换过去，没有就留在这一种上，随时能再放回来。
        if selectedModule == nil {
            selectedWidgetID = selectedKindName == nil ? ids.first : modules.first { $0.kind == selectedKindName }?.id
        }
        selectedKindName = selectedKind.kind
        // 加了但此刻不在栏上的（磁盘没插）也要能选中、移除：放在分隔线右侧那组小组件的位置。
        var items = dockItems.filter { !$0.id.hasPrefix("system:window:") && (!$0.id.hasPrefix("module:") || ids.contains($0.id)) }
        for id in ids where !items.contains(where: { $0.id == id }) {
            let end = items.lastIndex { $0.id.hasPrefix("module:") && $0.section == .files }.map { $0 + 1 } ?? items.firstIndex { $0.section == .files } ?? items.count
            var item = DockDisplayItem(id: id, name: "", icon: NSImage(), isRunning: false, isGroup: false, section: .files)
            item.span = 1
            items.insert(item, at: end)
        }
        let keep = Self.stageIndices(isWidget: items.map { ids.contains($0.id) }, neighbors: modules.map(\.span).reduce(0, +) > 5 ? 2 : 4)
        var previous: Int?
        stage = keep.compactMap { index in
            let item = items[index], region = item.section == .applications ? 0 : item.section == .files ? 2 : 1
            defer { previous = region }
            let starts = previous != nil && previous != region
            guard ids.contains(item.id) else { return DockStageItem(id: item.id, name: item.name, image: item.icon, span: 1, isWidget: false, startsSection: starts) }
            guard let still = widgets.stillImage(for: item.id, base: Self.stageBase),
                  let module = modules.first(where: { $0.id == item.id }), let kind = DockWidgetController.kind(module.kind) else { return nil }
            return DockStageItem(id: item.id, name: kind.name, image: still.image, span: still.span, isWidget: true, startsSection: starts)
        }
        refreshSizes()
    }

    /// 只换选中时不重画整条示意 Dock。
    private func refreshSizes() {
        let kind = selectedKind, id = selectedModule?.id
        sizes = (configuration.position == .bottom ? kind.spans : [1]).map { span in
            WidgetSizePreview(span: span, image: widgets.preview(kind, id: id, span: span, base: Self.previewBase))
        }
    }

    /// 要显示的条目：小组件全要，再补上离它们最近的几个图标，顺序不变；一个小组件都没有时取最后几个。
    static func stageIndices(isWidget: [Bool], neighbors: Int) -> [Int] {
        let widgets = isWidget.indices.filter { isWidget[$0] }
        let others = isWidget.indices.filter { !isWidget[$0] }
        guard !widgets.isEmpty else { return Array(others.suffix(6)) }
        func distance(_ index: Int) -> Int { widgets.map { abs($0 - index) }.min() ?? 0 }
        return (widgets + others.sorted { (distance($0), $0) < (distance($1), $1) }.prefix(neighbors)).sorted()
    }

    /// 选中栏上的一个。
    func select(_ id: String) {
        selectedWidgetID = id
        selectedKindName = selectedKind.kind
        refreshSizes()
    }

    /// 选中一种：放着的选栏上那个（已经选中其中一个就不动），没放的只看样子。
    func select(_ kind: DockWidgetKind) {
        guard selectedModule?.kind != kind.kind else { return }
        selectedKindName = kind.kind
        selectedWidgetID = modules.first { $0.kind == kind.kind }?.id
        refreshSizes()
    }

    func addWidget(_ kind: DockWidgetKind, span: Int? = nil) {
        guard let id = actions.addWidget(kind, span) else { return }
        select(id)
    }

    func removeWidget(_ id: String) {
        if let module = modules.first(where: { $0.id == id }), selectedWidgetID == id { selectedKindName = module.kind }
        actions.removeWidget(id)
    }

    /// 放了几个时，去掉选中的那个；没选中就去掉最后一个。
    func removeWidget(_ kind: DockWidgetKind) {
        guard let module = selectedModule.flatMap({ $0.kind == kind.kind ? $0 : nil }) ?? modules.last(where: { $0.kind == kind.kind }) else { return }
        removeWidget(module.id)
    }

    /// 点了一种大小：放着的换成这个大小，没放的按这个大小放上去。
    func choose(span: Int) {
        // 左右两侧一律按 1 格显示，存下的大小不动。
        let isBottom = configuration.position == .bottom
        guard var module = selectedModule else { addWidget(selectedKind, span: isBottom ? span : nil); return }
        guard isBottom, module.span != span else { return }
        module.span = span
        actions.updateWidget(module, "小组件大小已更新。")
    }
}

/// 上面的示意 Dock 和选中的那一种固定不动，加减、换大小马上看得到；下面是全部种类，点卡片看各种大小，加号添加、减号移除。
struct WidgetSettingsPage: View {
    @ObservedObject var model: SettingsModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            DockStage(model: model)
            WidgetDetail(model: model)
        }.padding(.horizontal, SettingsStyle.edge)
        // 外观切换时系统先通知、稍后才更新 NSApp 的外观，晚一拍再画。
        .onChange(of: scheme) { DispatchQueue.main.async { model.refreshStage() } }
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                ForEach(DockWidgetController.kinds, id: \.kind) { WidgetKindCard(model: model, kind: $0) }
            }.padding(.horizontal, SettingsStyle.edge).padding(.bottom, SettingsStyle.edge)
        }
    }
}

/// 选中的那一种：正中是每种大小在 Dock 上的真实样子，左边是看什么。名称看下面选中的卡片，这里不再写。
private struct WidgetDetail: View {
    @ObservedObject var model: SettingsModel
    @Namespace private var space

    var body: some View {
        let kind = model.selectedKind, module = model.selectedModule, named = model.sizes.count > 1
        // 左右两块一样宽，中间才在正中；左边放不下的长名字截短。
        HStack(spacing: 8) {
            ZStack { if let module { WidgetContentMenu(model: model, module: module).lineLimit(1) } }.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                ForEach(model.sizes) { size in
                    let on = module != nil && (!named || size.span == shownSpan(kind, module))
                    Button { model.choose(span: size.span) } label: {
                        VStack(spacing: 7) {
                            Image(nsImage: size.image)
                            if named { Text(DockWidgetController.sizeName(size.span)).font(SettingsStyle.note).foregroundStyle(on ? .primary : .secondary) }
                        }
                        .padding(.horizontal, 10).padding(.top, 12).padding(.bottom, named ? 7 : 12).frame(minWidth: 62)
                        .background {
                            if on { RoundedRectangle(cornerRadius: 8, style: .continuous).fill(SettingsStyle.fill).matchedGeometryEffect(id: "size", in: space) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(kind.name + (named ? DockWidgetController.sizeName(size.span) : "")).accessibilityAddTraits(on ? .isSelected : [])
                }
            }.fixedSize()
            Color.clear.frame(minWidth: 0, maxWidth: .infinity, maxHeight: 0)
        }
        .padding(.horizontal, SettingsStyle.inset).frame(height: 96)
        .background(SettingsStyle.box, in: RoundedRectangle(cornerRadius: SettingsStyle.boxRadius, style: .continuous))
        .animation(.snappy(duration: 0.24), value: module?.span)
    }

    /// 存下的大小现在选不了时，与栏上一样用不超过它的最大一档。
    private func shownSpan(_ kind: DockWidgetKind, _ module: ShelfModule?) -> Int? {
        module.map { module in kind.spans.filter { $0 <= module.span }.max() ?? kind.spans[0] }
    }
}

/// 栏上看什么：选一个的是弹出菜单，能勾几个的点开是一列勾选框，连着勾不收起。没得选的不出现。
private struct WidgetContentMenu: View {
    @ObservedObject var model: SettingsModel
    let module: ShelfModule

    var body: some View {
        let widget = model.widgets.widget(for: module.id)
        if module.kind == ShelfModule.systemStatus {
            let shown = SystemStatusWidget.display(of: module)
            menu(shown == .cpu ? "CPU" : "内存") {
                pick("CPU", shown == .cpu) { show(.cpu) }
                pick("内存", shown == .memory) { show(.memory) }
            }
        } else if let usage = widget as? AIUsageWidget {
            let options = usage.options, chosen = usage.choice.services
            WidgetCheckList(title: usage.choiceTitle, checks: options.map { service in
                // 只剩这一家时去不掉。
                .init(title: service.name, isOn: chosen.contains(service), isEnabled: chosen.intersection(options) != [service],
                      choices: usage.windowOptions(service).map { option in .init(title: option.title, isOn: option.isOn) { usage.pick(option.id, of: service) } }) { usage.toggle(service) }
            }, last: .init(title: "只显示用得最多的", isOn: usage.choice.leadingOnly, isEnabled: usage.canLeadOnly) { usage.setLeadingOnly(!usage.choice.leadingOnly) })
        } else if let batteries = widget as? BatteryWidget, batteries.devices.count > 1 {
            let visible = batteries.visible
            WidgetCheckList(title: visible.count == batteries.devices.count ? "全部设备" : visible.count == 1 ? visible[0].name : "\(visible.count) 个设备",
                            checks: batteries.devices.map(\.name).map { name in
                .init(title: name, isOn: batteries.isOn(name), isEnabled: visible.map(\.name) != [name]) { batteries.toggle(name) }
            })
        } else if let days = widget as? DayWidget, days.upcoming.count > 1 {
            let pinned = days.upcoming.first { $0.id.uuidString == module.display }
            menu(pinned?.name ?? "最近的一个") {
                pick("最近的一个", pinned == nil) { days.pin(nil) }
                ForEach(days.upcoming) { day in pick(day.name, pinned?.id == day.id) { days.pin(day) } }
            }
        } else if let clock = widget as? ClockWidget { cities(clock.spots.map(\.name)) { clock.move(from: $0, to: 0) } }
        else if let weather = widget as? WeatherWidget { cities(weather.tabs.map(\.name)) { weather.move(from: $0, to: 0) } }
        else if let shortcuts = widget as? ShortcutsWidget { ShortcutChoiceMenu(shortcuts: shortcuts, span: module.span) { menu($0, content: $1) } }
    }

    private func show(_ mode: SystemStatusWidget.Display) { model.actions.updateWidget(SystemStatusWidget.module(module, showing: mode), "系统状态的显示内容已更新。") }

    /// 时钟和天气存下的城市，排第一的显示在栏上。
    @ViewBuilder private func cities(_ names: [String], show: @escaping (Int) -> Void) -> some View {
        if names.count > 1 {
            menu(names[0]) { ForEach(Array(names.enumerated()), id: \.offset) { index, name in pick(name, index == 0) { show(index) } } }
        }
    }

    private func pick(_ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Toggle(title, isOn: Binding(get: { on }, set: { _ in action() }))
    }

    private func menu(_ title: String, @ViewBuilder content: () -> some View) -> AnyView {
        AnyView(Menu(content: content) { WidgetChoiceLabel(title: title) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).frame(maxWidth: 170, alignment: .leading).fixedSize(horizontal: false, vertical: true))
    }
}

private struct WidgetChoiceLabel: View {
    let title: String
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 12)).truncationMode(.tail)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold))
        }
        .padding(.horizontal, 9).frame(height: 24)
        .background(SettingsStyle.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous)).contentShape(Rectangle())
    }
}

/// 能勾几个的：系统菜单勾一下就收起，所以点开的是弹出框，勾完点别处才收。
struct WidgetCheckList: View {
    struct Choice { var title: String, isOn: Bool, pick: () -> Void }
    /// choices 是这一项自己还能选看什么（AI 用量各家的额度），排在右边，没勾时选不了。
    struct Check { var title: String, isOn: Bool, isEnabled = true, choices: [Choice] = [], toggle: () -> Void }
    let title: String
    let checks: [Check]
    var last: Check?
    @State private var isOpen = false

    var body: some View {
        Button { isOpen.toggle() } label: { WidgetChoiceLabel(title: title) }
            .buttonStyle(.plain).frame(maxWidth: 170, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            // 对准按钮左端固定的一段：勾选时按钮文字变长变短，弹出框不能跟着左右挪。
            .popover(isPresented: $isOpen, attachmentAnchor: .rect(.rect(CGRect(x: 0, y: 0, width: 44, height: 24))), arrowEdge: .bottom) { list }
    }

    var list: some View {
        // 右边带选项的行高一些，各行跟着一样高，间距才匀。
        let tall = checks.contains { !$0.choices.isEmpty }
        return VStack(alignment: .leading, spacing: tall ? 4 : 9) {
            ForEach(checks, id: \.title) { row($0).frame(minHeight: tall ? 24 : nil) }
            if let last { row(last).padding(.top, 7) }
        }.padding(14)
    }
    private func row(_ check: Check) -> some View {
        HStack(spacing: 18) {
            Toggle(check.title, isOn: Binding(get: { check.isOn }, set: { _ in check.toggle() })).toggleStyle(.checkbox).font(SettingsStyle.body).disabled(!check.isEnabled)
            if !check.choices.isEmpty {
                Spacer(minLength: 0)
                Menu {
                    ForEach(check.choices, id: \.title) { choice in Toggle(choice.title, isOn: Binding(get: { choice.isOn }, set: { _ in choice.pick() })) }
                } label: { WidgetChoiceLabel(title: check.choices.first(where: \.isOn)?.title ?? "") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(!check.isOn)
                    // 宽度固定：换了选项，弹出框不能跟着变宽、左右挪。
                    .frame(width: 122, alignment: .trailing)
            }
        }
    }
}

/// 给每个按钮选快捷指令；图标和颜色仍在 Dock 上右键改。
private struct ShortcutChoiceMenu: View {
    let shortcuts: ShortcutsWidget
    let span: Int
    let menu: (String, () -> AnyView) -> AnyView
    @State private var names = ShortcutsWidget.names

    var body: some View {
        let chosen = (0..<span).compactMap(shortcuts.name(at:))
        menu(chosen.isEmpty ? "选择快捷指令" : chosen.joined(separator: "、")) {
            AnyView(Group {
                if names.isEmpty { Text("还没有快捷指令") }
                else if span == 1 { choices(0) }
                else { ForEach(0..<span, id: \.self) { slot in Menu("按钮 \(slot + 1)：\(shortcuts.name(at: slot) ?? "未设置")") { choices(slot) } } }
            })
        }.onAppear { ShortcutsWidget.reloadNames { names = ShortcutsWidget.names } }
    }

    @ViewBuilder private func choices(_ slot: Int) -> some View {
        let current = shortcuts.name(at: slot)
        if current != nil { Button("清除") { shortcuts.assign(nil, slot: slot) }; Divider() }
        ForEach(names, id: \.self) { name in
            Toggle(name, isOn: Binding(get: { name == current }, set: { _ in if name != current { shortcuts.assign(name, slot: slot) } }))
        }
    }
}

/// 示意 Dock：真实的条目和真实的玻璃，垫一张柔化过的系统壁纸；选中的那个垫一块浅色底，不把别的变淡。
/// 不读用户的壁纸：壁纸常在别的 App 的数据目录里，去读会弹出访问其他 App 数据的询问。
struct DockStage: View {
    @ObservedObject var model: SettingsModel
    /// 与真的 Dock 同一种深浅色，不跟设置窗口。
    private var scheme: ColorScheme { DockLook.isDark ? .dark : .light }
    @State private var hovered: String?
    @Namespace private var space
    private static let size = CGSize(width: SettingsWindowController.size.width - SettingsSidebar.width - SettingsStyle.edge * 2, height: 108)

    var body: some View {
        let base = fittingBase, unit = base / 37, gap = DockMotionMetrics(iconSize: base).gap
        ZStack {
            if let backdrop = model.backdrop { Image(nsImage: backdrop).resizable().transition(.opacity) } else { SettingsStyle.fill }
            if scheme == .dark { Color.black.opacity(0.52) }
            HStack(spacing: gap) {
                ForEach(model.stage) { item in
                    HStack(spacing: gap) {
                        if item.startsSection {
                            Rectangle().fill(Color.primary.opacity(0.22)).frame(width: 1, height: base * 0.78).padding(.horizontal, 4 * unit)
                        }
                        icon(item, base: base, gap: gap)
                    }.transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .padding(6.25 * unit)
            .background(StageGlass(radius: 13.4 * unit))
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.colorScheme, scheme)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .animation(.snappy(duration: 0.3), value: model.stage.map { "\($0.id)\($0.span)" })
        .animation(.snappy(duration: 0.24), value: model.selectedWidgetID)
        .animation(.easeOut(duration: 0.2), value: model.backdrop == nil)
    }

    @ViewBuilder private func icon(_ item: DockStageItem, base: CGFloat, gap: CGFloat) -> some View {
        let picture = Image(nsImage: item.image).resizable().interpolation(.high)
            .frame(width: DockMotionLayout.extent(span: item.span, base: base, gap: gap), height: base)
        if item.isWidget {
            let selected = model.selectedWidgetID == item.id
            // 底块只伸进图标之间的空隙一半，不碰到旁边的图标。
            let reach = 2.3 * base / 37
            Button { model.select(item.id) } label: { picture.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .background {
                    if selected {
                        RoundedRectangle(cornerRadius: 0.21 * base + reach, style: .continuous).fill(Color.white.opacity(scheme == .dark ? 0.3 : 0.62))
                            .matchedGeometryEffect(id: "selected", in: space).padding(-reach)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if hovered == item.id { RemoveBadge(label: "从 Dock 移除\(item.name)") { model.removeWidget(item.id) }.offset(x: -2, y: -2) }
                }
                .onHover { hovered = $0 ? item.id : hovered == item.id ? nil : hovered }
                .accessibilityLabel(item.name).accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityAction(named: "从 Dock 移除") { model.removeWidget(item.id) }
        } else { picture.accessibilityHidden(true) }
    }

    /// 放得下的最大图标边长。
    private var fittingBase: CGFloat {
        func width(_ base: CGFloat) -> CGFloat {
            let gap = DockMotionMetrics(iconSize: base).gap, unit = base / 37
            return model.stage.reduce(12.5 * unit - gap) { sum, item in
                sum + gap + DockMotionLayout.extent(span: item.span, base: base, gap: gap) + (item.startsSection ? 1 + 8 * unit + gap : 0)
            }
        }
        let limit = Self.size.width - 32, full = width(SettingsModel.stageBase)
        return full <= limit ? SettingsModel.stageBase : (SettingsModel.stageBase * limit / full).rounded(.down)
    }

    /// 与系统强调色相近的那一张，柔化到只剩颜色过渡：原图的硬边会横穿示意 Dock。
    static func loadBackdrop() async -> NSImage? {
        let hue = NSColor.controlAccentColor.usingColorSpace(.sRGB)?.hueComponent ?? 0.6, size = size
        let name = switch hue { case 0.05..<0.2: "Mac Yellow"; case 0.2..<0.7: "Mac Blue"; case 0.7..<0.86: "Mac Purple"; default: "Mac Pink" }
        let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: "/System/Library/Desktop Pictures/\(name).heic") as CFURL, nil),
                  let whole = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1700] as CFDictionary) else { return nil }
            // 只取中间偏下颜色最柔的一块，整张太艳，会盖过小组件。
            let width = CGFloat(whole.width) * 0.31
            guard let part = whole.cropping(to: CGRect(x: CGFloat(whole.width) * 0.365, y: CGFloat(whole.height) * 0.5625, width: width, height: width * size.height / size.width)) else { return nil }
            let picture = CIImage(cgImage: part)
            let soft = picture.clampedToExtent().applyingGaussianBlur(sigma: width * 0.087).applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.8])
            return CIContext().createCGImage(soft, from: picture.extent)
        }.value
        return image.map { NSImage(cgImage: $0, size: size) }
    }
}

private struct StageGlass: NSViewRepresentable {
    let radius: CGFloat
    func makeNSView(context: Context) -> NSView {
        if DockGlassBackdropView.isPreferred { return DockGlassBackdropView() }
        let effect = NSVisualEffectView(); effect.material = .popover; effect.blendingMode = .withinWindow; effect.state = .active
        effect.wantsLayer = true; effect.layer?.masksToBounds = true
        return effect
    }
    func updateNSView(_ view: NSView, context: Context) {
        view.appearance = NSAppearance(named: DockLook.isDark ? .darkAqua : .aqua)
        if let glass = view as? DockGlassBackdropView { glass.cornerRadius = radius } else { view.layer?.cornerRadius = radius }
    }
}

/// 一种小组件：样子和名称，用途在指针停住时说明。放着的有减号，还能再放的有加号；点卡片在上面看它的各种大小。
private struct WidgetKindCard: View {
    @ObservedObject var model: SettingsModel
    let kind: DockWidgetKind
    @Environment(\.colorScheme) private var scheme
    @State private var sample: NSImage?

    var body: some View {
        let selected = model.selectedKind.kind == kind.kind
        VStack(spacing: 0) {
            ZStack { if let sample { Image(nsImage: sample) } }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 4) {
                Text(kind.name).font(.system(size: 12)).lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                if model.modules.contains(where: { $0.kind == kind.kind }) {
                    RoundSymbolButton(symbol: "minus", label: "从 Dock 移除\(kind.name)", size: 18) { model.select(kind); model.removeWidget(kind) }
                }
                if DockWidgetController.canAdd(kind, to: model.modules) {
                    RoundSymbolButton(symbol: "plus", label: "添加\(kind.name)", size: 18) { model.addWidget(kind) }
                }
            }.frame(height: 19).padding(.leading, 9).padding(.trailing, 7).padding(.bottom, 6)
        }
        .frame(height: 70)
        .background(selected ? SettingsStyle.fill : SettingsStyle.box, in: RoundedRectangle(cornerRadius: SettingsStyle.boxRadius, style: .continuous))
        .animation(.easeOut(duration: 0.15), value: selected)
        .contentShape(Rectangle())
        .onTapGesture { model.select(kind) }
        .help(kind.purpose)
        .accessibilityElement(children: .contain).accessibilityLabel(kind.name).accessibilityHint(kind.purpose)
        .accessibilityAddTraits(selected ? .isSelected : []).accessibilityAction { model.select(kind) }
        .onAppear { draw() }
        // 外观切换时系统先通知、稍后才更新 NSApp 的外观，晚一拍再画。
        .onChange(of: scheme) { DispatchQueue.main.async { draw() } }
    }

    private func draw() { sample = DockWidgetController.sampleImage(kind, span: kind.defaultSpan, base: 32) }
}
