import AppKit

/// 从应用栏玻璃里长出来的右键菜单（底部应用栏用）。菜单项仍由 NSMenu 构建（标题、分隔线、勾选、小图、可用状态、
/// 按住 Option 的替代项与动作），这里只负责内容的排布与点选；玻璃的形状由 DockGlassBackdropView 画，两者每帧一起推进。
/// 不建新窗口、不用系统菜单窗口，也就没有系统菜单每次弹出多占的约 280 MB 图形内存。
@MainActor
final class DockGrownMenu {
    /// 四周留白 8、行高 24：高亮做成半圆头，与玻璃圆角 20 同心（20 − 8 = 12）。
    static let padding: CGFloat = 8
    static let rowHeight: CGFloat = 24
    static let separatorHeight: CGFloat = 11
    private static let textX: CGFloat = 22
    private static let trailing: CGFloat = 16

    typealias Spring = DockSpring

    let id: String
    let menu: NSMenu
    /// 裁在玻璃轮廓里的容器，放在应用栏视图上；里面的内容位置固定，玻璃长到哪里露到哪里。
    let clip = NSView()
    private let list: DockGrownMenuList
    private(set) var size = CGSize.zero
    var onActivate: ((NSMenuItem) -> Void)?

    /// 固定宽度：面板里某一行的菜单与面板同宽。nil 时按内容定。
    private let fixedWidth: CGFloat?
    /// 子项在同一块玻璃里往旁边展开：平时向右，右边屏幕放不下时向左。第一项与上级齐平，玻璃的上沿也到这一行为止。同一时间只开一个。
    private struct Side { let parent: NSMenuItem; let items: [NSMenuItem]; let width: CGFloat; let textX: CGFloat; let shownAt: TimeInterval; var isOpen = true }
    private var side: Side?
    /// 子项那一列此刻要占多宽；0 为没有展开。
    var sideWidth: CGFloat { side.flatMap { $0.isOpen ? $0.width : nil } ?? 0 }
    private(set) var opensLeft = false
    /// 玻璃要与应用栏端头对齐时，子项那一列跟着加宽。
    private var sideExtra: CGFloat = 0
    /// 指针停一小会儿才展开或换掉，斜着移向子项时经过别的项不会收走。
    private var dwell = 0
    /// 展开或收起了子项，尺寸变了。
    var onResize: (() -> Void)?
    var onHighlight: ((Bool) -> Void)? { didSet { list.onHighlight = onHighlight } }

    /// 伸出应用栏端头时放进留白的按钮。
    var endButtons: [GlassOptionButton] { (menu as? ShelfApplicationMenu)?.endButtons ?? [] }
    /// 留白要放得下按钮，菜单至少这么宽；不随窗口名字长短变，按钮也就不挪位置。
    var minimumWidth: CGFloat = 0 { didSet { if oldValue != minimumWidth { reload() } } }

    init(id: String, menu: NSMenu, width: CGFloat? = nil) {
        self.id = id; self.menu = menu; fixedWidth = width
        list = DockGrownMenuList()
        clip.wantsLayer = true; clip.layer?.masksToBounds = true; clip.layer?.cornerCurve = .continuous
        clip.setAccessibilityElement(false)
        clip.addSubview(list)
        list.setAccessibilityElement(true); list.setAccessibilityRole(.menu); list.setAccessibilityLabel(menu.title)
        list.onPick = { [weak self] row in self?.pick(row) }
        reload()
    }

    private static func height(of items: [NSMenuItem]) -> CGFloat {
        items.reduce(0) { $0 + ($1.isSeparatorItem ? separatorHeight : rowHeight) }
    }
    /// 展开最长的子项时有多高、最宽的子项时有多宽。
    var fullSize: CGSize {
        let sides = menu.items.compactMap(\.submenu).map { Self.column($0.items, font: .menuFont(ofSize: 0)).width }
        return CGSize(width: size.width + (sides.max() ?? 0),
                      height: max(size.height, menu.items.compactMap(\.submenu).map { Self.height(of: $0.items) }.max() ?? 0))
    }
    /// 子项那一列的宽度；没有勾选和小图时文字靠左，不空出那一格。
    private static func column(_ items: [NSMenuItem], font: NSFont) -> (width: CGFloat, textX: CGFloat) {
        let x = items.contains { $0.state == .on || $0.image != nil } ? textX : 12
        let widest = items.map { ($0.title as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return (ceil(padding * 2 + x + widest + trailing), x)
    }

    /// 按当前菜单项与 Option 状态重排；尺寸变了由应用栏把玻璃滑到新尺寸。
    func reload(option: Bool = NSEvent.modifierFlags.contains(.option)) {
        let font = NSFont.menuFont(ofSize: 0)
        var items: [NSMenuItem] = []
        for item in menu.items where !item.isHidden {
            // 替代项只在按住 Option 时顶替前一项。
            if item.isAlternate { if option, !items.isEmpty { items[items.count - 1] = item } } else { items.append(item) }
        }
        while items.first?.isSeparatorItem == true { items.removeFirst() }
        while items.last?.isSeparatorItem == true { items.removeLast() }
        // 宽度连同替代项一起量，按 Option 时不跳宽。
        let widest = menu.items.filter { !$0.isSeparatorItem }.map { ($0.title as NSString).size(withAttributes: [.font: font]).width + ($0.hasSubmenu ? 20 : 0) }.max() ?? 0
        let width = fixedWidth ?? max(minimumWidth, min(340, max(150, ceil(Self.padding * 2 + Self.textX + widest + Self.trailing))))
        if let open = side, !items.contains(where: { $0 === open.parent }) { side = nil }
        size = CGSize(width: width, height: Self.height(of: items))
        // 子项排在前面：换掉某一项时按自下而上的位置找回选中的那行。
        list.install((side?.items ?? []).map { .init(item: $0, parent: side?.parent) } + items.map { .init(item: $0, parent: nil, isExpanded: side?.isOpen == true && side?.parent === $0) },
                     font: font, textX: { $0 == nil ? Self.textX : self.side?.textX ?? Self.textX }, trailing: Self.trailing)
        layoutRows()
    }

    private func layoutRows() {
        let extra = (side?.width ?? 0) + (side == nil ? 0 : sideExtra)
        list.layoutRows(width: size.width, side: extra, left: opensLeft)
        fullColumnHeight = max(size.height, side?.isOpen == true ? list.sideTop : 0)
    }
    /// 子项那一段的上沿离菜单最后一行底边多高，连上留白；没有展开时为 nil。
    var sideHeight: CGFloat? { side?.isOpen == true ? list.sideTop + Self.padding : nil }
    /// 子项那一段此刻多高（本视图所在的裁切区里，从底边算）：超出的地方没有玻璃。
    private var sideReach: CGFloat?
    /// 连同子项一共要多高。
    private(set) var fullColumnHeight: CGFloat = 0

    /// 应用栏定好子项往哪边、加宽多少后调用。
    func placeSide(left: Bool, extra: CGFloat) {
        guard side?.isOpen == true, opensLeft != left || sideExtra != extra else { return }
        opensLeft = left; sideExtra = extra
        layoutRows()
    }

    private func openSide(_ parent: NSMenuItem, keyboard: Bool = false) {
        dwell += 1
        if side?.parent !== parent || side?.isOpen != true {
            let items = (parent.submenu?.items ?? []).filter { !$0.isHidden }
            let column = Self.column(items, font: .menuFont(ofSize: 0))
            side = Side(parent: parent, items: items, width: column.width, textX: column.textX, shownAt: ProcessInfo.processInfo.systemUptime)
            reload()
            onResize?()
        }
        if keyboard { list.highlighted = list.rows.first { $0.parent === parent && $0.isUsable } }
    }

    private func closeSide() {
        dwell += 1
        guard side?.isOpen == true else { return }
        side?.isOpen = false
        reload()
        onResize?()
    }

    /// 指针到了某一项上：有子项的停 0.1 秒展开；离开上级到别的项上停 0.2 秒收起，进了子项那一列就不收。
    private func pointed(at row: DockGrownMenuRow?) {
        dwell += 1
        guard let row, row.parent == nil else { return }
        let opens = row.item.hasSubmenu, open = side?.isOpen == true ? side?.parent : nil
        guard opens ? open !== row.item : open != nil else { return }
        let token = dwell
        DispatchQueue.main.asyncAfter(deadline: .now() + (open == nil ? 0.1 : 0.2)) { [weak self, weak row] in
            MainActor.assumeIsolated {
                guard let self, let row, self.dwell == token, self.list.window != nil, self.list.highlighted === row else { return }
                if opens { self.openSide(row.item) } else { self.closeSide() }
            }
        }
    }

    /// 每帧调用：column 是玻璃长出的部分（应用栏视图坐标，底边在应用栏上沿），target 是停稳后的同一块；foot 是最后一行到应用栏上沿的距离。
    /// 返回内容是否还在变化。
    /// reveal 是内容显出多少；收起时内容贴着玻璃上沿一起往下收。
    func place(column: CGRect, target: CGRect, foot: CGFloat, sideReach: CGFloat?, closing: Bool, reveal: CGFloat, radius: CGFloat, reduceMotion: Bool) -> Bool {
        self.sideReach = sideReach
        // 对齐到整像素：长高时新露出的部分是分次画的，交界落在半个像素上会在字中间留一条淡线。
        let column = clip.superview?.backingAlignedRect(column, options: .alignAllEdgesNearest) ?? column
        if clip.frame != column { clip.frame = column }
        if clip.layer?.cornerRadius != radius { clip.layer?.cornerRadius = radius }
        // 左边的子项正在收回时，目标已不含那一列，菜单本身仍留在原处。
        let lead = opensLeft ? side.flatMap { $0.isOpen ? nil : $0.width + sideExtra } ?? 0 : 0
        let sink = closing && !reduceMotion ? min(0, column.height - target.height) : 0
        list.move(to: CGPoint(x: target.minX - column.minX - lead, y: foot + sink))
        let progress = target.height > 0 ? min(1, column.height / target.height) : 1
        // 子项随玻璃往旁边展开显出来；收起时先隐去，玻璃收回后撤掉。
        var unfolding = false
        if let open = side {
            let covered = min(1, max(0, (column.width - size.width) / max(1, open.width)))
            let shown = reduceMotion ? 1 : min(1, max(0, CGFloat((ProcessInfo.processInfo.systemUptime - open.shownAt) / 0.12)))
            for row in list.rows where row.parent != nil { row.reveal = open.isOpen ? shown * min(1, max(0, covered * 1.6 - 0.6)) : min(row.reveal, max(0, covered * 1.6 - 0.6)) }
            unfolding = shown < 1
            if !open.isOpen, covered < 0.38 || reduceMotion { side = nil; sideExtra = 0; opensLeft = false; reload(); return true }
        }
        for row in list.rows {
            // 玻璃上沿越过哪一行，哪一行就显出来；收回时整体很快隐去。
            let top = foot + sink + row.frame.maxY
            let edge = row.parent == nil ? column.height : min(column.height, sideReach.map { $0 + sink } ?? column.height)
            let reached = min(1, max(0, (edge + 20 * progress - top) / 24))
            let alpha = reduceMotion ? 1 : reached * reveal
            row.fade(to: alpha * row.reveal)
        }
        return unfolding
    }

    /// 面板里某一行上方撑开的空当：菜单贴着空当底边，撑到哪里露到哪里。rect 是空当在父视图里的位置。
    func place(inGap rect: CGRect, foot: CGFloat, alpha: CGFloat) {
        let rect = clip.superview?.backingAlignedRect(rect, options: .alignAllEdgesNearest) ?? rect
        if clip.frame != rect { clip.frame = rect }
        list.move(to: CGPoint(x: 0, y: foot))
        for row in list.rows { row.fade(to: 1) }
        if clip.alphaValue != alpha { clip.alphaValue = alpha }
    }

    func contains(_ point: CGPoint) -> Bool {
        guard clip.frame.contains(point) else { return false }
        // 子项那一段上面没有玻璃，点在那里算点外面。
        guard let sideReach, sideReach < clip.frame.height, let row = list.rows.last else { return true }
        let main = list.frame.minX + clip.frame.minX + row.frame.minX
        return point.x >= main && point.x <= main + size.width || point.y <= clip.frame.minY + sideReach
    }

    // MARK: 点选

    private func pick(_ row: DockGrownMenuRow) {
        guard row.selectable else { return }
        if row.item.hasSubmenu { openSide(row.item) } else { onActivate?(row.item) }
    }

    private func row(atScreenPoint point: CGPoint) -> DockGrownMenuRow? {
        guard let window = list.window else { return nil }
        let local = list.convert(window.convertPoint(fromScreen: point), from: nil)
        return list.rows.first { $0.selectable && $0.frame.contains(local) }
    }
    func highlight(atScreenPoint point: CGPoint) {
        let row = row(atScreenPoint: point)
        guard row !== list.highlighted else { return }
        list.highlighted = row
        pointed(at: row)
    }
    private var lastHover: CGPoint?
    /// 指针一动就按位置选中下面那一项；没动时不改，不抢键盘选中的项。
    func hover(atScreenPoint point: CGPoint) {
        guard lastHover != point else { return }
        lastHover = point
        highlight(atScreenPoint: point)
    }

    /// 按住拖到项上松开；没落在可用项上时菜单保持打开。
    func release(atScreenPoint point: CGPoint) { if let row = row(atScreenPoint: point) { pick(row) } }

    /// 选中的项执行动作；子项在自己的菜单里。
    static func perform(_ item: NSMenuItem) {
        guard let menu = item.menu else { return }
        let index = menu.index(of: item)
        if index >= 0 { menu.performActionForItem(at: index) }
    }

    /// 能连着勾的项：执行后菜单留着，只更新勾选。返回 false 表示这一项点了就该收起。
    func performKeepingOpen(_ item: NSMenuItem) -> Bool {
        guard (item as? ShelfMenuItem)?.update != nil else { return false }
        Self.perform(item)
        for case let item as ShelfMenuItem in menu.items { item.update?() }
        reload()
        return true
    }

    var hasHighlight: Bool { list.highlighted != nil }
    func highlightFirst() { list.highlighted = list.rows.first { $0.selectable && $0.parent == nil } }

    enum KeyResult { case handled, close, pass }
    /// 上下移动、右键展开子项、左键退回上级、回车与空格选中、Esc 关闭；带 Command 或 Control 的组合键先收起菜单，再照常交给当前 App。
    func handleKey(code: Int64, command: Bool) -> KeyResult {
        if command { return .pass }
        let column = list.highlighted?.parent, options = list.rows.filter { $0.isUsable && $0.parent === column }
        switch code {
        case 125, 126:
            guard !options.isEmpty else { return .handled }
            let current = list.highlighted.flatMap { row in options.firstIndex { $0 === row } }
            let next = code == 125 ? (current.map { min($0 + 1, options.count - 1) } ?? 0) : (current.map { max($0 - 1, 0) } ?? options.count - 1)
            list.highlighted = options[next]
        case 124: if let row = list.highlighted, row.item.hasSubmenu { openSide(row.item, keyboard: true) }
        case 123: if let column { list.highlighted = list.rows.first { $0.item === column }; closeSide() }
        case 36, 76, 49: if let row = list.highlighted { if row.item.hasSubmenu { openSide(row.item, keyboard: true) } else { pick(row) } }
        case 53: return .close
        default: break
        }
        return .handled
    }
}

@MainActor
private final class DockGrownMenuList: NSView {
    struct Entry { let item: NSMenuItem; let parent: NSMenuItem?; var isExpanded = false }
    /// 自上而下；子项排在最前面。
    private(set) var rows: [DockGrownMenuRow] = []
    var onPick: ((DockGrownMenuRow) -> Void)?
    var onHighlight: ((Bool) -> Void)?
    weak var highlighted: DockGrownMenuRow? {
        didSet {
            guard oldValue !== highlighted else { return }
            oldValue?.isHighlighted = false; highlighted?.isHighlighted = true
            onHighlight?(highlighted != nil)
        }
    }

    /// 同一项沿用原来的行视图：窗口列表补全或切换 Option 时，不变的行不闪。
    func install(_ entries: [Entry], font: NSFont, textX: (NSMenuItem?) -> CGFloat, trailing: CGFloat) {
        let old = Dictionary(rows.map { (ObjectIdentifier($0.item), $0) }, uniquingKeysWith: { first, _ in first })
        let place = highlighted.flatMap { row in rows.firstIndex { $0 === row }.map { rows.count - 1 - $0 } }
        let next = entries.map { entry in
            let row = old[ObjectIdentifier(entry.item)] ?? DockGrownMenuRow(item: entry.item, font: font, textX: textX(entry.parent), trailing: trailing)
            row.parent = entry.parent; row.isExpanded = entry.isExpanded
            row.needsDisplay = true
            return row
        }
        for row in rows where !next.contains(where: { $0 === row }) { row.removeFromSuperview() }
        for row in next where row.superview !== self { addSubview(row) }
        rows = next
        if let highlighted, !next.contains(where: { $0 === highlighted }) {
            // 选中的那行换成了别的项（按住 Option）：自下而上数，选中同一个位置。
            self.highlighted = place.flatMap { next.count - 1 - $0 >= 0 ? next[next.count - 1 - $0] : nil }.flatMap { $0.selectable ? $0 : nil }
        }
        setAccessibilityChildren((next.filter { $0.parent == nil } + next.filter { $0.parent != nil }).filter { !$0.item.isSeparatorItem })
    }

    /// 子项那一列的上沿。
    private(set) var sideTop: CGFloat = 0

    /// 自下而上排；side 是子项那一列的宽度，left 表示它在左边。
    func layoutRows(width: CGFloat, side: CGFloat, left: Bool) {
        func height(_ row: DockGrownMenuRow) -> CGFloat { row.item.isSeparatorItem ? DockGrownMenu.separatorHeight : DockGrownMenu.rowHeight }
        var y: CGFloat = 0
        for row in rows.reversed() where row.parent == nil {
            row.place(CGRect(x: left ? side : 0, y: y, width: width, height: height(row)))
            row.reveal = 1
            y += height(row)
        }
        let children = rows.filter { $0.parent != nil }
        sideTop = 0
        if let parent = rows.first(where: { $0.item === children.first?.parent }) {
            // 第一项与上级在同一条线上，往下排；下面放不下才往上挪。
            var bottom = max(0, parent.frame.maxY - children.reduce(0) { $0 + height($1) })
            for row in children.reversed() {
                row.place(CGRect(x: left ? 0 : width, y: bottom, width: side, height: height(row)))
                bottom += height(row)
            }
            sideTop = bottom
        }
        let size = CGSize(width: width + side, height: max(y, sideTop))
        if frame.size != size { setFrameSize(size) }
    }

    func move(to origin: CGPoint) { if frame.origin != origin { setFrameOrigin(origin) } }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    private func row(for event: NSEvent) -> DockGrownMenuRow? {
        let point = convert(event.locationInWindow, from: nil)
        return rows.first { $0.selectable && $0.frame.contains(point) }
    }
    override func mouseDown(with event: NSEvent) { highlighted = row(for: event) }
    override func mouseDragged(with event: NSEvent) { highlighted = row(for: event) }
    override func mouseUp(with event: NSEvent) { if let row = row(for: event) { onPick?(row) } }
    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
    override func rightMouseUp(with event: NSEvent) { mouseUp(with: event) }
}

@MainActor
private final class DockGrownMenuRow: NSView {
    let item: NSMenuItem
    private let font: NSFont
    private let textX: CGFloat
    private let trailing: CGFloat
    var isHighlighted = false { didSet { if oldValue != isHighlighted { needsDisplay = true } } }
    var isUsable: Bool { item.isEnabled && !item.isSeparatorItem }
    var selectable: Bool { isUsable && reveal > 0.5 }
    weak var parent: NSMenuItem?
    /// 子项正展开着：指针移到子项上后留一个淡底，看得出是谁的。
    var isExpanded = false
    /// 子项露出来多少。
    lazy var reveal: CGFloat = parent == nil ? 1 : 0

    func place(_ rect: CGRect) { if frame != rect { frame = rect } }
    func fade(to alpha: CGFloat) { if abs(alphaValue - alpha) > 0.004 || (alpha == 0 || alpha == 1) && alphaValue != alpha { alphaValue = alpha } }

    init(item: NSMenuItem, font: NSFont, textX: CGFloat, trailing: CGFloat) {
        self.item = item; self.font = font; self.textX = textX; self.trailing = trailing
        super.init(frame: .zero)
        wantsLayer = true
        alphaValue = 0
        setAccessibilityElement(!item.isSeparatorItem)
        setAccessibilityRole(.menuItem); setAccessibilityLabel(item.title); setAccessibilityEnabled(item.isEnabled)
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityPerformPress() -> Bool {
        guard selectable, let list = superview as? DockGrownMenuList else { return false }
        list.onPick?(self); return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let inset = DockGrownMenu.padding
        if item.isSeparatorItem {
            NSColor.labelColor.withAlphaComponent(0.14).setFill()
            CGRect(x: inset + 8, y: floor(bounds.midY), width: bounds.width - inset * 2 - 16, height: 1).fill()
            return
        }
        let selected = isHighlighted && item.isEnabled
        if selected || isExpanded {
            (selected ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.12)).setFill()
            let capsule = bounds.insetBy(dx: inset, dy: 0)
            NSBezierPath(roundedRect: capsule, xRadius: capsule.height / 2, yRadius: capsule.height / 2).fill()
        }
        let color: NSColor = !item.isEnabled ? .tertiaryLabelColor : (selected ? .white : .labelColor)
        // 玻璃是通透的，后面可能正好是文字：给字和图标垫一圈柔和的影，不垫底板。
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if !selected {
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let halo = NSShadow(); halo.shadowOffset = .zero; halo.shadowBlurRadius = 7
            halo.shadowColor = dark ? NSColor.black.withAlphaComponent(0.95) : NSColor.white.withAlphaComponent(0.95)
            halo.set()
        }
        let mark = item.image ?? (item.state == .on ? NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold)) : nil)
        if let mark {
            let size = mark.size
            let rect = backingAlignedRect(CGRect(x: inset + 12 - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height),
                                          options: .alignAllEdgesNearest)
            let tinted = NSImage(size: rect.size, flipped: false) { area in
                mark.draw(in: area); color.set(); area.fill(using: .sourceAtop); return true
            }
            tinted.draw(in: rect)
        }
        if item.hasSubmenu, let arrow = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold)) {
            let size = arrow.size
            let rect = backingAlignedRect(CGRect(x: bounds.maxX - inset - 14 - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height),
                                          options: .alignAllEdgesNearest)
            NSImage(size: rect.size, flipped: false) { area in arrow.draw(in: area); color.set(); area.fill(using: .sourceAtop); return true }.draw(in: rect)
        }
        let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingMiddle
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        let height = (item.title as NSString).size(withAttributes: attributes).height
        (item.title as NSString).draw(with: CGRect(x: inset + textX, y: bounds.midY - height / 2,
                                                 width: bounds.width - inset * 2 - textX - trailing + 8 - (item.hasSubmenu ? 12 : 0), height: height),
                                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }
}

/// 菜单开着时接收键盘：用事件监听取上下、回车、Esc 和 Option，不把应用栏变成键盘焦点窗口，
/// 当前 App 的输入光标和输入法都不受影响。只在菜单开着时存在。
@MainActor
final class DockMenuKeyTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    /// 返回 true 表示已处理，不再交给当前 App。
    private let onKey: (Int64, CGEventFlags) -> Bool
    private let onFlags: (CGEventFlags) -> Void

    init(onKey: @escaping (Int64, CGEventFlags) -> Bool, onFlags: @escaping (CGEventFlags) -> Void) {
        self.onKey = onKey; self.onFlags = onFlags
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue | 1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, info in
            guard let info else { return Unmanaged.passUnretained(event) }
            let tap = Unmanaged<DockMenuKeyTap>.fromOpaque(info).takeUnretainedValue()
            let code = event.getIntegerValueField(.keyboardEventKeycode), flags = event.flags
            let consumed = MainActor.assumeIsolated { tap.receive(type, code: code, flags: flags) }
            return consumed ? nil : Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                           callback: callback, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        self.port = port
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    private func receive(_ type: CGEventType, code: Int64, flags: CGEventFlags) -> Bool {
        switch type {
        case .keyDown: return onKey(code, flags)
        case .flagsChanged: onFlags(flags); return false
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        default: return false
        }
    }

    /// 没有辅助功能权限时建不起来，收不到按键。
    var isListening: Bool { port != nil }

    /// 必须在释放前调用：监听回调里拿的是未持有的指针。
    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port { CGEvent.tapEnable(tap: port, enable: false); CFMachPortInvalidate(port) }
        source = nil; port = nil
    }
}
