import AppKit

/// 从应用栏玻璃里长出来的面板（展开的分组、文件夹、小组件、窗口预览）。玻璃由应用栏自己画、自己推进，
/// 内容放在一个完全透明的窗口里，每帧按玻璃长到哪里露到哪里；不另垫玻璃，也没有第二层材质。
@MainActor
protocol DockGrownOccupant: AnyObject {
    /// 玻璃对准应用栏上的哪个图标。
    var growthID: String { get }
    var growthSize: CGSize { get }
    /// 悬停出来的（窗口预览）：应用栏仍跟着指针放大，位置在出现时定下；指针在面板上时放大保持不变。
    var growthFollowsHover: Bool { get }
    /// 伸出应用栏端头时放在留白里的按钮。
    var growthButtons: [GlassOptionButton] { get }
    /// 每帧调用，都是屏幕坐标：content 是内容停稳后的位置，column 是玻璃此刻长出的部分；reveal 是内容显出多少；delta 是玻璃这一帧推进的时长，刚换尺寸时为 0。返回内容是否还在变化。
    func growthLayout(content: CGRect, column: CGRect, radius: CGFloat, closing: Bool, settled: Bool, reveal: CGFloat, delta: TimeInterval, reduceMotion: Bool) -> Bool
    /// 玻璃收完了；evicted 表示被别的内容顶替或应用栏要藏起来，内容自己淡出。
    func growthEnded(evicted: Bool)
}

/// 面板长在哪条应用栏的哪个图标上。rides 表示接在已经展开的分组上面（分组成员的窗口预览）。
@MainActor
struct DockGrowthSite {
    weak var surface: DockMotionSurface?
    let id: String
    var rides = false
}

/// 通透玻璃上的文字：垫一圈柔和的影，后面正好是文字时也看得清；被选中（底色是强调色）时不要影。
@MainActor
final class GlassLabel: NSTextField {
    var isOnAccent = false { didSet { if oldValue != isOnAccent { updateHalo() } } }

    static func make(_ text: String, font: NSFont, color: NSColor = .labelColor) -> GlassLabel {
        let label = GlassLabel(labelWithString: text)
        label.font = font; label.textColor = color; label.normalColor = color
        label.wantsLayer = true
        label.updateHalo()
        return label
    }

    private var normalColor = NSColor.labelColor

    private func updateHalo() {
        textColor = isOnAccent ? .white : normalColor
        guard DockGlassBackdropView.isPreferred, let layer else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer.masksToBounds = false
        layer.shadowColor = dark ? .black : .white
        layer.shadowOffset = .zero; layer.shadowRadius = 3
        layer.shadowOpacity = isOnAccent ? 0 : 0.95
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateHalo() }
}

/// 自绘面板内容（小组件面板）用的文字与选中底，和 GlassLabel、菜单同一套：通透玻璃上文字垫柔影，选中时铺强调色、文字变白。
@MainActor
enum GlassInk {
    /// 次要文字：通透玻璃上灰字看不清，只比正文淡一点，层级靠字号。
    /// 带透明度的系统色一创建就按当时的外观定死，要写成随外观变的，否则先建好的标签在深色下是黑字。
    static var secondary: NSColor { DockGlassBackdropView.isPreferred ? softLabel : .secondaryLabelColor }
    private static let softLabel = NSColor(name: nil) { appearance in
        var color = NSColor.labelColor
        appearance.performAsCurrentDrawingAppearance { color = NSColor.labelColor.withAlphaComponent(0.8) }
        return color
    }

    static func attributes(_ font: NSFont, _ color: NSColor = .labelColor, onAccent: Bool = false,
                           style: NSParagraphStyle? = nil) -> [NSAttributedString.Key: Any] {
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: onAccent ? NSColor.white : color]
        if let style { attributes[.paragraphStyle] = style }
        if !onAccent, DockGlassBackdropView.isPreferred {
            let halo = NSShadow(); halo.shadowOffset = .zero; halo.shadowBlurRadius = 7
            halo.shadowColor = (DockWidgetDrawing.isDark ? NSColor.black : .white).withAlphaComponent(0.95)
            attributes[.shadow] = halo
        }
        return attributes
    }

    /// 选中的一行：与右键菜单同样的胶囊。
    static func selectRow(_ rect: CGRect) {
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
    }

    /// 文字按钮：平时淡底胶囊，指针在上面时铺强调色。
    /// destructive 是不能撤销的操作（清空废纸篓）：一直是红底白字，指针移上去再深一点。
    static func capsule(_ title: String, in rect: CGRect, font: NSFont = .systemFont(ofSize: 11), hovered: Bool, destructive: Bool = false) {
        let red = hovered ? NSColor.systemRed.blended(withFraction: 0.18, of: .black) ?? .systemRed : .systemRed
        capsuleBase(rect, color: destructive ? red : hovered ? .controlAccentColor : .labelColor.withAlphaComponent(0.12))
        let attributes = attributes(font, onAccent: hovered || destructive)
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    /// 图标按钮：底和文字按钮一样。
    /// onBar：放在应用栏上。应用栏的玻璃不像面板那样调过亮度，后面深浅都有可能，淡底换成它在面板上看起来的颜色，两处才一样、也总看得清。
    static func capsule(symbol: NSImage, in rect: CGRect, hovered: Bool, enabled: Bool, onBar: Bool = false) {
        let resting = onBar ? NSColor(white: DockWidgetDrawing.isDark ? 0.42 : 0.82, alpha: 0.94) : .labelColor.withAlphaComponent(0.12)
        capsuleBase(rect, color: hovered ? .controlAccentColor : resting)
        DockWidgetDrawing.draw(symbol: symbol, pointSize: 12, color: hovered ? .white : .labelColor.withAlphaComponent(enabled ? 0.85 : 0.35),
                               center: CGPoint(x: rect.midX, y: rect.midY))
    }

    private static func capsuleBase(_ rect: CGRect, color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
    }

    /// 选中行（强调色底）上的按钮：平时半透明白底，指针在上面时白底、字用强调色。
    static func capsuleOnAccent(_ title: String, in rect: CGRect, hovered: Bool) {
        NSColor.white.withAlphaComponent(hovered ? 0.95 : 0.28).setFill()
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: hovered ? NSColor.controlAccentColor : .white]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    static func capsuleWidth(_ title: String, font: NSFont = .systemFont(ofSize: 11)) -> CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: font]).width) + 20
    }
}

/// 自绘的面板内容：选中底和文字柔影会伸出内容区，四周各多留 8 点并裁在里面，绘制坐标不变。
/// 不能让带柔影的内容画到视图外面：系统会另开一层来装，实测面板开着时多占约 230～280 MB 图形内存。
@MainActor
class GlassCanvasView: NSView {
    private static let bleed: CGFloat = 8

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    func place(in rect: CGRect) {
        frame = rect.insetBy(dx: -Self.bleed, dy: -Self.bleed)
        setBoundsOrigin(CGPoint(x: -Self.bleed, y: -Self.bleed))
    }

    /// 自己画成位图再交给图层。让系统来画时，面板稍大又每秒重画（系统状态）会改走显卡，面板开着时多占约 240 MB。
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        guard let layer, let picture = picture(of: bounds, { draw(bounds) }) else { return }
        layer.contentsScale = window?.backingScaleFactor ?? 2
        layer.contents = picture
    }
    /// 把 rect 这一块画成位图，坐标与视图相同。
    func picture(of rect: CGRect, _ body: () -> Void) -> CGImage? {
        let scale = window?.backingScaleFactor ?? 2
        guard rect.width > 0, rect.height > 0,
              let context = CGContext(data: nil, width: Int((rect.width * scale).rounded(.up)), height: Int((rect.height * scale).rounded(.up)),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: window?.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        if isFlipped { context.translateBy(x: 0, y: rect.height); context.scaleBy(x: 1, y: -1) }
        context.translateBy(x: -rect.minX, y: -rect.minY)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: isFlipped)
        body()
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsDisplay = true }
}

/// 面板里的按钮：平时是淡底胶囊，指针移上去变成选中的颜色。写文字，或放一个图标。
@MainActor
final class GlassOptionButton: NSButton {
    private(set) var hovered = false { didSet { if oldValue != hovered { needsDisplay = true; onHoverChange?() } } }
    var onHoverChange: (() -> Void)?
    private var symbol: NSImage?
    var isSymbol: Bool { symbol != nil }
    /// 放在应用栏端头的留白里，不在面板上。
    var isOnBar = false { didSet { if oldValue != isOnBar { needsDisplay = true } } }
    static let height: CGFloat = 22
    /// 按钮的 target 不被按钮持有，要一起留着的放这里。
    var retainedTarget: AnyObject?
    /// 指针停留靠进入和离开通知；放进应用栏时改由应用栏按指针位置给出。
    var followsPointer = true
    func point(_ inside: Bool) { hovered = inside && isEnabled }

    static func make(_ title: String, target: AnyObject, action: Selector) -> GlassOptionButton {
        let button = GlassOptionButton(title: title, target: target, action: action)
        button.isBordered = false; button.font = .systemFont(ofSize: 11)
        button.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: button))
        return button
    }

    /// 图标按钮：name 给旁白用，也由面板在指针停上去时写出来。
    static func make(symbol: NSImage?, name: String, target: AnyObject, action: Selector) -> GlassOptionButton {
        let button = make(name, target: target, action: action)
        button.symbol = symbol
        button.setAccessibilityLabel(name)
        return button
    }

    var isDestructive = false { didSet { needsDisplay = true } }
    var fittingWidth: CGFloat { symbol != nil ? 32 : GlassInk.capsuleWidth(title, font: font ?? .systemFont(ofSize: 11)) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { if followsPointer { hovered = isEnabled } }
    override func mouseExited(with event: NSEvent) { if followsPointer { hovered = false } }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        if let symbol { GlassInk.capsule(symbol: symbol, in: bounds, hovered: hovered && isEnabled, enabled: isEnabled, onBar: isOnBar); return }
        GlassInk.capsule(title, in: bounds, font: font ?? .systemFont(ofSize: 11), hovered: hovered, destructive: isDestructive)
    }
}
