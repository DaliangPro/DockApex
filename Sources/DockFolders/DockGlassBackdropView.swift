import AppKit
import QuartzCore

/// 应用栏的玻璃背景，按原生 Dock 的实测构成自建，只依赖 AppKit 与 QuartzCore；深浅色各一套参数，随视图自己的外观切换。
/// 浅色（12-19 垫图卡实测原生）：面不模糊，只做一次线性色调映射；上下缘有一圈相加的亮边，左右半高处没有；
/// 左右边缘贴着一条约一像素的暗线（灰底上可见，黑底上看不出）；玻璃外没有投影。
/// 深色（12-19 垫图卡实测原生）：面同样不模糊，但亮度走一条压缩高光的曲线；亮边改为普通叠加一层浅灰；暗线更深。
/// 边缘折射（12-19 垫渐变图卡实测原生，深浅色同一条曲线）：边缘约 12 点宽的一圈显示的是沿法线向内更深处的画面，
/// 最外一像素取约 20 点深处，向内按二次曲线衰减到零。
/// 自下而上：背景层（系统背景层加滤镜，先折射、再色调映射）、亮边层（预渲染九宫格图）、暗边层（同尺寸九宫格图，普通合成）。
/// 尺寸变化只改图层外框（含折射用的形状图层），不重画、不重建滤镜；切换深浅色只换色调滤镜、两张图和亮边的合成方式。
/// 右键菜单从上沿长出来时（growth），同一个背景层改用几块形状拼成的遮罩，亮边、暗线、折射也沿新轮廓走，
/// 看上去始终是一整块；没有长出时与原来完全一样。
@MainActor
final class DockGlassBackdropView: NSView {
    /// 私有背景层与深浅色用到的滤镜（颜色矩阵、亮度曲线）是否可用；不可用时调用方应改用系统玻璃。
    static let isSupported: Bool = {
        guard let backdropType = NSClassFromString("CABackdropLayer") as? CALayer.Type,
              backdropType.instancesRespond(to: NSSelectorFromString("setWindowServerAware:")),
              let filterType = NSClassFromString("CAFilter") as AnyObject?,
              filterType.responds(to: NSSelectorFromString("filterWithType:")),
              filterType.responds(to: NSSelectorFromString("filterTypes")),
              let types = filterType.perform(NSSelectorFromString("filterTypes"))?.takeUnretainedValue() as? [String] else { return false }
        return types.contains("colorMatrix") && types.contains("luminanceCurveMap")
    }()

    /// 自建玻璃是否用于界面（与应用栏同一条件）。
    static var isPreferred: Bool { if #available(macOS 26.0, *) { return isSupported }; return false }

    /// 上面要放文字的独立面板：再加一层只调亮度的处理，与从应用栏长出的部分相同。
    var isToned = false {
        didSet {
            guard isToned != oldValue else { return }
            if isToned {
                let layer = (NSClassFromString("CABackdropLayer") as? CALayer.Type ?? CALayer.self).init()
                layer.setValue(true, forKey: "windowServerAware")
                layer.cornerCurve = .continuous; layer.masksToBounds = true; layer.actions = still
                self.layer?.insertSublayer(layer, above: backdropHolder)
                toneLayer = layer
            } else { toneLayer?.removeFromSuperlayer(); toneLayer = nil }
            applyStyle()
        }
    }
    private var toneLayer: CALayer?
    /// 浮在窗口正上方的大面板（⌥Tab）：后面常是一整页字，再柔焦并铺一层中性底，标题才看得清。应用栏长出的面板不用。
    var isFrosted = false {
        didSet {
            guard isFrosted != oldValue else { return }
            isToned = isToned || isFrosted
            applyStyle()
        }
    }

    var cornerRadius: CGFloat = 13 { didSet { if oldValue != cornerRadius { configure() } } }

    private let backdropLayer: CALayer
    /// 长出时的遮罩挂在这一层，不能直接挂在背景层上：折射滤镜和遮罩同在一层时，系统按窗口原点算范围，
    /// 应用栏宽度以外的部分丢掉上色和折射，玻璃上出现一条竖线（12-22 深色实测）。
    private let backdropHolder = CALayer()
    private let rimLayer = CALayer()
    private let darkLayer = CALayer()
    private var style = DockGlassStyle.light
    /// 上沿长出的那一块；nil 时就是平常的应用栏。
    var growth: DockGlassGrowth? { didSet { if oldValue != growth { placeLayers() } } }
    private lazy var grown = DockGlassGrownLayers(actions: still)
    /// 收到底时上沿的一下弹动；nil 时没有。
    var dent: DockGlassDent? { didSet { if oldValue != dent { placeLayers() } } }
    private lazy var dented = DockGlassDentLayers(actions: still)
    private let still: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "contents": NSNull(), "transform": NSNull(),
                                             "contentsScale": NSNull(), "contentsCenter": NSNull(), "cornerRadius": NSNull(),
                                             "hidden": NSNull(), "opacity": NSNull(), "mask": NSNull(), "sublayers": NSNull(), "path": NSNull()]
    /// 折射用的形状与滤镜；系统缺这些私有类或滤镜时为 nil，玻璃照常显示、只是没有折射。
    private let refraction = DockGlassRefraction.make()

    override init(frame frameRect: NSRect) {
        let type = NSClassFromString("CABackdropLayer") as? CALayer.Type ?? CALayer.self
        backdropLayer = type.init()
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        let root = CALayer()
        root.masksToBounds = false
        layer = root
        backdropLayer.setValue(true, forKey: "windowServerAware")
        backdropLayer.cornerCurve = .continuous
        backdropLayer.masksToBounds = true
        rimLayer.contentsGravity = .resize; darkLayer.contentsGravity = .resize
        backdropLayer.actions = still; backdropHolder.actions = still; rimLayer.actions = still; darkLayer.actions = still
        if let refraction { backdropLayer.addSublayer(refraction.shape) }
        backdropHolder.addSublayer(backdropLayer)
        root.addSublayer(backdropHolder)
        root.addSublayer(rimLayer)
        root.addSublayer(darkLayer)
        style = currentStyle
        applyStyle()
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeLayers()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        configure()
    }

    /// 菜单栏随壁纸变外观时这里也会被通知；深浅没变就不动。
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let next = currentStyle
        guard next.name != style.name else { return }
        style = next
        applyStyle()
    }

    private var currentStyle: DockGlassStyle {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }

    private var scale: CGFloat { window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2 }

    private func applyStyle() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdropLayer.filters = (refraction.map { [$0.filter] } ?? []) + style.faceFilters()
        toneLayer?.filters = (isFrosted ? DockGlassStyle.blur(9) : []) + style.menuToneFilters()
        if isFrosted, let toneLayer {
            // 底色画在柔焦层里面，跟着同一个圆角裁。
            let tint = toneLayer.sublayers?.first ?? CALayer()
            if tint.superlayer == nil { tint.actions = still; toneLayer.addSublayer(tint) }
            tint.backgroundColor = style.name == "dark" ? CGColor(gray: 0.13, alpha: 0.5) : CGColor(gray: 0.96, alpha: 0.5)
            tint.frame = toneLayer.bounds
        }
        // 浅色亮边相加合成（黑底和灰底上增量相同）；深色亮边是普通叠加。
        rimLayer.compositingFilter = style.rimColor == nil ? "plusL" : nil
        CATransaction.commit()
        grownStyle = nil
        configure()
    }

    /// 圆角、像素密度或深浅变了才换两张图（同一参数的图全进程共用）。
    private func configure() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        backdropLayer.cornerRadius = cornerRadius; toneLayer?.cornerRadius = cornerRadius
        // 折射形状的圆角比裁切圆角大半点：12-19 垫渐变图卡比圆角里的折射，裁切 14 点时形状取 14.5 最接近原生（14 和 15 都偏得多）。
        refraction?.element.cornerRadius = cornerRadius + 0.5
        let rim = DockGlassRim.image(style: style, cornerRadius: cornerRadius, scale: scale)
        rimLayer.contents = rim.light; darkLayer.contents = rim.dark
        for layer in [rimLayer, darkLayer] { layer.contentsScale = scale; layer.contentsCenter = rim.center }
        CATransaction.commit()
        placeLayers()
    }

    private func placeLayers() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // 亮边图向外多出一点，放边缘外侧的暗线。
        rimLayer.frame = bounds.insetBy(dx: -DockGlassRim.margin, dy: -DockGlassRim.margin)
        darkLayer.frame = rimLayer.frame
        toneLayer?.frame = bounds
        if isFrosted { toneLayer?.sublayers?.first?.frame = CGRect(origin: .zero, size: bounds.size) }
        guard let growth, growth.height > 0.5 else {
            if let dent, abs(dent.depth) > 0.02 { placeDent(dent); return }
            backdropHolder.frame = bounds; backdropLayer.frame = bounds
            refraction?.place(in: bounds)
            if backdropHolder.mask != nil {
                backdropHolder.mask = nil; backdropLayer.cornerRadius = cornerRadius
                rimLayer.mask = nil; darkLayer.mask = nil
                refraction?.setGrown(false)
                grown.setHidden(true); dented.rim.isHidden = true
            }
            return
        }
        prepareGrown()
        let shape = DockGlassGrownShape(bar: bounds, growth: growth)
        rimLayer.frame = shape.bar.insetBy(dx: -DockGlassRim.margin, dy: -DockGlassRim.margin)
        darkLayer.frame = rimLayer.frame
        backdropHolder.frame = shape.extent
        backdropLayer.frame = CGRect(origin: .zero, size: shape.extent.size)
        grown.place(shape, barRadius: cornerRadius, scale: scale)
        refraction?.place(shape, barRadius: cornerRadius)
    }

    /// 第一次长出、或深浅与像素密度变了，才换图和滤镜。
    private var grownStyle: String?
    private func prepareGrown() {
        let key = "\(style.name)@\(scale)"
        if grownStyle != key {
            grownStyle = key
            grown.install(in: layer!, above: backdropHolder)
            grown.apply(style: style, scale: scale)
        }
        guard backdropHolder.mask !== grown.mask else { return }
        dented.rim.isHidden = true
        backdropHolder.mask = grown.mask; backdropLayer.cornerRadius = 0
        rimLayer.mask = grown.rimMask; darkLayer.mask = grown.darkMask
        refraction?.setGrown(true)
        grown.setHidden(false)
    }

    private func placeDent(_ dent: DockGlassDent) {
        if backdropHolder.mask !== dented.mask {
            grown.setHidden(true)
            if dented.rim.superlayer == nil { layer?.insertSublayer(dented.rim, above: rimLayer) }
            backdropHolder.mask = dented.mask; backdropLayer.cornerRadius = 0
            rimLayer.mask = dented.rimMask; darkLayer.mask = nil
            refraction?.setGrown(true)
            dented.rim.isHidden = false
        }
        let extent = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height + DockGlassDentLayers.rise)
        backdropHolder.frame = extent; backdropLayer.frame = CGRect(origin: .zero, size: extent.size)
        dented.rim.compositingFilter = rimLayer.compositingFilter
        dented.place(dent, bar: bounds, extent: extent, cornerRadius: cornerRadius, style: style, scale: scale)
        refraction?.place(dent, bar: bounds, extent: extent)
    }

    /// 提前备好长出用的图和图层，第一次右键不用现做。
    func warmUpGrowth() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        prepareGrown()
        CATransaction.commit()
        placeLayers()
    }
}

/// 从应用栏上沿长出的一块，用玻璃视图自己的坐标：左右边与高出上沿的高度。
struct DockGlassGrowth: Equatable {
    var minX: CGFloat
    var maxX: CGFloat
    var height: CGFloat
    /// 亮度处理从应用栏上沿起多高显完：面板最下面一行就是小字，要比菜单显得快。
    var toneSpan: CGFloat = 100
    /// 刚长出来时，贴着应用栏的腰比上半截窄多少；停稳后为零。
    var waistLeft: CGFloat = 0
    var waistRight: CGFloat = 0
    /// 菜单旁边展开了子项：height 只是子项那一段的高度，菜单本身从这一段里再高出一截。nil 时整块一样高。
    var tower: Tower?
    struct Tower: Equatable {
        var minX: CGFloat
        var maxX: CGFloat
        var height: CGFloat
        /// 子项在右边。
        var opensRight: Bool
    }
}

/// 某一刻的轮廓：长出那块的外框与圆角、两侧圆肩的大小。
struct DockGlassGrownShape {
    static let topRadius: CGFloat = 20
    static let shoulderRadius: CGFloat = 24
    /// 应用栏一个角的弧线占多高（圆角 13.4 点，连续曲率约延伸到 1.6 倍）。
    static let barCorner: CGFloat = 21.5
    static let barRadius: CGFloat = 13.4
    /// 应用栏的外框。两端的图标：内容正对图标、会伸出端头，这时应用栏的玻璃跟着加宽到同一条线，侧边一直落到底边，连成一整块。
    let bar: CGRect
    /// 长出的一块，一直伸进应用栏，与应用栏重叠，两块并起来没有接缝。
    let column: CGRect
    let radius: CGFloat
    /// 腰的左右边：没有细腰时就是长出部分的左右边。
    let waist: ClosedRange<CGFloat>
    var hasWaist: Bool { waist.lowerBound - column.minX > 0.05 || column.maxX - waist.upperBound > 0.05 }
    /// 两侧的线从哪里开始往里收、收到哪里为止。
    var waistTop: CGFloat { max(bar.maxY + max(leftShoulder, rightShoulder), column.maxY - radius * 1.6) }
    let leftShoulder: CGFloat
    let rightShoulder: CGFloat
    let toneSpan: CGFloat
    /// 用到的全部范围。
    var extent: CGRect {
        CGRect(x: bar.minX, y: bar.minY, width: bar.width, height: max(column.maxY, tower?.maxY ?? 0) - bar.minY)
    }
    /// 两侧的内圆角（肩）：应用栏上沿与长出部分侧边之间。
    struct Joint { var point: CGPoint; var size: CGFloat }
    let joints: [Joint]
    /// 菜单本身比子项那一段高出的部分，与下面重叠，并起来没有接缝；没有时为 nil。
    let tower: CGRect?
    let towerOpensRight: Bool
    let towerRadius: CGFloat
    /// 菜单与子项那一段上沿之间的内圆弧，同时贴着菜单的圆角（或侧边）和子项的上沿，高差多小都是顺滑的一条线。
    let step: Step
    struct Step {
        /// 圆弧的圆心与半径。
        var center = CGPoint.zero, radius: CGFloat = 0
        /// 与菜单相接的点，和那里指向玻璃外的方向。
        var start = CGPoint.zero, normal = CGVector(dx: 1, dy: 0)
        var opensRight = true
        /// 与子项上沿相接的点。
        var end: CGPoint { CGPoint(x: center.x, y: center.y - radius) }

        /// 补在台阶里的那一小块，往两边玻璃里各多盖一点，不留缝。
        func path(dy: CGFloat = 0) -> CGPath {
            let path = CGMutablePath(), side: CGFloat = opensRight ? 1 : -1
            guard radius > 0.5 else { return path }
            path.move(to: start)
            path.addArc(center: center, radius: radius, startAngle: atan2(-normal.dy, -normal.dx), endAngle: -.pi / 2, clockwise: !opensRight)
            path.addLine(to: CGPoint(x: end.x, y: end.y - 2))
            path.addLine(to: CGPoint(x: start.x - side * 8, y: end.y - 2))
            path.addLine(to: CGPoint(x: start.x - side * 8, y: start.y))
            path.closeSubpath()
            var shift = CGAffineTransform(translationX: 0, y: dy)
            return path.copy(using: &shift) ?? path
        }
    }
    init(bar own: CGRect, growth: DockGlassGrowth) {
        let minX = growth.minX, maxX = growth.maxX
        let bar = CGRect(x: min(own.minX, minX), y: own.minY, width: max(own.maxX, maxX) - min(own.minX, minX), height: own.height)
        self.bar = bar; toneSpan = growth.toneSpan
        // 刚鼓起时肩和圆角都按高度收小；贴着应用栏端头时那一侧没有肩，边直接连成一条线。
        let atEnd = minX - bar.minX < 0.75 || bar.maxX - maxX < 0.75
        let shaped = growth.tower == nil && !atEnd
        // 弧线要有收进去的一倍半那么高才顺；刚冒出、还不够高时少收一点，否则两侧会折出一道平台。
        let wanted = shaped ? max(0, growth.waistLeft, growth.waistRight) : 0
        let room = min(wanted * 1.6, growth.height * 0.3), most = room / 1.6
        let inset = shaped ? (min(most, max(0, growth.waistLeft)), min(most, max(0, growth.waistRight))) : (0, 0)
        let end = max(minX + 1, maxX)
        waist = (minX + inset.0)...max(minX + inset.0 + 1, end - inset.1)
        // 有细腰时肩小一点、上角圆一点，给中间的弧线留出地方；腰撑开的同时慢慢变回平时的样子。
        let bend = min(1, max(inset.0, inset.1) / 12)
        // 贴着端头又很矮时，上角不能比应用栏自己的角还尖，否则端头冒出一个方角；另一侧的肩让出地方，落到应用栏上沿为止。
        let shoulder = min(Self.shoulderRadius, growth.height * (0.5 - 0.22 * bend), atEnd ? max(0, growth.height - 1.53 * Self.barRadius) : .infinity)
        leftShoulder = min(shoulder, max(0, minX - bar.minX - 12))
        rightShoulder = min(shoulder, max(0, bar.maxX - maxX - 12))
        radius = max(atEnd ? Self.barRadius : 0.5, min(Self.topRadius + 8 * bend, (growth.height - shoulder - room) / (1.53 + 0.07 * bend), (growth.maxX - growth.minX) / (3.1 - 0.5 * bend)))
        // 刚冒出或快收完时圆角很小，底边往上让，否则贴着端头时会把应用栏的下角盖成方的。
        let foot = min(bar.height / 2, max(0, Self.barCorner - radius * 1.6))
        column = CGRect(x: minX, y: bar.minY + foot, width: max(1, maxX - minX), height: bar.height + growth.height - foot)
        let top = bar.maxY
        joints = [Joint(point: CGPoint(x: waist.lowerBound, y: top), size: leftShoulder), Joint(point: CGPoint(x: waist.upperBound, y: top), size: rightShoulder)]
        guard let main = growth.tower, main.maxX - main.minX > 1, main.height - growth.height > 0.75 else {
            tower = nil; towerOpensRight = true; towerRadius = radius; step = Step()
            return
        }
        let corner = min(Self.topRadius, (main.maxX - main.minX) / 3.1)
        tower = CGRect(x: main.minX, y: bar.minY, width: main.maxX - main.minX, height: top + main.height - bar.minY)
        towerOpensRight = main.opensRight; towerRadius = corner
        let side: CGFloat = main.opensRight ? 1 : -1
        let edge = main.opensRight ? main.maxX : main.minX
        let reach = main.opensRight ? growth.maxX - main.maxX : main.minX - growth.minX
        // 外侧留给子项那一段自己的圆角。
        let arc = max(0, min(Self.stepRadius, reach - radius * 1.2))
        let level = top + growth.height + arc, rise = max(0, corner + arc - (main.height - growth.height))
        let run = max(0, (corner + arc) * (corner + arc) - rise * rise).squareRoot()
        let normal = CGVector(dx: side * run / (corner + arc), dy: rise / (corner + arc))
        let pivot = CGPoint(x: edge - side * corner, y: level - rise)
        step = Step(center: CGPoint(x: pivot.x + side * run, y: level), radius: arc,
                    start: CGPoint(x: pivot.x + corner * normal.dx, y: pivot.y + corner * normal.dy), normal: normal, opensRight: main.opensRight)
    }
    static let stepRadius: CGFloat = 14

    /// 很矮的一块用应用栏那么大的圆角时，上角的弧线在侧边里面多远就落到应用栏上沿；再往外是应用栏自己的上沿。
    var cornerRun: CGFloat {
        let rise = radius - (column.maxY - bar.maxY)
        return rise > 0 ? radius - (radius * radius - rise * rise).squareRoot() : 0
    }

    /// 细腰的裁切：上半截照原来的宽度，往下沿弧线收到腰，再一直伸进应用栏。dy 是换坐标时的平移。
    func waistPath(dx: CGFloat = 0, dy: CGFloat = 0) -> CGPath {
        let path = CGMutablePath(), high = waistTop, up = column.maxY + 2
        let left = waistSide(left: true), right = waistSide(left: false)
        path.move(to: CGPoint(x: column.minX - 1, y: up)); path.addLine(to: CGPoint(x: column.minX - 1, y: high))
        path.addLine(to: left.from); path.addCurve(to: left.to, control1: left.a, control2: left.b)
        path.addLine(to: CGPoint(x: left.to.x, y: bar.minY)); path.addLine(to: CGPoint(x: right.to.x, y: bar.minY))
        path.addLine(to: right.to); path.addCurve(to: right.from, control1: right.b, control2: right.a)
        path.addLine(to: CGPoint(x: column.maxX + 1, y: high)); path.addLine(to: CGPoint(x: column.maxX + 1, y: up))
        path.closeSubpath()
        var shift = CGAffineTransform(translationX: dx, y: dy)
        return path.copy(using: &shift) ?? path
    }
    /// 一侧的弧线，上下两头都是竖直的，与上半截和肩接得顺。
    private func waistSide(left: Bool) -> (from: CGPoint, a: CGPoint, b: CGPoint, to: CGPoint) {
        let x = left ? column.minX : column.maxX, neck = left ? waist.lowerBound : waist.upperBound
        let high = waistTop, low = bar.maxY + (left ? leftShoulder : rightShoulder), mid = (high + low) / 2
        return (CGPoint(x: x, y: high), CGPoint(x: x, y: mid), CGPoint(x: neck, y: mid), CGPoint(x: neck, y: low))
    }
    /// 两条弧线外侧的暗线，往外偏四分之一点。
    func waistLines() -> CGPath {
        let path = CGMutablePath()
        for left in [true, false] {
            let side = waistSide(left: left), out: CGFloat = left ? -0.25 : 0.25
            func moved(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x + out, y: point.y) }
            path.move(to: moved(side.from)); path.addCurve(to: moved(side.to), control1: moved(side.a), control2: moved(side.b))
        }
        return path
    }
    var flushLeft: Bool { column.minX - bar.minX < 0.75 }
    var flushRight: Bool { bar.maxX - column.maxX < 0.75 }
}

/// 长出那一块用到的图层：背景层的遮罩、菜单底下的模糊层、沿新轮廓的亮边与暗线。只移动和缩放，不逐帧重画。
@MainActor
final class DockGlassGrownLayers {
    let mask = CALayer(), rimMask = CALayer(), darkMask = CALayer()
    private let barMask = CALayer(), columnMask = CALayer(), leftMask = CAShapeLayer(), rightMask = CAShapeLayer()
    /// 菜单比子项那一段高出的部分，与台阶里的内圆弧。
    private let towerMask = CALayer(), stepMask = CAShapeLayer()
    private let towerRim = CALayer(), towerDark = CALayer(), towerRimMask = CALayer(), towerDarkMask = CALayer()
    private var towerRimPieces: [CALayer] = [], towerDarkPieces: [CALayer] = []
    private let stepRim = CALayer(), stepDark = CALayer()
    /// 菜单的圆角与内圆弧在相接点沿法线分开，各画各的亮边。
    private let towerCorners = [CALayer(), CALayer()], towerWedges = [CAShapeLayer(), CAShapeLayer()], stepWedges = [CAShapeLayer(), CAShapeLayer()]
    private var rimPieces: [CALayer] = [], darkPieces: [CALayer] = []
    /// 菜单与应用栏是同一块玻璃（同一个背景层、同样的色调和折射，不模糊），这里只补两处：
    /// mirror 让相接处接着应用栏的画面，不露出停在应用栏上沿的窗口下边；tone 收住过亮或过暗的地方，文字看得清。
    private let mirror: DockGlassGrownOverlay, tone: DockGlassGrownOverlay
    private let columnRim = CALayer(), columnDark = CALayer()
    /// 细腰的裁切与两侧的暗线，只在刚长出时用。
    private let waistMask = CAShapeLayer(), waistDark = CAShapeLayer()
    private let columnRimMask = CALayer(), columnDarkMask = CALayer()
    private var columnRimPieces: [CALayer] = [], columnDarkPieces: [CALayer] = []
    private let leftRim = CALayer(), leftDark = CALayer(), rightRim = CALayer(), rightDark = CALayer()
    private let still: [String: CAAction]
    private var visible: [CALayer] { [waistDark, mirror.layer, tone.layer, columnRim, columnDark, leftRim, leftDark, rightRim, rightDark, towerRim, towerDark, stepRim, stepDark] }

    init(actions: [String: CAAction]) {
        still = actions
        mirror = DockGlassGrownOverlay(.mirror, actions: actions); tone = DockGlassGrownOverlay(.tone, actions: actions)
        func opaque(in parent: CALayer) -> CALayer {
            let layer = CALayer(); layer.backgroundColor = CGColor(gray: 0, alpha: 1); layer.actions = actions
            parent.addSublayer(layer); return layer
        }
        for layer in [barMask, columnMask, towerMask] {
            layer.backgroundColor = CGColor(gray: 0, alpha: 1); layer.cornerCurve = .continuous; mask.addSublayer(layer)
        }
        for (layer, flip) in [(leftMask, false), (rightMask, true)] {
            layer.path = Self.shoulderPath(flipped: flip); layer.fillColor = CGColor(gray: 0, alpha: 1)
            layer.anchorPoint = CGPoint(x: flip ? 0 : 1, y: 0)
            layer.bounds = CGRect(x: 0, y: 0, width: DockGlassGrownShape.shoulderRadius, height: DockGlassGrownShape.shoulderRadius)
            mask.addSublayer(layer)
        }
        waistMask.fillColor = CGColor(gray: 0, alpha: 1); waistMask.actions = actions
        waistDark.fillColor = nil; waistDark.lineWidth = 0.5; waistDark.actions = actions
        rimPieces = (0..<3).map { _ in opaque(in: rimMask) }; darkPieces = (0..<3).map { _ in opaque(in: darkMask) }
        columnRimPieces = (0..<4).map { _ in opaque(in: columnRimMask) }; columnDarkPieces = (0..<4).map { _ in opaque(in: columnDarkMask) }
        towerRimPieces = [opaque(in: towerRimMask)]; towerDarkPieces = [opaque(in: towerDarkMask)]
        towerRim.mask = towerRimMask; towerDark.mask = towerDarkMask
        for (i, holder) in [towerRimMask, towerDarkMask].enumerated() {
            towerCorners[i].masksToBounds = true; towerCorners[i].addSublayer(towerWedges[i]); holder.addSublayer(towerCorners[i])
        }
        stepRim.mask = stepWedges[0]; stepDark.mask = stepWedges[1]
        mask.addSublayer(stepMask)
        for layer in [stepMask] + towerWedges + stepWedges { layer.fillColor = CGColor(gray: 0, alpha: 1) }
        columnRim.mask = columnRimMask; columnDark.mask = columnDarkMask
        for layer in [mask, rimMask, darkMask, barMask, columnMask, leftMask, rightMask, columnRimMask, columnDarkMask, towerMask, towerRimMask, towerDarkMask, stepMask] + towerCorners + towerWedges + stepWedges + visible { layer.actions = actions }
        setHidden(true)
    }

    func setHidden(_ hidden: Bool) { for layer in visible { layer.isHidden = hidden } }

    func install(in root: CALayer, above backdrop: CALayer) {
        guard mirror.layer.superlayer == nil else { return }
        root.insertSublayer(mirror.layer, above: backdrop)
        root.insertSublayer(tone.layer, above: mirror.layer)
        for layer in [columnRim, leftRim, rightRim, towerRim, stepRim, columnDark, leftDark, rightDark, towerDark, stepDark, waistDark] { root.addSublayer(layer) }
    }

    func apply(style: DockGlassStyle, scale: CGFloat) {
        tone.layer.filters = style.menuToneFilters()
        waistDark.strokeColor = CGColor(gray: 0, alpha: style.sideLine)
        let column = DockGlassRim.image(style: style, cornerRadius: DockGlassGrownShape.topRadius, scale: scale)
        for layer in [columnRim, towerRim] { layer.contents = column.light }
        for layer in [columnDark, towerDark] { layer.contents = column.dark }
        for layer in [columnRim, columnDark, towerRim, towerDark] { layer.contentsGravity = .resize; layer.contentsCenter = column.center }
        let shoulder = DockGlassRim.shoulder(style: style, radius: DockGlassGrownShape.shoulderRadius, scale: scale)
        let step = DockGlassRim.shoulder(style: style, radius: DockGlassGrownShape.stepRadius, scale: scale)
        for (layer, image, radius) in [(leftRim, shoulder.light, DockGlassGrownShape.shoulderRadius), (leftDark, shoulder.dark, DockGlassGrownShape.shoulderRadius),
                                       (rightRim, shoulder.light, DockGlassGrownShape.shoulderRadius), (rightDark, shoulder.dark, DockGlassGrownShape.shoulderRadius),
                                       (stepRim, step.light, DockGlassGrownShape.stepRadius), (stepDark, step.dark, DockGlassGrownShape.stepRadius)] {
            layer.contents = image; layer.contentsScale = scale
            layer.bounds = CGRect(x: 0, y: 0, width: DockGlassRim.shoulderSide(radius), height: DockGlassRim.shoulderSide(radius))
            // 锚点放在长出那块的侧边与应用栏上沿的交点，缩小时朝这个点收。
            let inset = DockGlassRim.shoulderDepth / layer.bounds.width
            layer.anchorPoint = CGPoint(x: 1 - inset, y: inset)
        }
        for layer in [columnRim, leftRim, rightRim, towerRim, stepRim] { layer.compositingFilter = style.rimColor == nil ? "plusL" : nil }
    }

    func place(_ shape: DockGlassGrownShape, barRadius: CGFloat, scale: CGFloat) {
        let bar = shape.bar, column = shape.column, top = bar.maxY, margin = DockGlassRim.margin
        // 遮罩里的坐标与玻璃视图相同。
        mask.frame = CGRect(origin: .zero, size: shape.extent.size); mask.bounds.origin = shape.extent.origin
        barMask.frame = bar; barMask.cornerRadius = barRadius
        columnMask.frame = column; columnMask.cornerRadius = shape.radius
        waistDark.isHidden = !shape.hasWaist
        if shape.hasWaist {
            waistMask.frame = CGRect(origin: .zero, size: column.size)
            waistMask.path = shape.waistPath(dx: -column.minX, dy: -column.minY)
            if columnMask.mask !== waistMask { columnMask.mask = waistMask }
            waistDark.path = shape.waistLines()
        } else if columnMask.mask != nil { columnMask.mask = nil }
        for (layer, joint) in zip([leftMask, rightMask], shape.joints) {
            layer.isHidden = joint.size < 0.5
            layer.position = joint.point
            let k = joint.size / DockGlassGrownShape.shoulderRadius
            layer.transform = CATransform3DMakeScale(k, k, 1)
        }
        // 应用栏自己的亮边：上沿从左肩到右肩这一段让开；贴着端头时那一角也让给直边。
        let outer = bar.insetBy(dx: -margin, dy: -margin), corner = barRadius * 1.6 + 1
        let left = shape.flushLeft ? outer.minX : shape.waist.lowerBound - shape.leftShoulder + shape.cornerRun
        let right = shape.flushRight ? outer.maxX : shape.waist.upperBound + shape.rightShoulder - shape.cornerRun
        for pieces in [rimPieces, darkPieces] {
            let y = bar.maxY - corner
            // 遮罩的坐标是亮边层自己的（原点在外扩后的左下角）。
            pieces[0].frame = CGRect(x: 0, y: 0, width: outer.width, height: y - outer.minY)
            pieces[1].frame = CGRect(x: 0, y: y - outer.minY, width: max(0, left - outer.minX), height: outer.maxY - y)
            pieces[2].frame = CGRect(x: right - outer.minX, y: y - outer.minY, width: max(0, outer.maxX - right), height: outer.maxY - y)
        }
        rimMask.frame = CGRect(origin: .zero, size: outer.size); darkMask.frame = rimMask.frame
        // 长出那块的亮边：整圈九宫格往下多伸一截，只露出肩以上的部分；贴着端头的一侧一直露到应用栏的直边。
        let ring = column.insetBy(dx: -margin, dy: -margin)
        for (layer, holder, pieces) in [(columnRim, columnRimMask, columnRimPieces), (columnDark, columnDarkMask, columnDarkPieces)] {
            layer.frame = ring; layer.contentsScale = scale * DockGlassGrownShape.topRadius / shape.radius
            holder.frame = CGRect(origin: .zero, size: ring.size)
            let low = shape.hasWaist ? [shape.waistTop, shape.waistTop]
                : [shape.flushLeft ? top - corner : top + shape.leftShoulder, shape.flushRight ? top - corner : top + shape.rightShoulder]
            var shown = (0..<2).map { i in CGRect(x: i == 0 ? 0 : ring.width / 2, y: low[i] - ring.minY, width: ring.width / 2, height: max(0, ring.maxY - low[i])) }
            // 菜单高出的那一截盖住的地方，这一圈的上沿和圆角让开。
            shown += [.zero, .zero]
            if shape.tower != nil {
                let cut = shape.step.end.y - shape.radius * 1.6 - 1 - ring.minY
                let edge = shape.step.end.x - ring.minX
                for i in 0..<2 {
                    let whole = shown[i]
                    shown[i] = whole.intersection(CGRect(x: 0, y: 0, width: ring.width, height: max(0, cut)))
                    let side = shape.towerOpensRight ? CGRect(x: edge, y: cut, width: max(0, ring.width - edge), height: ring.height)
                        : CGRect(x: 0, y: cut, width: max(0, edge), height: ring.height)
                    shown[i + 2] = whole.intersection(side)
                }
            }
            for (piece, rect) in zip(pieces, shown) { piece.frame = rect.isNull ? .zero : rect }
        }
        placeTower(shape, scale: scale)
        for (rim, dark, joint, flip) in [(leftRim, leftDark, shape.joints[0], CGFloat(1)), (rightRim, rightDark, shape.joints[1], CGFloat(-1))] {
            let k = joint.size / DockGlassGrownShape.shoulderRadius
            for layer in [rim, dark] {
                layer.isHidden = joint.size < 0.5
                layer.position = joint.point
                layer.transform = CATransform3DMakeScale(k * flip, k, 1)
            }
        }
        mirror.place(shape); tone.place(shape)
    }

    private func placeTower(_ shape: DockGlassGrownShape, scale: CGFloat) {
        let margin = DockGlassRim.margin, step = shape.step, k = step.radius / DockGlassGrownShape.stepRadius
        towerMask.isHidden = shape.tower == nil; stepMask.isHidden = shape.tower == nil
        for layer in [stepRim, stepDark] { layer.isHidden = shape.tower == nil || step.radius < 0.5 }
        towerRim.isHidden = shape.tower == nil; towerDark.isHidden = shape.tower == nil
        guard let tower = shape.tower else { return }
        towerMask.frame = tower; towerMask.cornerRadius = shape.towerRadius
        stepMask.path = step.path()
        let side: CGFloat = step.opensRight ? 1 : -1
        // 图里圆心在左上，朝右展开时镜像。
        let r = DockGlassGrownShape.stepRadius, way = CGVector(dx: abs(step.normal.dx), dy: -step.normal.dy)
        let meet = CGPoint(x: r * way.dx, y: DockGlassRim.shoulderDepth + r + r * way.dy)
        let lower = Self.wedge(at: meet, along: way, inward: 40, outward: 40, toward: CGVector(dx: way.dy, dy: -way.dx))
        for (layer, wedge) in zip([stepRim, stepDark], stepWedges) {
            layer.position = CGPoint(x: step.center.x - side * step.radius, y: step.end.y)
            layer.transform = CATransform3DMakeScale(-side * k, k, 1)
            wedge.path = lower
        }
        let ring = tower.insetBy(dx: -margin, dy: -margin)
        // 外侧接着下面那一圈的直边，里侧从内圆弧以上露出。
        let outer = step.end.y - shape.radius * 1.6 - 1 - ring.minY
        let half = CGRect(x: step.opensRight ? ring.width / 2 : 0, y: 0, width: ring.width / 2, height: ring.height)
        let upper = Self.wedge(at: CGPoint(x: step.start.x - ring.minX - half.minX, y: step.start.y - ring.minY), along: step.normal,
                               inward: ring.width, outward: 4, toward: CGVector(dx: -side * step.normal.dy, dy: abs(step.normal.dx)))
        for (i, (layer, holder, pieces)) in [(towerRim, towerRimMask, towerRimPieces), (towerDark, towerDarkMask, towerDarkPieces)].enumerated() {
            layer.frame = ring; layer.contentsScale = scale * DockGlassGrownShape.topRadius / shape.towerRadius
            holder.frame = CGRect(origin: .zero, size: ring.size)
            pieces[0].frame = CGRect(x: ring.width / 2 - half.minX, y: outer, width: ring.width / 2, height: max(0, ring.height - outer))
            towerCorners[i].frame = half; towerWedges[i].path = upper
        }
    }

    /// 过一点、沿某个方向的直线一侧的一大块。
    private static func wedge(at point: CGPoint, along way: CGVector, inward: CGFloat, outward: CGFloat, toward: CGVector) -> CGPath {
        let path = CGMutablePath(), reach: CGFloat = 1000
        let a = CGPoint(x: point.x - way.dx * inward, y: point.y - way.dy * inward), b = CGPoint(x: point.x + way.dx * outward, y: point.y + way.dy * outward)
        path.addLines(between: [a, b, CGPoint(x: b.x + toward.dx * reach, y: b.y + toward.dy * reach), CGPoint(x: a.x + toward.dx * reach, y: a.y + toward.dy * reach)])
        path.closeSubpath()
        return path
    }

    /// 肩：方块减去四分之一圆，向下和向里各多盖 1 点，与另两块之间不留缝。
    static func shoulderPath(flipped: Bool) -> CGPath {
        let r = DockGlassGrownShape.shoulderRadius, path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: -1)); path.addLine(to: CGPoint(x: r + 1, y: -1)); path.addLine(to: CGPoint(x: r + 1, y: r))
        path.addLine(to: CGPoint(x: r, y: r))
        path.addArc(center: CGPoint(x: 0, y: r), radius: r, startAngle: 0, endAngle: -.pi / 2, clockwise: true)
        path.closeSubpath()
        guard flipped else { return path }
        var mirror = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: r, ty: 0)
        return path.copy(using: &mirror) ?? path
    }
}

/// 收到底时上沿弹动用的图层：背景层的遮罩，和跟着上沿弯的那一段亮边。弹完就撤，平时不参与。
@MainActor
final class DockGlassDentLayers {
    /// 往上最多高出多少，图层多留的地方。
    static let rise: CGFloat = 4
    /// 往下多深以内归这一段画：凹得最深时亮边的尾巴也在里面。
    private static let reach: CGFloat = 16
    let mask = CALayer(), rimMask = CALayer(), rim = CALayer()
    private let bar = CALayer(), cut = CAShapeLayer(), bump = CAShapeLayer()
    private let pieces = [CALayer(), CALayer(), CALayer()]

    init(actions: [String: CAAction]) {
        for layer in [mask, rimMask, rim, bar, cut, bump] + pieces { layer.actions = actions }
        bar.backgroundColor = CGColor(gray: 0, alpha: 1); bar.cornerCurve = .continuous
        cut.fillColor = CGColor(gray: 0, alpha: 1); bump.fillColor = CGColor(gray: 0, alpha: 1)
        bar.mask = cut; mask.addSublayer(bar); mask.addSublayer(bump)
        for piece in pieces { piece.backgroundColor = CGColor(gray: 0, alpha: 1); rimMask.addSublayer(piece) }
        rim.isHidden = true
    }

    func place(_ dent: DockGlassDent, bar area: CGRect, extent: CGRect, cornerRadius: CGFloat, style: DockGlassStyle, scale: CGFloat) {
        let top = area.maxY
        // 两头落在整像素上，与平时的亮边接得上。
        let minX = ((dent.center - dent.halfWidth) * scale).rounded(.down) / scale, maxX = ((dent.center + dent.halfWidth) * scale).rounded(.up) / scale
        mask.frame = extent; bar.frame = area; bar.cornerRadius = cornerRadius
        cut.frame = area
        let line = CGMutablePath(), hill = CGMutablePath()
        line.move(to: CGPoint(x: area.minX - 1, y: area.minY - 1)); line.addLine(to: CGPoint(x: area.minX - 1, y: top))
        hill.move(to: CGPoint(x: minX, y: top - 1))
        for i in 0...64 {
            let x = minX + (maxX - minX) * CGFloat(i) / 64, y = top - dent.offset(at: x)
            line.addLine(to: CGPoint(x: x, y: min(top, y))); hill.addLine(to: CGPoint(x: x, y: max(top - 1, y)))
        }
        line.addLine(to: CGPoint(x: area.maxX + 1, y: top)); line.addLine(to: CGPoint(x: area.maxX + 1, y: area.minY - 1)); line.closeSubpath()
        hill.addLine(to: CGPoint(x: maxX, y: top - 1)); hill.closeSubpath()
        cut.path = line; bump.isHidden = dent.depth >= 0; bump.path = hill
        // 平时的亮边让开这一段。
        let margin = DockGlassRim.margin, outer = area.insetBy(dx: -margin, dy: -margin), low = top - Self.reach
        rimMask.frame = CGRect(origin: .zero, size: outer.size)
        pieces[0].frame = CGRect(x: 0, y: 0, width: outer.width, height: low - outer.minY)
        pieces[1].frame = CGRect(x: 0, y: low - outer.minY, width: minX - outer.minX, height: outer.maxY - low)
        pieces[2].frame = CGRect(x: maxX - outer.minX, y: low - outer.minY, width: outer.maxX - maxX, height: outer.maxY - low)
        rim.frame = CGRect(x: minX, y: low, width: maxX - minX, height: Self.reach + Self.rise)
        rim.contentsScale = scale
        let columns = Int(((maxX - minX) * scale).rounded())
        rim.contents = DockGlassRim.edge(style: style, edges: (0..<columns).map { Double((Self.rise + dent.offset(at: minX + (CGFloat($0) + 0.5) / scale)) * scale) },
                                         height: Int(((Self.reach + Self.rise) * scale).rounded()),
                                         squash: min(1, Double(outer.height * scale) / Double(DockGlassRim.quarter(cornerRadius: cornerRadius, scale: scale) * 2)), scale: scale)
    }
}

/// 盖在长出部分上的一层，形状与玻璃相同，贴着应用栏上沿渐隐或渐显，看不出分界。
/// mirror：应用栏玻璃以上沿为镜面翻上去，先整段盖住再化开；取的是已经上过色的玻璃，不再重复上色。
/// tone：对下面已画好的玻璃只调亮度，往上慢慢显出（菜单 100 点、面板 36 点），不模糊、不加底色。
@MainActor
final class DockGlassGrownOverlay {
    enum Kind { case mirror, tone }
    let layer: CALayer
    private let kind: Kind
    private let source: CALayer
    private let fade = CAGradientLayer()
    private let clip = CALayer(), column = CALayer(), left = CAShapeLayer(), right = CAShapeLayer()
    private let tower = CALayer(), step = CAShapeLayer(), waist = CAShapeLayer()

    init(_ kind: Kind, actions: [String: CAAction]) {
        self.kind = kind
        source = (NSClassFromString("CABackdropLayer") as? CALayer.Type ?? CALayer.self).init()
        source.setValue(true, forKey: "windowServerAware")
        if kind == .mirror {
            let replicator = CAReplicatorLayer()
            replicator.addSublayer(source); replicator.instanceCount = 2
            layer = replicator
        } else { layer = source }
        clip.masksToBounds = true
        for part in [column, tower] {
            part.backgroundColor = CGColor(gray: 0, alpha: 1); part.cornerCurve = .continuous
            clip.addSublayer(part)
        }
        let gradient = actions.merging(["colors": NSNull(), "locations": NSNull(), "startPoint": NSNull(), "endPoint": NSNull()]) { first, _ in first }
        for (shoulder, flip) in [(left, false), (right, true)] {
            shoulder.path = DockGlassGrownLayers.shoulderPath(flipped: flip); shoulder.fillColor = CGColor(gray: 0, alpha: 1)
            shoulder.anchorPoint = CGPoint(x: flip ? 0 : 1, y: 0)
            shoulder.bounds = CGRect(x: 0, y: 0, width: DockGlassGrownShape.shoulderRadius, height: DockGlassGrownShape.shoulderRadius)
            clip.addSublayer(shoulder)
        }
        step.fillColor = CGColor(gray: 0, alpha: 1); clip.addSublayer(step)
        waist.fillColor = CGColor(gray: 0, alpha: 1)
        layer.mask = clip
        fade.colors = Self.ramp(from: kind == .mirror ? 1 : 0, to: kind == .mirror ? 0 : 1)
        fade.actions = gradient
        clip.mask = fade
        for item in [layer, source, clip, column, left, right, tower, step, waist] { item.actions = actions }
        layer.actions = actions.merging(["instanceTransform": NSNull()]) { first, _ in first }
    }

    /// 停在应用栏上沿的窗口，下边在上沿以上约 3 点，两角被肩上的折射弯起来，到约 14 点高才并进玻璃的边。
    /// 这一段镜像要全盖住：一开始就变淡会透出一块带圆角的矩形（12-26）。往上再慢慢化开。
    private static let mirrorHold: CGFloat = 16, mirrorFade: CGFloat = 30
    private static let steps = 12
    /// 两头都平缓的渐变。
    private static func ramp(from: Double, to: Double) -> [CGColor] {
        (0...steps).map { i in let t = Double(i) / Double(steps); return CGColor(gray: 0, alpha: from + (to - from) * t * t * (3 - 2 * t)) }
    }

    func place(_ shape: DockGlassGrownShape) {
        let top = shape.bar.maxY, height = max(shape.column.maxY, shape.tower?.maxY ?? 0) - top
        let minX = min(shape.column.minX, shape.waist.lowerBound - shape.leftShoulder), maxX = max(shape.column.maxX, shape.waist.upperBound + shape.rightShoulder)
        let frame = shape.extent
        layer.frame = frame
        if let replicator = layer as? CAReplicatorLayer {
            // 下边 14 点有圆角和折射，不取。
            let strip = max(8, shape.bar.height - 14)
            source.frame = CGRect(x: minX - frame.minX, y: top - strip, width: maxX - minX, height: strip)
            // 复制变换以图层中心为原点：上沿不动，向上翻转；应用栏不够高时拉长一点，化开之前不断。
            let stretch = max(1, (Self.mirrorHold + Self.mirrorFade) / strip)
            replicator.instanceTransform = CATransform3DConcat(CATransform3DMakeScale(1, -stretch, 1), CATransform3DMakeTranslation(0, (1 + stretch) * (top - frame.midY), 0))
        }
        // 裁切层里横坐标与玻璃视图相同，纵坐标从应用栏上沿算起。
        clip.frame = CGRect(x: 0, y: top, width: frame.width, height: height); clip.bounds.origin = CGPoint(x: frame.minX, y: 0)
        tower.isHidden = shape.tower == nil
        if let area = shape.tower { tower.frame = area.offsetBy(dx: 0, dy: -top); tower.cornerRadius = shape.towerRadius }
        step.isHidden = shape.tower == nil
        if shape.tower != nil { step.path = shape.step.path(dy: -top) }
        let low = kind == .mirror ? Self.mirrorHold : 0, high = kind == .mirror ? low + Self.mirrorFade : shape.toneSpan
        fade.frame = clip.bounds
        fade.startPoint = CGPoint(x: 0.5, y: low / max(1, height)); fade.endPoint = CGPoint(x: 0.5, y: high / max(1, height))
        column.frame = shape.column.offsetBy(dx: 0, dy: -top)
        column.cornerRadius = shape.radius
        if shape.hasWaist {
            waist.frame = CGRect(origin: .zero, size: shape.column.size)
            waist.path = shape.waistPath(dx: -shape.column.minX, dy: -shape.column.minY)
            if column.mask !== waist { column.mask = waist }
        } else if column.mask != nil { column.mask = nil }
        for (shoulder, joint) in zip([left, right], shape.joints) {
            shoulder.isHidden = joint.size < 0.5
            shoulder.position = CGPoint(x: joint.point.x, y: joint.point.y - top)
            let k = joint.size / DockGlassGrownShape.shoulderRadius
            shoulder.transform = CATransform3DMakeScale(k, k, 1)
        }
    }
}

/// 边缘折射：背景层上挂系统玻璃同款的 glassBackground 滤镜，只开内折射；模糊设为零、外溢显式关掉，面色、高光、阴影不设（默认不生效）。
/// 滤镜按名字从背景层的一个子图层取形状：CASDFLayer（输出效果 CASDFOutputEffect）里放一个连续曲率圆角的
/// CASDFElementLayer，与系统玻璃的图层树同构。形状图层只作滤镜输入，本身不显示。
/// 12-19 实测：位移与 Amount 成正比，Height 按点把位移曲线沿深度拉伸；Amount −30、Height 13.5 时四条边从深度 3 像素往里，位移与原生相差约 1 像素以内。
@MainActor
struct DockGlassRefraction {
    let shape: CALayer
    let element: CALayer
    let filter: NSObject
    private let holder: CALayer
    /// 长出那一块的形状：柱体、两个肩的方块，再减去两个圆。
    private let column: CALayer
    private let squares: [CALayer]
    private let circles: [CALayer]
    /// 菜单高出子项的那一截：柱体、内圆角的方块和要减去的圆。
    private let tower: [CALayer]

    static func make() -> DockGlassRefraction? {
        guard let shapeType = NSClassFromString("CASDFLayer") as? CALayer.Type,
              let elementType = NSClassFromString("CASDFElementLayer") as? CALayer.Type,
              let effectType = NSClassFromString("CASDFOutputEffect") as? NSObject.Type,
              let factory = NSClassFromString("CAFilter") as AnyObject?,
              let types = factory.perform(NSSelectorFromString("filterTypes"))?.takeUnretainedValue() as? [String],
              types.contains("glassBackground"),
              let filter = factory.perform(NSSelectorFromString("filterWithType:"), with: "glassBackground")?.takeUnretainedValue() as? NSObject,
              (filter.value(forKey: "inputKeys") as? [String])?.contains("inputInnerRefractionAmount") == true
        else { return nil }
        let shape = shapeType.init(), element = elementType.init(), holder = CALayer()
        let effect = effectType.init()
        // 输出效果取值范围与系统玻璃相同（12-19 读系统玻璃图层树）：−10000…1.5。
        effect.setValue(-10000.0, forKey: "minimum"); effect.setValue(1.5, forKey: "maximum")
        shape.setValue(effect, forKey: "effect")
        shape.name = "dockGlassShape"
        element.setValue("bounds", forKey: "mode")
        element.cornerCurve = .continuous
        let still: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "cornerRadius": NSNull()]
        shape.actions = still; element.actions = still; holder.actions = still
        func extra(_ operation: String) -> CALayer {
            let layer = elementType.init()
            layer.setValue("bounds", forKey: "mode"); layer.setValue(operation, forKey: "operation"); layer.actions = still
            return layer
        }
        let column = extra("union"); column.cornerCurve = .continuous
        let squares = [extra("union"), extra("union")], circles = [extra("subtraction"), extra("subtraction")]
        let tower = [extra("union"), extra("union"), extra("subtraction")]; tower[0].cornerCurve = .continuous
        holder.addSublayer(element); shape.addSublayer(holder)
        filter.setValue("dockGlassShape", forKey: "inputSourceSublayerName")
        filter.setValue(-30.0, forKey: "inputInnerRefractionAmount")
        filter.setValue(13.5, forKey: "inputInnerRefractionHeight")
        filter.setValue(0.0, forKey: "inputBlurRadius")
        // 最外一两像素的位移由 Distance0 决定（12-19 实测：0 时最外一像素多移约 10 像素，−0.5 时少移约 11 像素）。
        filter.setValue(-0.32, forKey: "inputRefractionDistance0")
        filter.setValue(0.0, forKey: "inputRefractionDistance1")
        // 外溢默认是开的：纯色底看不出，渐变底里暗处被周围亮色抬高（12-19 竖向渐变中心 46 被抬到 75），必须关掉。
        filter.setValue(0.0, forKey: "inputBleedAmount")
        filter.setValue(0.0, forKey: "inputBleedOpacity")
        return DockGlassRefraction(shape: shape, element: element, filter: filter, holder: holder, column: column, squares: squares, circles: circles, tower: tower)
    }

    /// 形状跟随玻璃外框（调用方已关掉隐式动画）。
    func place(in bounds: CGRect) {
        shape.frame = bounds; holder.position = .zero
        element.frame = bounds
    }

    /// 平时不挂多出来的形状，折射与原来一样。
    func setGrown(_ grown: Bool) {
        for layer in [column] + squares + circles + tower { if grown { holder.addSublayer(layer) } else { layer.removeFromSuperlayer() } }
    }

    /// 上沿弹动时：弹过头高出上沿的那一点，形状也跟着垫高，不露出没上色的画面。
    func place(_ dent: DockGlassDent, bar: CGRect, extent: CGRect) {
        shape.frame = extent; holder.position = .zero; element.frame = bar
        for layer in squares + circles + tower { layer.isHidden = true }
        column.cornerRadius = 0
        column.frame = CGRect(x: dent.center - dent.halfWidth, y: bar.minY, width: dent.halfWidth * 2, height: bar.height + max(0, -dent.depth))
    }

    func place(_ grown: DockGlassGrownShape, barRadius: CGFloat) {
        shape.frame = CGRect(origin: .zero, size: grown.extent.size)
        holder.position = CGPoint(x: -grown.extent.minX, y: 0)
        element.frame = grown.bar
        column.frame = grown.column; column.cornerRadius = grown.radius + 0.5
        for (i, joint) in grown.joints.enumerated() {
            // 有细腰时仍按上半截的宽度取形状：玻璃始终在形状以内，侧边的折射随腰撑开自然显出来。
            let edge = i == 0 ? grown.column.minX : grown.column.maxX
            let size = joint.size, top = joint.point.y, x = i == 0 ? edge - size : edge
            squares[i].isHidden = size < 0.5; circles[i].isHidden = size < 0.5
            // 方块往应用栏和长出那块里都多伸一截：肩内侧离边缘的深度才连续，折射不会在交角处断开。
            let reach = min(size * 2, grown.column.width * 0.8)
            let down = min(size * 2, grown.bar.height - 1)
            squares[i].frame = CGRect(x: i == 0 ? x : x - reach, y: top - down, width: size + reach, height: size + down)
            circles[i].frame = CGRect(x: i == 0 ? x - size : x, y: top, width: size * 2, height: size * 2)
            circles[i].cornerRadius = size
        }
        let step = grown.step, r = step.radius
        tower[0].isHidden = grown.tower == nil
        for layer in tower.dropFirst() { layer.isHidden = grown.tower == nil || r < 0.5 }
        guard let area = grown.tower else { return }
        tower[0].frame = area; tower[0].cornerRadius = grown.towerRadius + 0.5
        // 方块往菜单和子项里都多伸一截，与两侧的肩相同；上边到相接点为止，再减去圆。
        let deep = min(r * 2, area.width * 0.8), x = step.opensRight ? step.start.x - deep : step.end.x
        tower[1].frame = CGRect(x: x, y: step.end.y - r * 2, width: abs(step.end.x - step.start.x) + deep, height: step.start.y - step.end.y + r * 2)
        tower[2].frame = CGRect(x: step.center.x - r, y: step.center.y - r, width: r * 2, height: r * 2)
        tower[2].cornerRadius = r
    }
}

/// 一套外观的全部参数。亮边、暗线的强度按 2x 像素计；四角按纯色底截图拟合，图标压住的像素不计。
struct DockGlassStyle: Sendable {
    let name: String
    /// 上缘自最外一像素向内的亮边：浅色是相加的增量（0–255 制），深色是浅灰的不透明度。
    let profile: [Double]
    /// 深色亮边叠加的灰（0–255）；nil 表示相加合成。
    let rimColor: Double?
    /// 亮边乘法线竖直分量的幂：上下缘满强度，四角很快减弱，左右半高处为零。
    let rimExponent: Double
    /// 暗线：强度乘法线水平分量的幂（左右半高处最深，上下缘没有），横向是以 darkCenter 为中心、
    /// 半宽 darkHalfWidth 的三角形（像素，内正外负）。
    let darkStrength: Double
    let darkExponent: Double
    let darkCenter: Double
    let darkHalfWidth: Double
    /// 法线取自形状平滑后的梯度（高斯半径，像素）：原生的明暗沿连续曲率圆角的直边段还要渐变二十来像素，
    /// 直接用几何法线在那里已经是水平，表现不出来。
    let normalSmoothing: Double

    /// 左右侧边外那条一像素暗线的不透明度，与九宫格图里的相同。
    var sideLine: CGFloat { darkStrength * max(0, 1 - abs(-0.5 - darkCenter) / darkHalfWidth) }

    /// 浅色（12-19 垫图卡实测原生）：亮边黑底与 117 灰底增量相同；暗线让 117 灰底上边外一像素压到约 56。
    static let light = DockGlassStyle(
        name: "light", profile: [78, 45, 16, 11, 9, 7, 5, 4, 3, 3, 2, 2, 1, 1, 0.5], rimColor: nil, rimExponent: 6,
        darkStrength: 0.525, darkExponent: 3.5, darkCenter: -0.375, darkHalfWidth: 0.875, normalSmoothing: 19)

    /// 深色（12-19 垫图卡实测原生）：亮边是 212 灰按不透明度普通叠加，黑、117 灰、白三种底都对得上；
    /// 暗线让边外一像素约乘 0.4（117 灰底读 45，白底读 104）。
    static let dark = DockGlassStyle(
        name: "dark", profile: [0.46, 0.265, 0.09, 0.07, 0.05, 0.04, 0.03, 0.025, 0.02, 0.015, 0.01, 0.01, 0.005],
        rimColor: 212, rimExponent: 4.5,
        darkStrength: 0.725, darkExponent: 5.75, darkCenter: -0.375, darkHalfWidth: 0.8125, normalSmoothing: 22)

    @MainActor func faceFilters() -> [NSObject] {
        name == "dark" ? Self.darkFace() : Self.lightFace()
    }

    /// 菜单上只调亮度、不改色相也不模糊：深色把 0.69（后面是白窗）收到约 0.48，浅色把 0.15（后面是黑窗）抬到约 0.39，
    /// 常见壁纸的中间亮度基本不动，看上去仍是应用栏那块玻璃。
    @MainActor func menuToneFilters() -> [NSObject] {
        Self.face(curve: name == "dark" ? [0, 0.36, 0.62, 0.4] : [0.34, 0.42, 0.68, 1], chroma: [[1, 0, 0], [0, 1, 0], [0, 0, 1]])
    }

    /// 柔焦；边上按边缘的颜色补齐，不发暗。
    @MainActor static func blur(_ radius: Double) -> [NSObject] {
        guard let filter = filter("gaussianBlur") else { return [] }
        filter.setValue(radius, forKey: "inputRadius"); filter.setValue(true, forKey: "inputNormalizeEdges")
        return [filter]
    }

    @MainActor private static func filter(_ type: String) -> NSObject? {
        guard let factory = NSClassFromString("CAFilter") as AnyObject? else { return nil }
        return factory.perform(NSSelectorFromString("filterWithType:"), with: type)?.takeUnretainedValue() as? NSObject
    }

    private static func matrixValue(_ m: [Float]) -> NSValue {
        m.withUnsafeBytes { NSValue(bytes: $0.baseAddress!, objCType: "{CAColorMatrix=ffffffffffffffffffff}") }
    }

    /// 浅色面的色调映射（0–255 制）：先以 Rec.709 亮度为轴把色度拉开约 1.67 倍，
    /// 再整体 输出 = 38 + 0.75 × 输入（纯黑→38、纯白→229），超出部分截掉。
    @MainActor private static func lightFace() -> [NSObject] {
        guard let filter = filter("colorMatrix") else { return [] }
        let saturation: Float = 1.67, gain: Float = 0.75, lift: Float = 38 / 255
        let luma: [Float] = [0.2126, 0.7152, 0.0722]
        var m = [Float](repeating: 0, count: 20)
        for row in 0..<3 {
            for column in 0..<3 {
                m[row * 5 + column] = gain * ((1 - saturation) * luma[column] + (row == column ? saturation : 0))
            }
            m[row * 5 + 4] = lift
        }
        m[18] = 1
        filter.setValue(matrixValue(m), forKey: "inputColorMatrix")
        return [filter]
    }

    /// 深色面：输出 = C(Y) + K·(输入 − Y)，Y 是 Rec.709 亮度（编码值）。C 是压缩高光的亮度曲线，
    /// 三次贝塞尔控制点 12、85.5、139.3、176（0–255 制，纯黑→12、117→101、纯白→176）；K 是行和相等的 3×3 色度矩阵（约 1.11 倍，
    /// 蓝色通道另有微调），对着图卡 9 个色块拟合。颜色矩阵做不出曲线，拆成两级：
    /// 亮度曲线滤镜按 a = 0.5 把输入与曲线 B(Y) 对半混合（实测它的亮度权重就是 Rec.709、曲线是四个控制点的三次贝塞尔），
    /// 再用颜色矩阵 M = K / (1 − a) 加偏移 d 还原。由 C − kY − d = a·k/(1 − a)·B 解出 B 的控制点，d 取让 B 不为负的最小值。
    @MainActor private static func darkFace() -> [NSObject] {
        face(curve: [0.0471, 0.3354, 0.5464, 0.6902], chroma: [[1.0876, 0.0177, 0.0006], [0.0049, 1.0981, 0.0030], [0.0216, -0.1128, 1.1971]])
    }

    @MainActor private static func face(curve c: [Double], chroma: [[Double]]) -> [NSObject] {
        guard let curve = filter("luminanceCurveMap"), let matrix = filter("colorMatrix") else { return [] }
        let a = 0.5
        let k = chroma.map { $0.reduce(0, +) }.reduce(0, +) / 3
        let s = k / (1 - a)
        let raw = (0..<4).map { c[$0] - k * Double($0) / 3 }
        let d = raw.min() ?? 0
        curve.setValue(raw.map { NSNumber(value: ($0 - d) / (a * s)) }, forKey: "inputValues")
        curve.setValue(a, forKey: "inputAmount")
        var m = [Float](repeating: 0, count: 20)
        for row in 0..<3 {
            for column in 0..<3 { m[row * 5 + column] = Float(chroma[row][column] / (1 - a)) }
            m[row * 5 + 4] = Float(d)
        }
        m[18] = 1
        matrix.setValue(matrixValue(m), forKey: "inputColorMatrix")
        return [curve, matrix]
    }
}

/// 亮边九宫格图：上下缘的亮边、四角的过渡，以及贴着左右边缘的暗线，按实际圆角形状逐像素算出。
/// 浅色亮边图是灰度（颜色等于不透明度），由图层按相加合成；深色亮边图是浅灰预乘不透明度，普通合成。
/// 暗边图是黑色加不透明度，压在最上面。
@MainActor
enum DockGlassRim {
    /// 图向玻璃外多出的宽度（点），放边缘外侧的暗线。
    static let margin: CGFloat = 1

    typealias Pair = (light: CGImage?, dark: CGImage?, center: CGRect)
    private static var cache: [String: Pair] = [:]

    static func image(style: DockGlassStyle, cornerRadius: CGFloat, scale: CGFloat) -> Pair {
        let key = "\(style.name):\(cornerRadius)@\(scale)"
        if let hit = cache[key] { return hit }
        let made = render(style: style, cornerRadius: cornerRadius, scale: scale)
        cache[key] = made
        return made
    }

    private static func render(style: DockGlassStyle, cornerRadius: CGFloat, scale: CGFloat) -> Pair {
        // 一个角的范围：连续曲率圆角约延伸到 1.53 倍半径，再留几像素给亮边的尾巴。
        let marginPixels = Int((margin * scale).rounded())
        let quarter = quarter(cornerRadius: cornerRadius, scale: scale)
        let size = quarter * 2 + 2                         // 中间留 2 像素给九宫格拉伸
        let unit = 2 / Double(scale)                       // 像素换成 2x 像素
        let shape = DockGlassShape(cornerRadius: cornerRadius, scale: scale, padding: marginPixels, extent: quarter + 1,
                                   smoothing: style.normalSmoothing / unit)
        var light = [UInt8](repeating: 0, count: size * size * 4), dark = light
        // 只算左上一角，其余按对称复制。
        for y in 0...quarter {
            for x in 0...quarter {
                let sample = shape.sample(x: x, y: y)
                let depth = sample.depth * unit
                let rim = rimValue(style.profile, depth: depth) * pow(abs(sample.normal.dy), style.rimExponent) * sample.coverage
                let shade = style.darkStrength * pow(abs(sample.normal.dx), style.darkExponent)
                    * max(0, 1 - abs(depth - style.darkCenter) / style.darkHalfWidth)
                let rgb: UInt8, alpha: UInt8
                if let color = style.rimColor {
                    let opacity = min(1, max(0, rim))
                    rgb = UInt8((color * opacity).rounded()); alpha = UInt8((255 * opacity).rounded())
                } else {
                    rgb = UInt8(min(255, max(0, rim)).rounded()); alpha = rgb
                }
                let a = UInt8(min(255, max(0, shade * 255)).rounded())
                for (px, py) in [(x, y), (size - 1 - x, y), (x, size - 1 - y), (size - 1 - x, size - 1 - y)] {
                    let i = (py * size + px) * 4
                    light[i] = rgb; light[i + 1] = rgb; light[i + 2] = rgb; light[i + 3] = alpha
                    dark[i + 3] = a
                }
            }
        }
        let center = CGRect(x: CGFloat(quarter) / CGFloat(size), y: CGFloat(quarter) / CGFloat(size),
                            width: 2 / CGFloat(size), height: 2 / CGFloat(size))
        return (makeImage(light, width: size, height: size), makeImage(dark, width: size, height: size), center)
    }

    static func makeImage(_ pixels: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// 肩的亮边与暗线图：左肩，右肩镜像。亮边往玻璃里最多到 7.5 点，图向下、向里各多留 8 点。
    static let shoulderDepth: CGFloat = 8
    static func shoulderSide(_ radius: CGFloat) -> CGFloat { radius + shoulderDepth }

    static func shoulder(style: DockGlassStyle, radius: CGFloat, scale: CGFloat) -> (light: CGImage?, dark: CGImage?) {
        let size = Int((shoulderSide(radius) * scale).rounded()), unit = 2 / Double(scale)
        let r = Double(radius) * Double(scale), inner = Double(shoulderDepth) * Double(scale)
        var light = [UInt8](repeating: 0, count: size * size * 4), dark = light
        for row in 0..<size { for x in 0..<size {
            // 坐标原点在圆心正下方的应用栏上沿：u 向右、v 向上；圆心 (0, r)。
            let u = Double(x) + 0.5, v = Double(size - row) - 0.5 - inner
            let depth: Double, nx: Double, ny: Double
            if v <= 0 && u <= r { depth = u <= 0 ? -v : min(-v + max(0, hypot(u, r) - r), hypot(u, v - r) - r); let d = hypot(u, r - v); nx = u / d; ny = (r - v) / d }
            else { let d = max(0.001, hypot(u, v - r)); depth = d - r; nx = u / d; ny = (r - v) / d }
            let coverage = min(1, max(0, depth + 0.5)), d2 = depth * unit
            let up = v >= r ? 0 : max(0, ny)
            let rim = rimValue(style.profile, depth: d2) * pow(up, style.rimExponent) * coverage
            let shade = style.darkStrength * pow(abs(v >= r ? 1 : nx), style.darkExponent) * max(0, 1 - abs(d2 - style.darkCenter) / style.darkHalfWidth)
            let i = (row * size + x) * 4
            let rgb: UInt8, alpha: UInt8
            if let color = style.rimColor { let o = min(1, max(0, rim)); rgb = UInt8((color * o).rounded()); alpha = UInt8((255 * o).rounded()) }
            else { rgb = UInt8(min(255, max(0, rim)).rounded()); alpha = rgb }
            light[i] = rgb; light[i + 1] = rgb; light[i + 2] = rgb; light[i + 3] = alpha
            dark[i + 3] = UInt8(min(255, max(0, shade * 255)).rounded())
        } }
        return (makeImage(light, width: size, height: size), makeImage(dark, width: size, height: size))
    }

    /// 亮边图一个角占多少像素。
    static func quarter(cornerRadius: CGFloat, scale: CGFloat) -> Int {
        Int((margin * scale).rounded()) + Int((cornerRadius * 1.6 * scale).rounded(.up)) + 8
    }

    /// 上沿弹动那一段的亮边：edges 是每一列里上沿离图顶多少像素。
    /// 应用栏比两个角加起来矮时，九宫格图会被系统竖向压扁；squash 是压扁的比例，按同样的比例取样，两头才接得上。
    static func edge(style: DockGlassStyle, edges: [Double], height: Int, squash: Double, scale: CGFloat) -> CGImage? {
        let width = edges.count, unit = 2 / Double(scale), outside = Double((margin * scale).rounded())
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let reach = Int((Double(style.profile.count) / unit).rounded(.up)) + 1
        func row(_ index: Double) -> Double { index < outside ? 0 : rimValue(style.profile, depth: (index - outside + 0.5) * unit) }
        for (x, edge) in edges.enumerated() {
            for y in max(0, Int(edge) - 2)..<max(1, min(height, Int(edge) + reach)) {
                let place = max(0, (Double(y) + 0.5 - edge + outside) / squash - 0.5), whole = place.rounded(.down)
                let rim = row(whole) + (row(whole + 1) - row(whole)) * (place - whole)
                let i = (y * width + x) * 4
                let rgb: UInt8, alpha: UInt8
                if let color = style.rimColor { let o = min(1, max(0, rim)); rgb = UInt8((color * o).rounded()); alpha = UInt8((255 * o).rounded()) }
                else { rgb = UInt8(min(255, max(0, rim)).rounded()); alpha = rgb }
                pixels[i] = rgb; pixels[i + 1] = rgb; pixels[i + 2] = rgb; pixels[i + 3] = alpha
            }
        }
        return makeImage(pixels, width: width, height: height)
    }

    /// 按离边缘的深度（2x 像素，最外一像素的中心是 0.5）取上缘曲线。
    private static func rimValue(_ profile: [Double], depth: Double) -> Double {
        let d = max(0, depth - 0.5)
        let i = Int(d), f = d - Double(i)
        let a = i < profile.count ? profile[i] : 0, b = i + 1 < profile.count ? profile[i + 1] : 0
        return a + (b - a) * f
    }
}

/// 连续曲率圆角左上角的像素采样：形状取自 Core Animation 自己的圆角（与背景层的裁切同一来源），
/// 高倍超采样后得到每个像素的覆盖率、到边缘的深度（像素，内正外负）和最近边缘处的外法线。
/// 形状只画左上角，右边、下边当作无限延伸的直边。
@MainActor
private struct DockGlassShape {
    private static let factor = 8
    private let extent: Int
    private let coverage: [Double]
    private let boundary: [(x: Double, y: Double, nx: Double, ny: Double)]
    private let insideCenter: [Bool]

    init(cornerRadius: CGFloat, scale: CGFloat, padding: Int, extent: Int, smoothing: Double) {
        let k = Self.factor
        let hiSize = extent * k
        // 直接按采样分辨率建图层（不缩放坐标系）：缩放坐标系时曲线按原尺寸折线化，角上会出现台阶。
        var hi = [Bool](repeating: false, count: hiSize * hiSize)
        let s = scale * CGFloat(k)
        if let context = CGContext(data: nil, width: hiSize, height: hiSize, bitsPerComponent: 8, bytesPerRow: hiSize,
                                   space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) {
            let layer = CALayer()
            let span = CGFloat(hiSize) * 4
            layer.frame = CGRect(x: 0, y: 0, width: span, height: span)
            layer.cornerRadius = cornerRadius * s; layer.cornerCurve = .continuous
            layer.backgroundColor = CGColor(gray: 1, alpha: 1)
            // 图层左上角放在 (padding, padding)：CGContext 原点在左下，行序自上而下存放。
            context.translateBy(x: CGFloat(padding * k), y: CGFloat(hiSize - padding * k) - span)
            layer.render(in: context)
            if let data = context.data {
                let bytes = data.bindMemory(to: UInt8.self, capacity: hiSize * hiSize)
                for i in 0..<(hiSize * hiSize) { hi[i] = bytes[i] > 127 }
            }
        }
        var coverage = [Double](repeating: 0, count: extent * extent), centers = [Bool](repeating: false, count: extent * extent)
        for y in 0..<extent { for x in 0..<extent {
            var count = 0
            for sy in 0..<k { for sx in 0..<k where hi[(y * k + sy) * hiSize + x * k + sx] { count += 1 } }
            coverage[y * extent + x] = Double(count) / Double(k * k)
            centers[y * extent + x] = hi[(y * k + k / 2) * hiSize + x * k + k / 2]
        } }
        // 平滑：四周补足三倍半径，左上补外部（0），右下按最后一行、一列延伸。
        let pad = Int((smoothing * 3).rounded(.up)) + 1
        let side = extent + 2 * pad
        var field = [Double](repeating: 0, count: side * side)
        for y in 0..<side { for x in 0..<side {
            let sx = x - pad, sy = y - pad
            guard sx >= 0, sy >= 0 else { continue }
            field[y * side + x] = coverage[min(sy, extent - 1) * extent + min(sx, extent - 1)]
        } }
        let taps = (-pad...pad).map { exp(-Double($0 * $0) / (2 * smoothing * smoothing)) }
        let total = taps.reduce(0, +)
        var pass = field
        for y in 0..<side { for x in 0..<side {
            var sum = 0.0
            for (i, w) in taps.enumerated() { let xx = x + i - pad; if xx >= 0, xx < side { sum += field[y * side + xx] * w } }
            pass[y * side + x] = sum / total
        } }
        for y in 0..<side { for x in 0..<side {
            var sum = 0.0
            for (i, w) in taps.enumerated() { let yy = y + i - pad; if yy >= 0, yy < side { sum += pass[yy * side + x] * w } }
            field[y * side + x] = sum / total
        } }
        func smooth(_ x: Double, _ y: Double) -> Double {    // 双线性取样，坐标是左上角像素坐标
            let fx = x + Double(pad) - 0.5, fy = y + Double(pad) - 0.5
            let x0 = max(0, min(side - 2, Int(fx))), y0 = max(0, min(side - 2, Int(fy)))
            let tx = fx - Double(x0), ty = fy - Double(y0)
            let a = field[y0 * side + x0], b = field[y0 * side + x0 + 1]
            let c = field[(y0 + 1) * side + x0], d = field[(y0 + 1) * side + x0 + 1]
            return (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
        }
        // 边界采样点：内部、且上方或左方是外部的子格，法线取平滑形状的梯度（指向内部，取反为外法线）。
        var boundary: [(x: Double, y: Double, nx: Double, ny: Double)] = []
        for y in 0..<hiSize { for x in 0..<hiSize where hi[y * hiSize + x] {
            guard x == 0 || y == 0 || !hi[y * hiSize + x - 1] || !hi[(y - 1) * hiSize + x] else { continue }
            let px = (Double(x) + 0.5) / Double(k), py = (Double(y) + 0.5) / Double(k)
            let gx = smooth(px + 0.5, py) - smooth(px - 0.5, py), gy = smooth(px, py + 0.5) - smooth(px, py - 0.5)
            let length = max(1e-12, (gx * gx + gy * gy).squareRoot())
            boundary.append((px, py, -gx / length, -gy / length))
        } }
        self.extent = extent; self.coverage = coverage; self.boundary = boundary; self.insideCenter = centers
    }

    func sample(x: Int, y: Int) -> (coverage: Double, depth: Double, normal: (dx: Double, dy: Double)) {
        let cx = Double(x) + 0.5, cy = Double(y) + 0.5
        var best = Double.greatestFiniteMagnitude, normal = (dx: 0.0, dy: -1.0)
        for b in boundary {
            let dx = b.x - cx, dy = b.y - cy, d = dx * dx + dy * dy
            if d < best { best = d; normal = (b.nx, b.ny) }
        }
        let distance = best.squareRoot()
        let i = y * extent + x
        return (coverage[i], insideCenter[i] ? distance : -distance, normal)
    }
}
