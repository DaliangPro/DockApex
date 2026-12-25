import SwiftUI

/// 设置窗口的侧栏：图标、选中、悬停和切页动效都与 ProNotch 的设置窗同一套参数（1.42.0，用户指定），改一边时另一边要跟着改。
/// 选中块是同一个，在各项之间滑过去；悬停的项先垫一层淡一半的底。↑↓ 切页，⌘1～4 直接到。
struct SettingsSidebar: View {
    static let width: CGFloat = 184
    @ObservedObject var model: SettingsModel
    @State private var hovered: SettingsWindowController.Page?
    @FocusState private var focused: Bool
    @Namespace private var highlight

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(SettingsWindowController.Page.allCases.enumerated()), id: \.element) { index, page in item(page, number: index + 1) }
            Spacer()
        }
        .padding(.top, 40).padding(.horizontal, 14)
        .frame(width: Self.width)
        // 开窗时方向键就归侧栏；点了页面里的输入框，方向键归输入框。
        .focusable().focusEffectDisabled().focused($focused)
        .onKeyPress(.upArrow) { step(-1); return .handled }
        .onKeyPress(.downArrow) { step(1); return .handled }
        .onAppear { focused = true }
    }

    private func item(_ page: SettingsWindowController.Page, number: Int) -> some View {
        let on = model.page == page
        return Button { model.open(page); focused = true } label: {
            HStack(spacing: 8) {
                SettingsPageGlyph(page: page)
                Text(page.title).font(SettingsStyle.body).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(on ? SettingsStyle.navOn : SettingsStyle.navOff)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background {
                let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                if on { shape.fill(SettingsStyle.navSelected).matchedGeometryEffect(id: "selected", in: highlight) }
                else if hovered == page { shape.fill(SettingsStyle.navHover) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.12)) { if inside { hovered = page } else if hovered == page { hovered = nil } }
        }
        .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// 到头不循环。
    private func step(_ delta: Int) {
        let all = SettingsWindowController.Page.allCases
        guard let index = all.firstIndex(of: model.page), all.indices.contains(index + delta) else { return }
        model.open(all[index + delta])
    }
}

/// 侧栏图标：照系统设置，彩色连续圆角方块里一个白色实心图形，颜色取系统设置里同类功能的。
struct SettingsPageGlyph: View {
    let page: SettingsWindowController.Page
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        glyph.foregroundStyle(.white).frame(width: 20, height: 20)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)))
    }

    @ViewBuilder private var glyph: some View {
        switch page {
        // 系统符号里带程序坞的屏幕只有线框的，自绘实心的：屏幕底部抠出一条。
        case .dock: DockScreen().fill(style: FillStyle(eoFill: true)).frame(width: 14, height: 11)
        case .groups: Image(systemName: "folder.fill").font(.system(size: 11))
        case .widgets: Image(systemName: "square.grid.2x2.fill").font(.system(size: 12))
        case .general: Image(systemName: "switch.2").font(.system(size: 12))
        }
    }

    private var colors: [Color] {
        func pair(_ top: UInt32, _ bottom: UInt32) -> [Color] {
            [top, bottom].map { Color(.sRGB, red: Double($0 >> 16 & 255) / 255, green: Double($0 >> 8 & 255) / 255, blue: Double($0 & 255) / 255) }
        }
        return switch page {
        // 桌面与程序坞：黑。深色窗底本身接近黑，提亮一档才看得出方块。
        case .dock: scheme == .dark ? pair(0x545456, 0x3A3A3C) : pair(0x1C1C1E, 0x000000)
        case .groups, .widgets: pair(0x2D95FF, 0x0A7CF5) // 文件夹；与 ProNotch 的“组件”相同：蓝
        case .general: pair(0x98989E, 0x86868B) // 通用：灰
        }
    }
}

private struct DockScreen: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRoundedRect(in: rect, cornerSize: CGSize(width: 2.2, height: 2.2), style: .continuous)
        path.addRoundedRect(in: CGRect(x: rect.midX - rect.width * 0.32, y: rect.maxY - 4, width: rect.width * 0.64, height: 2), cornerSize: CGSize(width: 0.8, height: 0.8), style: .continuous)
        return path
    }
}
