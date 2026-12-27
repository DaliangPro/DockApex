import SwiftUI

/// 栏上样子的两种底子和它们用到的文字、细条。坐标左下为原点，画布 37 点高。
extension DockWidgetTile {
    /// 满版：只有一层，大小、轮廓和边缘与系统 App 图标相同。body 拿到整块的位置，画的内容按轮廓裁切。
    static func flat(in rect: CGRect, fill colors: [NSColor], _ body: (_ context: CGContext, _ box: CGRect, _ dark: Bool) -> Void) {
        let dark = DockWidgetDrawing.isDark
        draw(in: rect) { context in
            let box = flatBox(in: rect), shape = contour(box)
            // 投影、内容和边缘合成一层，先铺满再一次裁出轮廓：分几次裁，圆角上会有锯齿、透出一圈底色。
            let whole = box.insetBy(dx: -1, dy: -1)
            context.saveGState()
            shadow(context, dy: 0.09, blur: 0.3, NSColor(white: 0, alpha: 0.26))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            // 外框不做抗锯齿，否则半透明的框边擦不干净，会留一圈淡方框。
            context.setShouldAntialias(false); context.clip(to: whole); context.setShouldAntialias(true)
            context.saveGState()
            gradient(context, stops(colors), from: box.maxY, to: box.minY)
            body(context, box, dark)
            context.restoreGState()
            rim(context, box, whole)
            context.setBlendMode(.clear)
            context.addRect(whole.insetBy(dx: -1, dy: -1)); context.addPath(shape); context.fillPath(using: .evenOdd)
            context.endTransparencyLayer()
            context.restoreGState()
        }
    }
    static func flatBox(in rect: CGRect) -> CGRect {
        CGRect(x: face.minX, y: face.minY, width: rect.width * canvas / rect.height - face.minX * 2, height: face.height)
    }
    /// 系统 App 图标的轮廓：连续曲线，直边是慢慢弯进圆角的，不是接一段圆弧。半径按 App Store 图标的轮廓拟合。
    static func contour(_ box: CGRect, _ radius: CGFloat = corner) -> CGPath {
        RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: box).cgPath
    }
    /// 系统 App 图标的边缘，按自带图标逐像素量出：上下沿各一道 0.33 宽的亮边，从外往里减弱，顺着圆角渐隐，到侧边反过来略暗。
    /// 亮边是在底色上加亮，不是盖白：蓝底的边是更亮的蓝，不会像描了一圈白线。
    /// 面板上的大块也用它：radius 是那块的圆角，scale 是边的粗细倍数，flipped 说明原点在左上。
    static func rim(_ context: CGContext, _ box: CGRect, _ whole: CGRect, radius: CGFloat = corner, scale: CGFloat = 1, flipped: Bool = false) {
        let top = flipped ? box.minY : box.maxY, bottom = flipped ? box.maxY : box.minY
        let light: [(CGFloat, CGFloat)] = [(0, 0.42), (0.012, 0.32), (0.05, 0.17), (0.1, 0.1), (0.2, 0.04), (0.29, 0), (0.71, 0), (0.8, 0.05), (0.9, 0.11), (0.95, 0.16), (0.988, 0.24), (1, 0.3)]
        let shade: [(CGFloat, CGFloat)] = [(0.22, 0), (0.36, 0.05), (0.5, 0.07), (0.64, 0.05), (0.78, 0)]
        for width in [0.33 * scale, 0.22 * scale, 0.11 * scale] {
            context.saveGState()
            context.addRect(whole); context.addPath(contour(box.insetBy(dx: width, dy: width), radius - width)); context.clip(using: .evenOdd)
            gradient(context, shade.map { ($0.0, NSColor(white: 0, alpha: $0.1 / 3)) }, from: top, to: bottom)
            context.setBlendMode(.plusLighter)
            gradient(context, light.map { ($0.0, NSColor(white: 1, alpha: $0.1 / 3)) }, from: top, to: bottom)
            context.restoreGState()
        }
    }
    /// 面板最上面的大块：底色、轮廓和边缘与栏上的满版相同，不带投影。
    static func slab(_ context: CGContext, _ rect: CGRect, radius: CGFloat = 14, fill colors: [NSColor], flipped: Bool = false, _ body: () -> Void = {}) {
        context.saveGState()
        context.addPath(contour(rect, radius)); context.clip()
        context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        gradient(context, stops(colors), from: flipped ? rect.minY : rect.maxY, to: flipped ? rect.maxY : rect.minY)
        body()
        rim(context, rect, rect.insetBy(dx: -1, dy: -1), radius: radius, scale: 1.5, flipped: flipped)
        context.endTransparencyLayer()
        context.restoreGState()
    }
    /// 满版里不靠底色说事的那几个用的中性底，和上面的字。
    static func paper(dark: Bool) -> [NSColor] { dark ? [rgb(0x3A3C42), rgb(0x26282D)] : [rgb(0xFFFFFF), rgb(0xEEF0F4)] }
    static func ink(dark: Bool) -> NSColor { rgb(dark ? 0xF5F6FA : 0x17191F) }
    static func faint(dark: Bool) -> NSColor { rgb(dark ? 0xA9ADB8 : 0x737783) }

    /// 白框本身。
    static func frame(_ context: CGContext, _ outer: CGRect, dark: Bool) {
        context.saveGState()
        shadow(context, dy: 0.16, blur: 0.6, rgb(0x1A2430, 0.34))
        context.addPath(rounded(outer, 8.8)); context.setFillColor(rgb(dark ? 0x3B3D42 : 0xF7F8FA).cgColor); context.fillPath()
        context.restoreGState()
        guard dark else { return }
        context.addPath(rounded(outer.insetBy(dx: 0.2, dy: 0.2), 8.6))
        context.setStrokeColor(NSColor(white: 1, alpha: 0.16).cgColor); context.setLineWidth(0.4); context.strokePath()
    }

    /// 白框和里面的底；body 拿到里面那块的位置，画的内容按圆角裁切。
    static func shell(in rect: CGRect, fill: [NSColor]? = nil, line: NSColor? = nil, _ body: (_ context: CGContext, _ box: CGRect, _ dark: Bool) -> Void) {
        let dark = DockWidgetDrawing.isDark
        draw(in: rect) { context in
            let margin = face.minX, width = rect.width * canvas / rect.height
            let outer = CGRect(x: margin, y: margin, width: width - margin * 2, height: canvas - margin * 2), inner = outer.insetBy(dx: 2.3, dy: 2.3)
            frame(context, outer, dark: dark)
            context.saveGState()
            context.addPath(rounded(inner, 6.85)); context.clip()
            if let fill { gradient(context, stops(fill), from: inner.maxY, to: inner.minY) }
            body(context, inner, dark)
            if let line {
                context.addPath(rounded(inner.insetBy(dx: 0.2, dy: 0.2), 6.65))
                context.setStrokeColor(line.cgColor); context.setLineWidth(0.5); context.strokePath()
            }
            context.restoreGState()
        }
    }

    static func stops(_ colors: [NSColor]) -> [(CGFloat, NSColor)] {
        colors.enumerated().map { (CGFloat($0) / CGFloat(max(1, colors.count - 1)), $1) }
    }

    /// 单色符号。
    static func glyph(_ context: CGContext, _ name: String, _ side: CGFloat, _ center: CGPoint, _ color: NSColor) {
        symbol(context, name, side: side, center: center, paint: [(0, color), (1, color)])
    }

    /// 一行字，x 按 anchor 对齐（0 左、0.5 中、1 右）。放不下先缩小；digits 是数字，一直缩到放下为止，其余缩到 84% 还放不下就省略。
    static func text(_ context: CGContext, _ string: String, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor,
                     x: CGFloat, y: CGFloat, anchor: CGFloat = 0, limit: CGFloat = .infinity, digits: Bool = false) {
        func line(_ string: String, _ size: CGFloat) -> (CTLine, CGFloat) {
            let font = digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]))
            return (line, CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        var string = string, size = size, drawn = line(string, size)
        if drawn.1 > limit { size *= max(digits ? 0.4 : 0.84, limit / drawn.1); drawn = line(string, size) }
        while !digits, drawn.1 > limit, string.count > 2 {
            string = String(string.dropLast(string.hasSuffix("…") ? 2 : 1)) + "…"
            drawn = line(string, size)
        }
        context.textMatrix = .identity
        context.textPosition = CGPoint(x: x - drawn.1 * anchor, y: y)
        CTLineDraw(drawn.0, context)
    }

    /// 横的细条。
    static func meter(_ context: CGContext, _ rect: CGRect, _ part: CGFloat, _ color: NSColor, track: NSColor) {
        context.addPath(rounded(rect, rect.height / 2)); context.setFillColor(track.cgColor); context.fillPath()
        guard part > 0 else { return }
        let filled = CGRect(x: rect.minX, y: rect.minY, width: max(rect.height, rect.width * min(1, part)), height: rect.height)
        context.addPath(rounded(filled, rect.height / 2)); context.setFillColor(color.cgColor); context.fillPath()
    }

    /// 钟面。hour、minute 是时针、分针转过的圈数；坐标系左上还是左下为原点都行，flipped 说明是哪种。
    static func dial(_ context: CGContext, center: CGPoint, radius: CGFloat, hour: Double, minute: Double, ink: NSColor, plate: NSColor, fine: Bool = false, flipped: Bool = false) {
        context.setFillColor(plate.cgColor)
        context.fillEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        func hand(_ turn: Double, _ from: CGFloat, _ to: CGFloat, _ width: CGFloat, _ alpha: CGFloat = 1) {
            let angle = CGFloat.pi / 2 - CGFloat(turn) * 2 * .pi, up: CGFloat = flipped ? -1 : 1
            context.setLineCap(.round); context.setLineWidth(width * radius); context.setStrokeColor(ink.withAlphaComponent(alpha).cgColor)
            context.move(to: CGPoint(x: center.x + cos(angle) * from * radius, y: center.y + sin(angle) * from * radius * up))
            context.addLine(to: CGPoint(x: center.x + cos(angle) * to * radius, y: center.y + sin(angle) * to * radius * up))
            context.strokePath()
        }
        if fine { for mark in 0..<60 where mark % 5 != 0 { hand(Double(mark) / 60, 0.86, 0.9, 0.016, 0.4) } }
        for mark in 0..<12 {
            let main = mark % 3 == 0
            hand(Double(mark) / 12, main ? 0.76 : 0.84, 0.9, fine ? (main ? 0.05 : 0.036) : main ? 0.073 : 0.044, main ? 0.85 : 0.45)
        }
        hand(hour, 0, 0.48, fine ? 0.088 : 0.137)
        hand(minute, 0, 0.72, fine ? 0.06 : 0.097)
        let hub = radius * (fine ? 0.06 : 0.09)
        context.setFillColor(ink.cgColor); context.fillEllipse(in: CGRect(x: center.x - hub, y: center.y - hub, width: hub * 2, height: hub * 2))
    }
}

/// 小组件面板的公共底子。子类只写 compose：从上往下排一遍，边排边画、边登记能点的地方，返回总高度。
/// 量高度时同样排一遍，只是不画，所以高度、点按范围和画面不会对不上。
@MainActor
class WidgetPanelView: GlassCanvasView {
    struct Zone {
        let id: String, rect: CGRect, label: String
        var value: String?
        var isOn: Bool?
        var press: (@MainActor @Sendable () -> Void)?
        /// 滑块：按住、拖动时给出横向的位置（0～1）。
        var slide: ((CGFloat) -> Void)?
        /// 不能撤销的按钮（退出、推出）：指针停上去亮了才算点中，免得行刚换了位置就点错。
        var needsHover = false
        /// 能拖动排序的：现在排第几。
        var order: Int?
    }

    let width: CGFloat
    private(set) var zones: [Zone] = []
    private(set) var hovered: String?
    private var pressed: Zone?, pressPoint = CGPoint.zero
    /// 正拿起来拖的那一个：原来第几个、现在会落在第几个、指针在它里面的位置。
    private var lift: (id: String, from: Int, to: Int, grab: CGPoint, point: CGPoint)?
    /// 能排序的各项此刻画在哪里、要滑到哪里；登记点按区一律按要去的位置，不按滑动途中的。
    private var origins: [String: CGPoint] = [:], targets: [String: CGPoint] = [:]
    private var glider: CADisplayLink?, glideTime: CFTimeInterval = 0
    private(set) var painting = false
    private var height: CGFloat = 0
    /// 内容变多变少：面板跟着改高度。
    var onHeightChange: (() -> Void)?
    /// 同类卡片的行间距，和不同块之间的间距。
    static let rowGap: CGFloat = 6, blockGap: CGFloat = 8

    init(width: CGFloat) {
        self.width = width
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 100))
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }
    override var isFlipped: Bool { true }

    func compose() -> CGFloat { 0 }

    /// 数据变了：重画，高度变了就通知面板。
    func reload() {
        let old = height
        measure(); needsDisplay = true
        if old != height, window != nil { onHeightChange?() }
    }
    /// 行可能换了位置：指针下已经是另一项时先不亮，等指针再动。
    func reloadRows() {
        func place() -> CGRect? { zones.first { $0.id == hovered }?.rect }
        let before = place()
        reload()
        if hovered != nil, place() != before { hover(nil) }
    }
    private func measure() { zones.removeAll(); height = compose() }
    override var fittingSize: NSSize { measure(); return NSSize(width: width, height: height) }
    override func draw(_ dirtyRect: NSRect) {
        painting = true; defer { painting = false }
        zones.removeAll(); _ = compose()
    }
    /// 单独画一块成图（滑动换页时用），不动登记好的点按区。
    func snapshot(_ rect: CGRect, _ body: () -> Void) -> CGImage? {
        let kept = zones; painting = true
        defer { painting = false; zones = kept }
        var image: CGImage?
        effectiveAppearance.performAsCurrentDrawingAppearance { image = picture(of: rect, body) }
        return image
    }

    // MARK: 排版时用的

    /// 登记一块能点的地方，返回指针是不是停在上面。
    @discardableResult
    func zone(_ id: String, _ rect: CGRect, _ label: String, value: String? = nil, isOn: Bool? = nil, needsHover: Bool = false, order: Int? = nil, press: (@MainActor @Sendable () -> Void)? = nil, slide: ((CGFloat) -> Void)? = nil) -> Bool {
        zones.append(Zone(id: id, rect: rect, label: label, value: value, isOn: isOn, press: press, slide: slide, needsHover: needsHover, order: order))
        return hovered == id && press != nil
    }

    /// 一行字，竖向居中在 middle；anchor 0 左、0.5 中、1 右；超过 limit 用省略号。返回宽度。
    @discardableResult
    func text(_ string: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor, x: CGFloat, middle: CGFloat,
              anchor: CGFloat = 0, limit: CGFloat = .infinity, digits: Bool = false, plain: Bool = false) -> CGFloat {
        let font = digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        // 有色底上的字不要柔影。
        var attributes = plain ? [.font: font, .foregroundColor: color] : GlassInk.attributes(font, color)
        let full = (string as NSString).size(withAttributes: attributes), used = min(full.width, limit)
        guard painting else { return used }
        let rect = CGRect(x: x - used * anchor, y: middle - full.height / 2, width: used + (full.width > limit ? 0 : 1), height: full.height)
        if full.width > limit {
            let style = NSMutableParagraphStyle(); style.lineBreakMode = .byTruncatingTail
            attributes[.paragraphStyle] = style
            (string as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
        } else { (string as NSString).draw(at: rect.origin, withAttributes: attributes) }
        return used
    }

    func fill(_ rect: CGRect, radius: CGFloat, _ color: NSColor) {
        guard painting else { return }
        color.setFill(); NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }
    /// 开着的开关、正在用的设备铺的淡蓝。
    static let lit = NSColor(name: nil) { DockWidgetTile.rgb(0x2F80F5, $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.42 : 0.2) }
    /// 卡片底：一层很淡的深浅。
    func card(_ rect: CGRect, hovered: Bool = false, radius: CGFloat = 12) { fill(rect, radius: radius, hovered ? .controlAccentColor : .labelColor.withAlphaComponent(0.06)) }

    /// 最上面的大块。
    func slab(_ rect: CGRect, fill colors: [NSColor], _ body: () -> Void = {}) {
        guard painting, let context = NSGraphicsContext.current?.cgContext else { return }
        DockWidgetTile.slab(context, rect, fill: colors, flipped: true, body)
    }
    /// 横的细条。
    func meter(_ rect: CGRect, _ part: CGFloat, _ color: NSColor, track: NSColor = .labelColor.withAlphaComponent(0.12)) {
        guard painting, let context = NSGraphicsContext.current?.cgContext else { return }
        DockWidgetTile.meter(context, rect, part, color, track: track)
    }

    func symbol(_ name: String, _ size: CGFloat, _ color: NSColor, at center: CGPoint, weight: NSFont.Weight = .semibold) {
        if painting { DockWidgetDrawing.symbol(name, pointSize: size, weight: weight, color: color, center: center) }
    }
    /// 天气图标用系统的多色画法。
    func weatherSymbol(_ name: String, _ size: CGFloat, at center: CGPoint, onSky: Bool = false) {
        guard painting else { return }
        WeatherSymbol.draw(name, size: size, center: center, onSky: onSky)
    }

    /// 文字按钮：平时淡底，指针停上去或选中时铺颜色。
    func button(_ id: String, _ title: String, _ rect: CGRect, isOn: Bool? = nil, prominent: Bool = false, tint: NSColor = .controlAccentColor, rest: NSColor? = nil, size: CGFloat = 12, order: Int? = nil, press: @escaping @MainActor @Sendable () -> Void) {
        let hot = zone(id, rect, title, isOn: isOn, order: order, press: press), lit = hot || prominent || isOn == true, rect = order == nil ? rect : glide(id, rect)
        if isLifted(id) { liftedBase(rect, radius: min(12, rect.height / 2)) }
        fill(rect, radius: min(12, rect.height / 2), isOn == true ? tint : hot || prominent ? .controlAccentColor : rest ?? .labelColor.withAlphaComponent(0.09))
        if hot, prominent || isOn == true { fill(rect, radius: min(12, rect.height / 2), NSColor(white: 0, alpha: 0.12)) }
        text(title, size, prominent ? .semibold : .regular, lit ? .white : .labelColor, x: rect.midX, middle: rect.midY, anchor: 0.5, limit: rect.width - 8, plain: lit)
    }
    /// 圆形图标按钮。
    func roundButton(_ id: String, _ name: String, label: String, _ rect: CGRect, press: @escaping @MainActor @Sendable () -> Void) {
        let hot = zone(id, rect, label, press: press)
        fill(rect, radius: rect.height / 2, hot ? .controlAccentColor : .labelColor.withAlphaComponent(0.1))
        symbol(name, rect.height * 0.46, hot ? .white : .labelColor, at: CGPoint(x: rect.midX, y: rect.midY))
    }

    // MARK: 拖动排序

    /// 松手后换位置，由子类存下。
    func reorder(from: Int, to: Int) {}
    /// 按拖动中会落下的次序排好。
    func arranged<Item>(_ items: [Item]) -> [Item] {
        guard let lift, items.indices.contains(lift.from), items.indices.contains(lift.to) else { return items }
        var items = items; items.insert(items.remove(at: lift.from), at: lift.to)
        return items
    }
    func isLifted(_ id: String) -> Bool { lift?.id == id }
    /// 能排序的一项此刻画在哪里：拿着的跟着指针，其余的滑过去。
    func glide(_ id: String, _ target: CGRect) -> CGRect {
        targets[id] = target.origin
        if let lift, lift.id == id {
            let places = zones.filter { $0.order != nil }.map(\.rect), top = places.map(\.minY).min() ?? 0, bottom = places.map(\.minY).max() ?? 0
            let origin = CGPoint(x: min(max(0, lift.point.x - lift.grab.x), max(0, width - target.width)), y: min(max(top, lift.point.y - lift.grab.y), bottom))
            origins[id] = origin
            return CGRect(origin: origin, size: target.size)
        }
        guard glider != nil, let origin = origins[id] else { origins[id] = target.origin; return target }
        return CGRect(origin: origin, size: target.size)
    }
    /// 拿起来的那一个垫实底，免得和下面的字叠在一起。
    func liftedBase(_ rect: CGRect, radius: CGFloat) {
        guard painting else { return }
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow(); shadow.shadowColor = .black.withAlphaComponent(0.28); shadow.shadowBlurRadius = 7; shadow.shadowOffset = CGSize(width: 0, height: -2); shadow.set()
        fill(rect, radius: radius, NSColor(white: DockWidgetDrawing.isDark ? 0.3 : 0.95, alpha: 1))
        NSGraphicsContext.restoreGraphicsState()
    }
    private func drag(to point: CGPoint) {
        guard var lift else { return }
        lift.point = point
        // 同一排里要越过对方的中线才换，宽窄不一时不会来回跳。
        if let own = zones.first(where: { $0.id == lift.id })?.rect, let over = zones.first(where: { $0.order != nil && $0.id != lift.id && $0.rect.contains(point) }), let order = over.order,
           abs(over.rect.midY - own.midY) > own.height / 2 || (order > lift.to ? point.x > over.rect.midX : point.x < over.rect.midX) { lift.to = order }
        let moved = lift.to != self.lift?.to
        self.lift = lift
        if moved { reload() } else { needsDisplay = true }
    }
    private func drop() {
        guard let lift else { return }
        self.lift = nil
        if lift.from != lift.to { reorder(from: lift.from, to: lift.to) }
        reload()
    }
    private func startGliding() {
        guard glider == nil, window != nil else { return }
        glideTime = CACurrentMediaTime()
        let link = displayLink(target: self, selector: #selector(glideStep))
        link.add(to: .main, forMode: .common); glider = link
    }
    @objc private func glideStep() {
        let now = CACurrentMediaTime(), part = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 1 - exp(-(now - glideTime) * 20)
        glideTime = now
        var moving = false
        for (id, target) in targets where id != lift?.id {
            let origin = origins[id] ?? target, next = CGPoint(x: origin.x + (target.x - origin.x) * part, y: origin.y + (target.y - origin.y) * part)
            let near = hypot(target.x - next.x, target.y - next.y) < 0.25
            if origin != target { moving = true }
            origins[id] = near ? target : next
        }
        if moving { needsDisplay = true } else if lift == nil { stopGliding() }
    }
    private func stopGliding() { glider?.invalidate(); glider = nil; origins = targets }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { lift = nil; pressed = nil; stopGliding() }
    }

    // MARK: 指针

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    func zone(at point: CGPoint) -> Zone? { zones.last { $0.rect.contains(point) } }
    func hover(_ id: String?) { if id != hovered { hovered = id; needsDisplay = true } }
    override func mouseMoved(with event: NSEvent) { hover(zone(at: convert(event.locationInWindow, from: nil))?.id) }
    override func mouseExited(with event: NSEvent) { hover(nil) }
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pressed = zone(at: point); pressPoint = point
        slide(to: point)
    }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if lift == nil, let pressed, let order = pressed.order, hypot(point.x - pressPoint.x, point.y - pressPoint.y) >= 4 {
            lift = (pressed.id, order, order, CGPoint(x: pressPoint.x - pressed.rect.minX, y: pressPoint.y - pressed.rect.minY), point)
            hover(nil); startGliding()
        }
        if lift != nil { drag(to: point) } else { slide(to: point) }
    }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        if lift != nil { drop(); return }
        guard let pressed, pressed.slide == nil, let zone = zone(at: convert(event.locationInWindow, from: nil)), zone.id == pressed.id, !zone.needsHover || hovered == zone.id else { return }
        zone.press?()
    }
    private func slide(to point: CGPoint) {
        guard let pressed, let slide = pressed.slide else { return }
        slide(max(0, min(1, (point.x - pressed.rect.minX) / max(1, pressed.rect.width))))
    }

    // MARK: 旁白

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? {
        guard let window else { return subviews }
        return zones.map { zone in
            let element = ZoneElement()
            element.setAccessibilityParent(self)
            element.setAccessibilityRole(zone.slide != nil ? .slider : .button)
            element.setAccessibilityLabel(zone.label)
            if let value = zone.value { element.setAccessibilityValue(value) }
            if let isOn = zone.isOn { element.setAccessibilitySelected(isOn) }
            element.setAccessibilityFrame(window.convertToScreen(convert(zone.rect, to: nil)))
            element.press = zone.press
            return element
        } + subviews
    }
    private final class ZoneElement: NSAccessibilityElement {
        var press: (@MainActor () -> Void)?
        override func accessibilityPerformPress() -> Bool {
            guard let press else { return false }
            MainActor.assumeIsolated { press() }; return true
        }
    }
}

// MARK: 圆环

extension DockWidgetTile {
    static func width(_ string: String, _ size: CGFloat, _ weight: NSFont.Weight, digits: Bool = false) -> CGFloat {
        let font = digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [.font: font])), nil, nil, nil)
    }
    /// 从正上方顺时针走的圆环。坐标系左上还是左下为原点都行，flipped 说明是哪种。
    static func ring(_ context: CGContext, center: CGPoint, radius: CGFloat, line: CGFloat, part: CGFloat, _ color: NSColor, flipped: Bool = false) {
        context.setLineWidth(line); context.setLineCap(.round)
        context.setStrokeColor(color.withAlphaComponent(0.24).cgColor)
        context.addArc(center: center, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: false); context.strokePath()
        guard part > 0 else { return }
        let start = flipped ? -CGFloat.pi / 2 : .pi / 2, turn = 2 * .pi * min(1, part)
        context.setStrokeColor(color.cgColor)
        context.addArc(center: center, radius: radius, startAngle: start, endAngle: flipped ? start + turn : start - turn, clockwise: !flipped); context.strokePath()
    }
}

extension WidgetPanelView {
    /// 一行：左边圆环里一个图标，中间名字和小字，右边一个数。
    func ringRow(_ id: String, _ row: CGRect, symbol name: String, part: Double, color: NSColor, title: String, note: String?, value: String, press: (@MainActor @Sendable () -> Void)? = nil) {
        let hot = zone(id, row, title, value: [value, note].compactMap { $0 }.joined(separator: "，"), press: press)
        card(row, hovered: hot)
        if painting, let context = NSGraphicsContext.current?.cgContext {
            DockWidgetTile.ring(context, center: CGPoint(x: 27, y: row.midY), radius: 14.6, line: 2.8, part: CGFloat(part), hot ? .white : color, flipped: true)
        }
        symbol(name, 12, hot ? .white : .labelColor, at: CGPoint(x: 27, y: row.midY))
        let used = text(value, 15, .semibold, hot ? .white : .labelColor, x: row.maxX - 12, middle: row.midY, anchor: 1, digits: true, plain: hot), limit = row.maxX - 12 - used - 10 - 54
        text(title, 13, .semibold, hot ? .white : .labelColor, x: 54, middle: row.midY - (note == nil ? 0 : 8.5), limit: limit, plain: hot)
        if let note { text(note, 11, .regular, hot ? .white : GlassInk.secondary, x: 54, middle: row.midY + 8.5, limit: limit, digits: true, plain: hot) }
    }
}
