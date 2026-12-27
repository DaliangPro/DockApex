import AppKit

/// 小组件栏上样子的画法。坐标一律按设计稿的 37 点图标画布（左下为原点），画的时候整体缩放到实际图标尺寸。
@MainActor
enum DockWidgetTile {
    static let canvas: CGFloat = 37
    /// 与 App 图标对齐的方块。栏上用的是系统图标 128 像素那档，外形占 104 像素，比 1024 那档的 824 略大；按 824 算会矮 0.3 点。
    static let face = CGRect(x: canvas * 12 / 128, y: canvas * 12 / 128, width: canvas * 104 / 128, height: canvas * 104 / 128)
    /// 这个方块的圆角（连续曲线）。
    static let corner: CGFloat = 7.7

    static func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }

    /// 把 37 点高的画布铺到 cell 上再画；一格是正方形，更宽的按高度缩放，画布跟着变宽。
    static func draw(in cell: CGRect, _ body: (CGContext) -> Void) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        NSGraphicsContext.saveGraphicsState()
        context.translateBy(x: cell.minX, y: cell.minY)
        context.scaleBy(x: cell.height / canvas, y: cell.height / canvas)
        body(context)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 从上到下的渐变。
    static func gradient(_ context: CGContext, _ stops: [(CGFloat, NSColor)], from top: CGFloat, to bottom: CGFloat) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map(\.1.cgColor) as CFArray, locations: stops.map(\.0)) else { return }
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: top), end: CGPoint(x: 0, y: bottom), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    static func glow(_ context: CGContext, _ color: NSColor, center: CGPoint, radius: CGFloat) {
        guard let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1]) else { return }
        context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }

    /// 投影按画布点数给；系统的投影不随坐标缩放，这里换算成像素。
    static func shadow(_ context: CGContext, dy: CGFloat, blur: CGFloat, _ color: NSColor) {
        let scale = abs(context.ctm.a)
        context.setShadow(offset: CGSize(width: 0, height: -dy * scale), blur: blur * scale, color: color.cgColor)
    }

    /// 填一个形状：带淡投影，里面是从上到下的渐变。
    static func fill(_ context: CGContext, _ path: CGPath, _ stops: [(CGFloat, NSColor)], shadowed: Bool = true) {
        let box = path.boundingBox
        if shadowed {
            context.saveGState()
            shadow(context, dy: 0.45, blur: 0.8, NSColor(white: 0, alpha: 0.32))
            context.addPath(path); context.setFillColor(stops[stops.count - 1].1.cgColor); context.fillPath()
            context.restoreGState()
        }
        context.saveGState()
        context.addPath(path); context.clip()
        gradient(context, stops, from: box.maxY, to: box.minY)
        context.restoreGState()
    }

    static func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    /// 单色符号，高度不超过 side；用 paint 上色。
    static func symbol(_ context: CGContext, _ name: String, side: CGFloat, center: CGPoint, paint: [(CGFloat, NSColor)]) {
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 60, weight: .semibold)) else { return }
        let ratio = image.size.width / max(1, image.size.height)
        let size = ratio > 1.15 ? CGSize(width: side * 1.15, height: side * 1.15 / ratio) : CGSize(width: side * ratio, height: side)
        let rect = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
        context.saveGState()
        context.beginTransparencyLayer(in: rect.insetBy(dx: -6, dy: -6), auxiliaryInfo: nil)
        image.draw(in: rect)
        context.setBlendMode(.sourceIn)
        gradient(context, paint, from: rect.maxY, to: rect.minY)
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

// MARK: - 收纳篮

extension DockWidgetTile {
    /// 露在篮子外面的一张：有内容缩略图就铺满，没有就用文件图标，都没有画几行字。
    enum Paper { case picture(NSImage), icon(NSImage), lines }

    /// 篮子里探出几张。
    static func trayCapacity(span: Int) -> Int { span > 1 ? 4 : 2 }

    /// 每张的位置（左下为原点）和倾斜角度，下沿都藏到篮沿缺口后面，最高的一张顶到与 App 图标上沿齐平；从后往前、从左往右；最新的在最右、压在最前。
    private static func paperSlots(count: Int, wide: Bool) -> [(rect: CGRect, angle: CGFloat, pivot: CGPoint)] {
        guard wide else {
            // 只有一张时放正中，两张时靠右压住后面那张。
            let x: CGFloat = count > 1 ? 14.6 : 10
            let front = (CGRect(x: x, y: 10.4, width: 17, height: count > 1 ? 20.4 : 22.85), count > 1 ? CGFloat(-6) : -3, CGPoint(x: x + 9.4, y: 17))
            return count > 1 ? [(CGRect(x: 6.6, y: 9.6, width: 14, height: 23.4), 7, CGPoint(x: 13, y: 17)), front] : [front]
        }
        let slots: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = switch count {
        case 1: [(29.5, 9.9, 17, 23.4, 3)]
        case 2: [(19, 9.9, 15.6, 23.2, 5), (39, 9.9, 17, 21.8, -5)]
        case 3: [(11, 9.9, 15.4, 21.8, 6), (29.4, 9.9, 15.6, 23.4, -3), (48, 9.9, 17, 21.2, -6)]
        default: [(7.6, 9.9, 15, 21.5, 6), (22, 9.9, 15.4, 23.3, -4), (36, 9.9, 16, 20.5, 4), (51.4, 9.9, 17, 21.1, -6)]
        }
        return slots.map { x, y, width, height, angle in
            let rect = CGRect(x: x, y: y, width: width, height: height)
            return (rect, angle, CGPoint(x: rect.midX, y: rect.midY))
        }
    }

    /// 收纳篮：空的看得到篮底，有文件时最新的几张探出来，papers 从新到旧；比一格宽就把篮子拉宽。正在下载时篮沿上有一条进度。
    static func tray(in cell: CGRect, papers: [Paper], isNew: Bool, progress: Double? = nil) {
        draw(in: cell) { context in
            let width = canvas * cell.width / cell.height, right = width - 3.6, wide = width > canvas * 1.5
            let floor = CGMutablePath()
            floor.addLines(between: [CGPoint(x: 7.2, y: 19.6), CGPoint(x: right - 3.6, y: 19.6), CGPoint(x: right, y: 11.4), CGPoint(x: 3.6, y: 11.4)]); floor.closeSubpath()
            fill(context, floor, [(0, rgb(0x5D616B)), (0.16, rgb(0x7D818B)), (1, rgb(0xA7ABB4))], shadowed: false)
            let shown = papers.prefix(trayCapacity(span: wide ? 2 : 1))
            for (slot, content) in zip(paperSlots(count: shown.count, wide: wide), shown.reversed()) { paper(context, slot.rect, angle: slot.angle, pivot: slot.pivot, content) }
            let rim = rim(right: right, notch: wide ? 7.4 : 4.8), lip = lip(rim, right: right)
            fill(context, lip, [(0, rgb(0xFDFDFE)), (0.12, rgb(0xE9EAEE)), (1, rgb(0xB9BCC4))])
            context.saveGState()
            context.addPath(lip); context.clip()
            context.addPath(rim); context.setStrokeColor(.white); context.setLineWidth(1.1); context.strokePath()
            context.restoreGState()
            if let progress {
                let groove = CGRect(x: 0, y: 5.6, width: min(29, width - 11), height: 6.4).offsetBy(dx: (width - min(29, width - 11)) / 2, dy: 0)
                let track = groove.insetBy(dx: 0.9, dy: 0.9)
                func capsule(_ rect: CGRect, _ color: NSColor) {
                    color.setFill(); NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
                }
                capsule(groove, NSColor(white: 0, alpha: 0.55)); capsule(track, NSColor(white: 1, alpha: 0.3))
                capsule(CGRect(x: track.minX, y: track.minY, width: max(track.height, track.width * progress), height: track.height), rgb(0x3B9BFF))
            }
            if isNew { FileShelfWidget.newDot(at: CGPoint(x: width - 6, y: 29.6), base: canvas) }
        }
    }

    /// 篮子前沿，中间有一道取放文件的缺口，notch 是它的半宽。
    private static func rim(right: CGFloat, notch: CGFloat) -> CGPath {
        let left = (3.6 + right) / 2 - notch, end = (3.6 + right) / 2 + notch
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 3.6, y: 14.4))
        path.addLine(to: CGPoint(x: left - 1.3, y: 14.4))
        path.addQuadCurve(to: CGPoint(x: left, y: 13.6), control: CGPoint(x: left - 0.4, y: 14.4))
        path.addLine(to: CGPoint(x: left + 0.3, y: 13))
        path.addQuadCurve(to: CGPoint(x: left + 1.6, y: 12.2), control: CGPoint(x: left + 0.7, y: 12.2))
        path.addLine(to: CGPoint(x: end - 1.6, y: 12.2))
        path.addQuadCurve(to: CGPoint(x: end - 0.3, y: 13), control: CGPoint(x: end - 0.7, y: 12.2))
        path.addLine(to: CGPoint(x: end, y: 13.6))
        path.addQuadCurve(to: CGPoint(x: end + 1.3, y: 14.4), control: CGPoint(x: end + 0.4, y: 14.4))
        path.addLine(to: CGPoint(x: right, y: 14.4))
        return path
    }
    private static func lip(_ rim: CGPath, right: CGFloat) -> CGPath {
        let path = CGMutablePath(); path.addPath(rim)
        path.addLine(to: CGPoint(x: right, y: 6.87))
        path.addQuadCurve(to: CGPoint(x: right - 3.3, y: 3.57), control: CGPoint(x: right, y: 3.57))
        path.addLine(to: CGPoint(x: 6.9, y: 3.57))
        path.addQuadCurve(to: CGPoint(x: 3.6, y: 6.87), control: CGPoint(x: 3.6, y: 3.57))
        path.closeSubpath()
        return path
    }

    private static func paper(_ context: CGContext, _ rect: CGRect, angle: CGFloat, pivot: CGPoint, _ content: Paper) {
        context.saveGState()
        context.translateBy(x: pivot.x, y: pivot.y); context.rotate(by: angle * .pi / 180); context.translateBy(x: -pivot.x, y: -pivot.y)
        fill(context, rounded(rect, 1.45), [(0, .white), (1, .white)])
        let inner = rect.insetBy(dx: 0.9, dy: 0.9)
        switch content {
        case .picture(let image):
            // 铺满，多出来的裁掉；竖长的文稿留上半截，标题在那里。
            let scale = max(inner.width / max(1, image.size.width), inner.height / max(1, image.size.height))
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            context.addPath(rounded(inner, 0.7)); context.clip()
            image.draw(in: CGRect(x: inner.midX - size.width / 2, y: inner.maxY - size.height, width: size.width, height: size.height))
        case .icon(let image):
            // 下半截被篮沿挡住，图标往上靠。
            let side = min(inner.width, inner.height) * 0.72
            image.draw(in: CGRect(x: inner.midX - side / 2, y: inner.maxY - side - 0.6, width: side, height: side))
        case .lines:
            for (index, width) in [7, 10, 9, 10].enumerated() {
                context.setFillColor(rgb(index == 0 ? 0x6E727C : 0xB9BCC4).cgColor)
                context.fill(CGRect(x: rect.minX + 2, y: rect.maxY - 3.7 - (index == 0 ? 0 : 0.5 + 1.9 * CGFloat(index)), width: CGFloat(width), height: index == 0 ? 1.1 : 0.8))
            }
        }
        context.restoreGState()
    }
}

// MARK: - 快捷指令按钮

extension DockWidgetTile {
    /// 按钮能选的颜色：上浅下浓。
    static let lamps: [(name: String, light: NSColor, deep: NSColor)] = [
        ("蓝", rgb(0x5CC3FF), rgb(0x1B86F5)), ("紫", rgb(0xAC92FF), rgb(0x6C48EE)), ("红", rgb(0xFF8A7A), rgb(0xF0403C)),
        ("橙", rgb(0xFFC653), rgb(0xFB8C0C)), ("绿", rgb(0x6FE08F), rgb(0x22B25A)), ("粉", rgb(0xFF92C2), rgb(0xF0408E)),
    ]
    /// 一个按钮；color 是颜色表里的序号，nil 为还没设。lit 是正在运行，整块亮起来。
    struct Key { var symbol: String, name: String, color: Int?, lit = false }

    /// 一个白框里并排几个按钮，上面图标、下面名字。
    static func keys(in rect: CGRect, _ keys: [Key]) {
        let dark = DockWidgetDrawing.isDark
        draw(in: rect) { context in
            let outer = CGRect(x: face.minX, y: face.minY, width: rect.width * canvas / rect.height - face.minX * 2, height: face.height), gap: CGFloat = 1.7
            frame(context, outer, dark: dark)
            let width = (outer.width - gap * CGFloat(keys.count + 1)) / CGFloat(max(1, keys.count))
            for (index, key) in keys.enumerated() {
                let cell = CGRect(x: outer.minX + gap + CGFloat(index) * (width + gap), y: outer.minY + gap, width: width, height: outer.height - gap * 2)
                let lamp = key.color.map { lamps[max(0, $0) % lamps.count] }
                var icon = faint(dark: dark), ink = faint(dark: dark)
                context.saveGState()
                context.addPath(rounded(cell, 7.1)); context.clip()
                if let lamp {
                    if key.lit {
                        gradient(context, [(0, lamp.light), (1, lamp.deep)], from: cell.maxY, to: cell.minY); icon = .white; ink = .white
                    } else {
                        context.setFillColor((dark ? lamp.deep.withAlphaComponent(0.38) : lamp.deep.blended(withFraction: 0.87, of: .white) ?? lamp.deep).cgColor); context.fill(cell)
                        icon = dark ? lamp.light : lamp.deep; ink = dark ? .white : lamp.deep.blended(withFraction: 0.5, of: .black) ?? lamp.deep
                    }
                } else { context.setFillColor(rgb(dark ? 0xFFFFFF : 0x17191F, 0.07).cgColor); context.fill(cell) }
                context.restoreGState()
                glyph(context, key.symbol, 10.4, CGPoint(x: cell.midX, y: 22.6), icon)
                text(context, key.name, 5.4, .bold, ink, x: cell.midX, y: 9.3, anchor: 0.5, limit: width - 3)
            }
        }
    }
}
