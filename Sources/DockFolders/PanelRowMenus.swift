import AppKit

/// 小组件面板的内容里有能撑开右键菜单的行（收纳栏左键面板）：外壳按它长高、每帧推进，它自己摆行、放菜单视图。
@MainActor
protocol PanelRowMenuContent: NSView {
    var menus: PanelRowMenus { get }
    /// 应用栏上方放得下多高的面板；没长在玻璃上时为 nil，用系统菜单。
    var menuRoom: (() -> CGFloat?)? { get set }
    /// 撑开、合拢或换了一行，外壳要重新定高。
    var onMenusChange: (() -> Void)? { get set }
    /// 内容的高度跟着推进了一帧，重新摆行。
    func placeMenus()
    @discardableResult func closeRowMenu() -> Bool
    func handleMenuKey(_ event: NSEvent) -> Bool
}

/// 面板里某一行的右键菜单（分组、文件夹、废纸篓、收纳栏共用）：菜单从被点那一行的上方撑开，上面几行整体往上让，
/// 被点的那一行和下面的都不动，其余各项变淡。取消或选完就合拢。
/// 玻璃由应用栏画；这里和玻璃用同一组弹簧、同一帧时长推进，撑开的高度与玻璃长高的始终一样多。各面板自己摆行、自己放菜单视图。
@MainActor
final class PanelRowMenus {
    /// 菜单上下的留白：下面紧挨着被点的那一行。
    private static let top: CGFloat = 4, bottom: CGFloat = 8
    /// 别的行淡到多少。
    private static let dimmed: CGFloat = 0.32

    @MainActor
    final class Opening {
        let key: String
        let grown: DockGrownMenu
        fileprivate(set) var isOpen = true
        fileprivate var spring = DockGrownMenu.Spring(value: 0, target: 0)
        fileprivate var target: CGFloat { grown.size.height + PanelRowMenus.top + PanelRowMenus.bottom }
        /// 此刻撑开了多高。
        var gap: CGFloat { max(0, spring.value) }
        fileprivate var fraction: CGFloat { target > 0 ? min(1, gap / target) : 0 }

        fileprivate init(key: String, menu: NSMenu, width: CGFloat) {
            self.key = key
            grown = DockGrownMenu(id: key, menu: menu, width: width)
        }

        /// rect 是空当在父视图里的位置，已撑到 gap 那么高。
        func place(in rect: CGRect) { grown.place(inGap: rect, foot: PanelRowMenus.bottom, alpha: min(1, max(0, fraction * 1.4 - 0.4))) }
    }

    private(set) var openings: [Opening] = []
    /// 不算菜单时面板该有的高度；菜单开着时改了（少了一行）也滑过去。
    private var base = DockGrownMenu.Spring(value: 0, target: 0)
    private var total: CGFloat = 0
    /// 屏幕上放不下时面板只能长高一部分：面板长高多少比撑开多少。
    private var ratio: CGFloat = 1
    private var pressPoint = CGPoint.zero
    private var pressMoved = false
    /// 整个面板正在收起：内容停在此刻的样子，跟着玻璃收走。
    private(set) var isFrozen = false

    var isEmpty: Bool { openings.isEmpty }
    var active: Opening? { openings.last.flatMap { $0.isOpen && !isFrozen ? $0 : nil } }
    /// 撑开的总高度，此刻的和停稳后的。
    var gap: CGFloat { openings.reduce(0) { $0 + $1.gap } }
    private var growth: CGFloat { openings.reduce(0) { $0 + $1.spring.target } }
    /// 面板内容此刻的高度，与玻璃上沿齐平。
    var height: CGFloat { base.value + gap * ratio }
    var baseHeight: CGFloat { base.value }

    /// 面板该有多高：不算菜单时的高度加上要撑开的，不超过 limit。每次重新排布面板时调用。
    func panelHeight(base next: CGFloat, limit: CGFloat) -> CGFloat {
        if isEmpty { base.jump(to: next); total = next; ratio = 1; return next }
        let height = max(next, min(limit, next + growth))
        if growth > 0 { ratio = (height - next) / growth }
        base.target = next
        // 与玻璃相同：长高时略微过冲，变矮时不回弹。
        if height != total { base.stiffness = height > total ? 462 : 700; base.damping = height > total ? 34 : 53 }
        total = height
        for opening in openings { opening.spring.stiffness = base.stiffness; opening.spring.damping = base.damping }
        return height
    }

    /// 撑开一行的菜单；已有开着的就合拢它，两边同时滑。
    func open(key: String, menu: NSMenu, width: CGFloat) -> Opening {
        close()
        let opening = Opening(key: key, menu: menu, width: width)
        opening.spring.target = opening.target
        openings.append(opening)
        pressPoint = NSEvent.mouseLocation; pressMoved = false
        return opening
    }

    /// 菜单项变了（窗口列表补全、按住 Option）。返回高度是否变了。
    func reload(option: Bool = NSEvent.modifierFlags.contains(.option)) -> Bool {
        guard let active else { return false }
        active.grown.reload(option: option)
        guard active.spring.target != active.target else { return false }
        active.spring.target = active.target
        return true
    }

    @discardableResult
    func close() -> Bool {
        guard let active else { return false }
        active.isOpen = false; active.spring.target = 0
        return true
    }
    func freeze() { if !isEmpty { isFrozen = true } }
    /// 这一行没了，它上方的空当也跟着没了。
    func drop(_ opening: Opening) {
        opening.grown.clip.removeFromSuperview()
        openings.removeAll { $0 === opening }
    }
    func removeAll() {
        for opening in openings { opening.grown.clip.removeFromSuperview() }
        openings = []; isFrozen = false
    }

    /// 推进一帧，返回是否还在变化。全部合拢后 isEmpty 为 true，面板改回平常的排布。
    func step(_ delta: TimeInterval, reduceMotion: Bool) -> Bool {
        guard !isEmpty, !isFrozen else { return false }
        func advance(_ spring: inout DockGrownMenu.Spring) { if reduceMotion { spring.jump(to: spring.target) } else { spring.step(delta) } }
        advance(&base)
        for opening in openings { advance(&opening.spring) }
        let moving = !base.settled || openings.contains { !$0.spring.settled }
        for opening in openings where !opening.isOpen && opening.spring.settled && (opening !== openings.last || !moving) { drop(opening) }
        return moving
    }

    /// 某一行此刻的不透明度：开着菜单的那行不变，其余变淡。
    func alpha(of key: String) -> CGFloat {
        let own = openings.filter { $0.key == key }.map(\.fraction).max() ?? 0
        let dim = min(1, openings.reduce(0) { $0 + $1.fraction })
        return 1 - (1 - Self.dimmed) * dim * (1 - own)
    }

    /// 列表滚动的位置（离内容底边多远）：平时不变，下面的行就不动；菜单上端露不全时往上挪到露全。
    /// menuTop 是菜单上端离内容底边多远。
    func scrollOffset(resting: CGFloat, menuTop: CGFloat, viewport: CGFloat, document: CGFloat) -> CGFloat {
        let missing = max(0, menuTop - viewport - resting) * (openings.last?.fraction ?? 0)
        return min(max(0, document - viewport), max(0, resting + missing))
    }

    // MARK: 按住右键拖选

    /// 右键按住拖到项上松开即选中；没拖动过就松开，只是普通的右键点击。返回是否由撑开的菜单处理。
    func trackPress(at point: CGPoint) -> Bool {
        guard let active else { return false }
        if hypot(point.x - pressPoint.x, point.y - pressPoint.y) > 5 { pressMoved = true }
        if pressMoved { active.grown.highlight(atScreenPoint: point) }
        return true
    }
    func releasePress(at point: CGPoint) -> Bool {
        guard let active else { return false }
        if pressMoved { pressMoved = false; active.grown.release(atScreenPoint: point) }
        return true
    }
}
