import AppKit
import QuartzCore

/// 面板外壳。三种样子：从应用栏玻璃里长出来（自己不画玻璃，内容按玻璃的形状露出）；单独弹出、与应用栏同款的通透玻璃（没有箭头和投影）；
/// 系统玻璃加箭头（自建玻璃不可用时）。
/// 系统玻璃时，玻璃、列表及滚动条统一在内层圆角路径内合成；外层仅承载来源到目标的变换。
/// 不能只给 NSGlassEffectView 设置 cornerRadius：其内容与旧版材质仍可能画满矩形。
@MainActor
final class PopupSurfaceView: NSView {
    /// 指向入口图标的小箭头（与右键菜单浮层一致）：所在边与箭尖位置（本视图坐标）。外框已含箭头那一条，内容排在其余部分。
    struct Arrow: Equatable {
        var edge: DockPosition
        var tip: CGPoint
    }
    /// 宽度含两侧与面板边衔接的过渡曲线。
    static let arrowSize = CGSize(width: 34, height: 10)

    let content: NSView
    private let motionSurface = NSView()
    private let clippedSurface = NSView()
    private var contentFrame = CGRect.zero
    private var arrow: Arrow?
    private let material: NSView
    private let roundingMask = CAShapeLayer()
    private let radius: CGFloat
    /// 与应用栏同款的玻璃；nil 表示用系统玻璃。
    private let dockGlass: DockGlassBackdropView?
    /// 从应用栏长出时的露出范围，跟着玻璃走；停稳后撤掉。
    private let growthMask = CALayer()
    private var growthOffset: CGFloat = 0
    private var presentationRevision = 0
    private var pendingModelCommit = false
    private var animationStart: (transform: CGAffineTransform, opacity: CGFloat)?
    private var animationHasStarted = false
    private var animationStartObserver: PopupAnimationStartObserver?

    override var isOpaque: Bool { false }

    /// 展开曲线（来由见 setPresentation）；带箭头的系统右键菜单也用它，开合手感与分组面板一致。
    static func openingSpring(_ keyPath: String) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.mass = 1; spring.stiffness = 462; spring.damping = 34
        spring.duration = spring.settlingDuration
        return spring
    }

    var usesDockGlass: Bool { dockGlass != nil }

    /// 玻璃由应用栏画：自己的玻璃藏起来，不做整体缩放。
    var isGrown = false {
        didSet {
            guard oldValue != isGrown, let dockGlass else { return }
            dockGlass.isHidden = isGrown
            growthOffset = 0; content.alphaValue = 1
            if isGrown { setPresentation(transform: .identity, opacity: 1, duration: 0) } else { clippedSurface.layer?.mask = nil }
            needsLayout = true
        }
    }

    /// column 是玻璃此刻长出的部分（本视图坐标），offset 是内容偏离停稳位置多少。
    func placeGrown(column: CGRect, radius: CGFloat, offset: CGFloat, alpha: CGFloat, settled: Bool) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if growthOffset != offset {
            growthOffset = offset
            content.setFrameOrigin(CGPoint(x: 0, y: offset))
        }
        if abs(content.alphaValue - alpha) > 0.004 { content.alphaValue = alpha }
        if settled {
            if clippedSurface.layer?.mask != nil { clippedSurface.layer?.mask = nil }
            return
        }
        // 往下多盖一截：下边两个圆角在应用栏里，不切内容。
        growthMask.frame = CGRect(x: column.minX, y: column.minY - 60, width: column.width, height: column.height + 60)
        growthMask.cornerRadius = radius
        if clippedSurface.layer?.mask !== growthMask { clippedSurface.layer?.mask = growthMask }
    }

    init(content: NSView, radius: CGFloat, dockGlass wantsDockGlass: Bool = false, frosted: Bool = false) {
        self.content = content
        self.radius = radius
        dockGlass = wantsDockGlass && DockGlassBackdropView.isPreferred ? DockGlassBackdropView() : nil
        if let dockGlass {
            dockGlass.cornerRadius = radius; dockGlass.isToned = true; dockGlass.isFrosted = frosted
            material = dockGlass
        } else if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = radius
            glass.contentView = content
            material = glass
        } else {
            let visualEffect = NSVisualEffectView()
            visualEffect.material = .popover
            visualEffect.state = .active
            visualEffect.blendingMode = .behindWindow
            visualEffect.addSubview(content)
            material = visualEffect
        }
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.isOpaque = false
        motionSurface.wantsLayer = true
        motionSurface.layer?.backgroundColor = NSColor.clear.cgColor
        motionSurface.layer?.isOpaque = false
        motionSurface.layer?.shadowColor = NSColor.black.cgColor
        motionSurface.layer?.shadowRadius = 12
        motionSurface.layer?.shadowOffset = CGSize(width: 0, height: -3)
        clippedSurface.wantsLayer = true
        clippedSurface.layer?.backgroundColor = NSColor.clear.cgColor
        clippedSurface.layer?.isOpaque = false
        if dockGlass == nil { clippedSurface.layer?.mask = roundingMask }
        growthMask.backgroundColor = CGColor(gray: 0, alpha: 1); growthMask.cornerCurve = .continuous
        let still: [String: CAAction] = ["position": NSNull(), "bounds": NSNull(), "cornerRadius": NSNull()]
        growthMask.actions = still
        roundingMask.fillColor = NSColor.black.cgColor
        roundingMask.allowsEdgeAntialiasing = true
        roundingMask.edgeAntialiasingMask = [.layerLeftEdge, .layerRightEdge, .layerBottomEdge, .layerTopEdge]
        material.autoresizingMask = [.width, .height]
        content.autoresizingMask = [.width, .height]
        clippedSurface.addSubview(material)
        if dockGlass != nil { clippedSurface.addSubview(content) }
        motionSurface.addSubview(clippedSurface)
        addSubview(motionSurface)
    }

    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if motionSurface.frame != contentFrame { motionSurface.frame = contentFrame }
        // AppKit 的 backing layer 不保证沿用 CALayer 初始 anchorPoint；明确固定中心后再使用纯几何变换。
        motionSurface.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        motionSurface.layer?.bounds = CGRect(origin: .zero, size: contentFrame.size)
        motionSurface.layer?.position = CGPoint(x: contentFrame.midX, y: contentFrame.midY)
        if clippedSurface.frame != motionSurface.bounds { clippedSurface.frame = motionSurface.bounds }
        if material.frame != clippedSurface.bounds { material.frame = clippedSurface.bounds }
        let body = bodyRect(in: material.bounds).offsetBy(dx: 0, dy: growthOffset)
        if content.frame != body {
            content.frame = body
            content.needsLayout = true
        }
        updateMask()
        CATransaction.commit()
    }

    /// 外框去掉箭头那一条后的面板主体。
    private func bodyRect(in bounds: CGRect) -> CGRect {
        guard let arrow else { return bounds }
        let height = Self.arrowSize.height
        switch arrow.edge {
        case .bottom: return CGRect(x: bounds.minX, y: bounds.minY + height, width: bounds.width, height: bounds.height - height)
        case .left: return CGRect(x: bounds.minX + height, y: bounds.minY, width: bounds.width - height, height: bounds.height)
        case .right: return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width - height, height: bounds.height)
        }
    }

    /// 圆角主体连同箭头画成一条轮廓（玻璃遮罩与阴影共用）。箭头贴着入口那一边，
    /// 位置跟着入口中心走，但不进圆角范围（面板被屏幕边缘挡住、挪开时箭头仍尽量对准入口）。
    private func outline(in bounds: CGRect) -> CGPath {
        let body = bodyRect(in: bounds)
        guard let arrow, body.width > radius * 2, body.height > radius * 2 else {
            return CGPath(roundedRect: body, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        let half = Self.arrowSize.width / 2, depth = Self.arrowSize.height, r = radius
        let tip = CGPoint(x: arrow.tip.x - contentFrame.minX, y: arrow.tip.y - contentFrame.minY)
        let path = CGMutablePath()
        /// 箭头两侧各一段三次曲线：起点与面板边相切（与边缘圆滑衔接），到箭尖时水平收拢（箭尖成圆弧），没有折角。
        /// point 把“沿边位置、离边深度”换算成坐标；sign 是轮廓沿这条边前进的方向。
        func notch(center: CGFloat, sign: CGFloat, _ point: (CGFloat, CGFloat) -> CGPoint) {
            path.addLine(to: point(center - sign * half, 0))
            path.addCurve(to: point(center, depth), control1: point(center - sign * half * 0.52, 0),
                          control2: point(center - sign * half * 0.34, depth))
            path.addCurve(to: point(center + sign * half, 0), control1: point(center + sign * half * 0.34, depth),
                          control2: point(center + sign * half * 0.52, 0))
        }
        path.move(to: CGPoint(x: body.minX + r, y: body.minY))
        if arrow.edge == .bottom {
            let x = min(max(tip.x, body.minX + r + half), body.maxX - r - half)
            notch(center: x, sign: 1) { CGPoint(x: $0, y: body.minY - $1) }
        }
        path.addArc(tangent1End: CGPoint(x: body.maxX, y: body.minY), tangent2End: CGPoint(x: body.maxX, y: body.maxY), radius: r)
        if arrow.edge == .right {
            let y = min(max(tip.y, body.minY + r + half), body.maxY - r - half)
            notch(center: y, sign: 1) { CGPoint(x: body.maxX + $1, y: $0) }
        }
        path.addArc(tangent1End: CGPoint(x: body.maxX, y: body.maxY), tangent2End: CGPoint(x: body.minX, y: body.maxY), radius: r)
        path.addArc(tangent1End: CGPoint(x: body.minX, y: body.maxY), tangent2End: CGPoint(x: body.minX, y: body.minY), radius: r)
        if arrow.edge == .left {
            let y = min(max(tip.y, body.minY + r + half), body.maxY - r - half)
            notch(center: y, sign: -1) { CGPoint(x: body.minX - $1, y: $0) }
        }
        path.addArc(tangent1End: CGPoint(x: body.minX, y: body.minY), tangent2End: CGPoint(x: body.maxX, y: body.minY), radius: r)
        path.closeSubpath()
        return path
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateMask()
    }

    private func updateMask() {
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        motionSurface.layer?.contentsScale = scale
        clippedSurface.layer?.contentsScale = scale
        roundingMask.contentsScale = scale
        roundingMask.frame = clippedSurface.bounds
        roundingMask.path = outline(in: clippedSurface.bounds)
        motionSurface.layer?.shadowPath = roundingMask.path
    }

    func contentFrameInScreen(of window: NSWindow) -> CGRect? {
        contentFrame.isEmpty ? nil : window.convertToScreen(convert(contentFrame, to: nil))
    }

    func configureContent(frame: CGRect, expandedCanvas: Bool, arrow: Arrow? = nil) {
        contentFrame = frame
        self.arrow = arrow
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        motionSurface.layer?.shadowOpacity = expandedCanvas && dockGlass == nil ? 0.20 : 0
        CATransaction.commit()
        needsLayout = true
    }

    /// 内层的 bounds/position 始终是最终内容矩形，只合成变换到来源图标。
    func setPresentation(transform: CGAffineTransform, opacity: Float, duration: TimeInterval,
                         fromTransform: CGAffineTransform? = nil, fromOpacity: CGFloat? = nil,
                         onCompletion: (@MainActor @Sendable () -> Void)? = nil) {
        guard let layer = motionSurface.layer else { return }
        let observed = sampledPresentation
        let previousTransform = fromTransform ?? observed.transform
        let previousOpacity = Float(fromOpacity ?? observed.opacity)
        let target = CATransform3DMakeAffineTransform(transform)
        presentationRevision &+= 1
        let revision = presentationRevision
        pendingModelCommit = true
        animationHasStarted = false
        animationStart = duration > 0 ? (previousTransform, CGFloat(previousOpacity)) : nil
        animationStartObserver = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // 面板首次上屏时 AppKit 会把 backing layer 的 anchorPoint 重置为左下角，缩放会从左侧弹出；每次动画前重新固定中心。
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.bounds = CGRect(origin: .zero, size: contentFrame.size)
        layer.position = CGPoint(x: contentFrame.midX, y: contentFrame.midY)
        layer.removeAnimation(forKey: "popup-transform")
        layer.removeAnimation(forKey: "popup-opacity")
        layer.transform = target
        layer.opacity = opacity
        // 无动画时此回调只确认 model 事务已提交；产品交互完成仍立即返回。
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                guard let self, self.presentationRevision == revision else { return }
                self.pendingModelCommit = false
                self.animationStart = nil
                self.animationHasStarted = false
                self.animationStartObserver = nil
                if duration > 0 { onCompletion?() }
            }
        }
        if duration > 0 {
            let observer = PopupAnimationStartObserver { [weak self] in
                guard let self, self.presentationRevision == revision else { return }
                self.animationHasStarted = true
                self.pendingModelCommit = false
            }
            animationStartObserver = observer
            // 与系统弹出框（右键菜单、窗口预览）同一条曲线。10-23 逐帧采样系统弹出框窗口：从箭尖长出，透明度与缩放同步；
            // 展开约 0.20 秒到位、0.24 秒冲过约 1.7%、0.47 秒回稳（弹簧，阻尼比约 0.79、固有频率约 21.5）；
            // 收起 0.26 秒缩回箭尖、不回弹，形状与系统默认缓动曲线（0.25, 0.1, 0.25, 1）吻合。
            let opening = opacity > previousOpacity
            func curve(_ keyPath: String, from: Any, to: Any) -> CABasicAnimation {
                let animation: CABasicAnimation
                if opening {
                    animation = Self.openingSpring(keyPath)
                } else {
                    animation = CABasicAnimation(keyPath: keyPath)
                    animation.duration = 0.26
                    animation.timingFunction = CAMediaTimingFunction(name: .default)
                }
                animation.fromValue = from; animation.toValue = to
                return animation
            }
            let motion = curve("transform", from: NSValue(caTransform3D: CATransform3DMakeAffineTransform(previousTransform)), to: NSValue(caTransform3D: target))
            motion.delegate = observer
            let fade = curve("opacity", from: previousOpacity, to: opacity)
            layer.add(motion, forKey: "popup-transform")
            layer.add(fade, forKey: "popup-opacity")
        }
        CATransaction.commit()
        if duration <= 0 { onCompletion?() }
    }

    var sampledPresentation: (transform: CGAffineTransform, opacity: CGFloat) {
        guard let layer = motionSurface.layer else { return (.identity, 1) }
        if let animationStart, !animationHasStarted {
            // 新 model 已是终态，但新动画尚未启动，不能把它冒称为已呈现的终态。
            return (animationStart.transform, animationStart.opacity)
        }
        if !pendingModelCommit, let presented = layer.presentation() {
            return (CATransform3DGetAffineTransform(presented.transform), CGFloat(presented.opacity))
        }
        return (CATransform3DGetAffineTransform(layer.transform), CGFloat(layer.opacity))
    }
}

/// CA 委托可能来自合成回调线程；只把不可变回调交回主线程，不携带 CAAnimation 跨 actor。
private final class PopupAnimationStartObserver: NSObject, CAAnimationDelegate {
    private let onStart: @MainActor @Sendable () -> Void
    init(onStart: @escaping @MainActor @Sendable () -> Void) { self.onStart = onStart }
    nonisolated func animationDidStart(_ anim: CAAnimation) {
        Task { @MainActor [onStart] in onStart() }
    }
}

/// 开合期间固定 NSPanel 的透明画布，只由 Core Animation 合成，
/// 即使主线程暂时忙碌，合成器仍可继续当前的变换与透明度过渡。
@MainActor
final class PopupPresentation {
    private weak var panel: NSPanel?
    private weak var surface: PopupSurfaceView?
    private let onLayout: () -> Void
    private var geometry: PopupMorphGeometry?
    private var usesExpandedCanvas = false
    private var preparedFromSource = false
    private var anchor = CGRect.zero
    private var position = DockPosition.bottom
    private var targetProgress: CGFloat = 0
    private var wantsVisible = false
    private var generation = 0
    private var onHidden: (() -> Void)?
    private var resizeTimer: Timer?
    private var resizeState: (from: CGRect, to: CGRect, canvas: CGRect, started: TimeInterval, duration: TimeInterval, token: Int)?

    init(panel: NSPanel, surface: PopupSurfaceView, onLayout: @escaping () -> Void = {}) {
        self.panel = panel; self.surface = surface; self.onLayout = onLayout
        panel.animationBehavior = .none
    }

    /// 不带箭头时（与小组件同宽的展开面板），外框就是主体，开合从入口矩形本身长出、缩回入口。
    var showsArrow = true

    /// 能从应用栏玻璃里长出来时由调用方在 setLayout 之前给出；nil 表示单独弹出。
    var site: DockGrowthSite?
    /// 展开后要不要接收键盘；窗口预览不要。
    var takesKey = true
    /// 是不是悬停在图标上带出来的（窗口预览）：应用栏跟着指针放大，位置在出现时定下。
    lazy var followsHover = !takesKey
    /// 被别的内容顶替、应用栏要藏起来时调用，调用方照常收尾。
    var onEvicted: (() -> Void)?
    /// 展开着改尺寸时内容是否贴着玻璃上沿走；内容自己安排位置时（撑开某一行的菜单）为 false。
    var ridesTopOnResize = true
    /// 玻璃每推进一帧调用，内容用同样的时长推进自己的动画。返回内容是否还在变化。
    var onGrowthFrame: ((_ delta: TimeInterval, _ reduceMotion: Bool) -> Bool)?
    /// 长在玻璃上时，内容最高能有多高；没长在玻璃上时为 nil。
    var maximumHeight: CGFloat? { isGrown ? site?.surface?.maximumGrowthHeight : nil }
    private(set) var isGrown = false
    /// 面板伸出应用栏端头时放进留白的按钮，在 setLayout 之前给出；放不放得下先问 hasEndRoom。
    var endButtons: [GlassOptionButton] = []
    /// 这么宽的面板伸出端头后，留白放不放得下这些按钮。
    func hasEndRoom(for buttons: [GlassOptionButton], width: CGFloat) -> Bool {
        guard canGrow(CGSize(width: width, height: 0)), let site, let host = site.surface, !site.rides else { return false }
        return host.hasEndRoom(for: buttons, id: site.id, width: width)
    }
    private var grownSite: DockGrowthSite?
    private var grownSize = CGSize.zero
    /// 展开着改尺寸时内容贴着玻璃上沿走，新增的行从下面露出来；stretch 是缩短时窗口上方暂留的高度。
    private var grownRidesTop = false
    private var grownStretch: CGFloat = 0
    private var grownVersion = 0
    /// 外框：面板主体朝入口一侧多出箭头那一条（主体离入口 12 点，箭尖离入口约 2 点）。
    private func outerFrame(for body: CGRect) -> CGRect {
        guard showsArrow else { return body }
        let depth = PopupSurfaceView.arrowSize.height
        switch position {
        case .bottom: return CGRect(x: body.minX, y: body.minY - depth, width: body.width, height: body.height + depth)
        case .left: return CGRect(x: body.minX - depth, y: body.minY, width: body.width + depth, height: body.height)
        case .right: return CGRect(x: body.minX, y: body.minY, width: body.width + depth, height: body.height)
        }
    }

    /// 展开、收起的起点：箭尖处的一个小点（与系统弹出框一样从箭尖长出、缩回箭尖）。
    /// 箭头横向位置与 PopupSurfaceView.outline 一致：跟着入口中心，但不进圆角范围。
    private func arrowTip(of frame: CGRect) -> CGRect {
        if !showsArrow, anchor.width > 0, anchor.height > 0 { return anchor }
        let inset = 24 + PopupSurfaceView.arrowSize.width / 2
        let point: CGPoint
        switch position {
        case .bottom: point = CGPoint(x: min(max(anchor.midX, frame.minX + inset), frame.maxX - inset), y: frame.minY)
        case .left: point = CGPoint(x: frame.minX, y: min(max(anchor.midY, frame.minY + inset), frame.maxY - inset))
        case .right: point = CGPoint(x: frame.maxX, y: min(max(anchor.midY, frame.minY + inset), frame.maxY - inset))
        }
        return CGRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2)
    }

    /// 箭尖对准入口中心，换算到窗口坐标。
    private func arrow(inWindow window: CGRect) -> PopupSurfaceView.Arrow? {
        guard showsArrow else { return nil }
        return PopupSurfaceView.Arrow(edge: position, tip: CGPoint(x: anchor.midX - window.minX, y: anchor.midY - window.minY))
    }

    func setLayout(frame body: CGRect, anchor: CGRect, position: DockPosition, animated: Bool = true) {
        self.anchor = anchor; self.position = position
        let reopens = isGrown && wantsVisible
        if layoutGrown(body.size) { return }
        // 展开着却长不下了（比应用栏还宽）：改为单独弹出，不能就此消失。
        defer { if reopens { present() } }
        let frame = outerFrame(for: body)
        guard let panel, let surface,
              let next = PopupMorphGeometry(sourceFrame: arrowTip(of: frame), targetFrame: frame,
                  backingScale: panel.backingScaleFactor)
                ?? PopupMorphGeometry(sourceFrame: frame, targetFrame: frame,
                    backingScale: panel.backingScaleFactor) else { return }
        let changed = geometry != next
        geometry = next
        if !panel.isVisible {
            preparedFromSource = true
            applyCanvas(expanded: !reduceMotion)
            surface.setPresentation(transform: reduceMotion ? .identity : next.transform(at: 0),
                                    opacity: 0, duration: 0)
        } else if changed, wantsVisible {
            // 内容或入口变动只重新拟合一次；正常开合不经过这条布局路径。
            generation &+= 1
            surface.setPresentation(transform: .identity, opacity: 1, duration: 0)
            applyCanvas(expanded: false)
            targetProgress = 1
            preparedFromSource = false
        } else if changed {
            // 正在收起时改开另一组，旧事务不能继续使用新组的几何或关闭新面板。
            generation &+= 1
            applyCanvas(expanded: !reduceMotion)
            surface.setPresentation(transform: reduceMotion ? .identity : next.transform(at: 0),
                                    opacity: 0, duration: 0)
            targetProgress = 0
            preparedFromSource = true
            // 只有紧接着 present() 才是“改开另一组”；否则立即收起，不留下来源大小的残影。
            let token = generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token, !self.wantsVisible else { return }
                self.panel?.orderOut(nil)
                let finished = self.onHidden; self.onHidden = nil; finished?()
            }
        }
    }

    /// 展开状态下改尺寸（拖入时加行、拖离时收回）：外壳从旧尺寸平滑过渡到新尺寸，不一步跳过去。
    /// 窗口先扩到新旧并集，逐帧调整内容框，结束后收紧到新尺寸。开合动画进行中时退回普通布局。
    func resizeVisible(to body: CGRect, anchor: CGRect, position: DockPosition) {
        self.position = position
        if isGrown, wantsVisible, !canGrow(body.size) { setLayout(frame: body, anchor: anchor, position: position); return }
        if layoutGrown(body.size) { return }
        let frame = outerFrame(for: body)
        guard let panel, let surface, panel.isVisible, wantsVisible, targetProgress == 1, !usesExpandedCanvas,
              let current = geometry?.targetFrame, current != frame,
              let next = PopupMorphGeometry(sourceFrame: arrowTip(of: frame), targetFrame: frame, backingScale: panel.backingScaleFactor) else {
            setLayout(frame: body, anchor: anchor, position: position)
            return
        }
        resizeTimer?.invalidate()
        self.anchor = anchor; self.position = position
        let from = surface.contentFrameInScreen(of: panel) ?? current
        let canvas = from.union(frame)
        geometry = next
        panel.hasShadow = false
        if panel.frame != canvas { panel.setFrame(canvas, display: false) }
        surface.configureContent(frame: from.offsetBy(dx: -canvas.minX, dy: -canvas.minY), expandedCanvas: true, arrow: arrow(inWindow: canvas))
        surface.layoutSubtreeIfNeeded()
        resizeState = (from, frame, canvas, ProcessInfo.processInfo.systemUptime, reduceMotion ? 0 : 0.26, generation)
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.stepResize() } }
        RunLoop.main.add(timer, forMode: .common)
        resizeTimer = timer
    }

    private func stepResize() {
        guard let state = resizeState, let surface, generation == state.token, wantsVisible else {
            resizeTimer?.invalidate(); resizeTimer = nil; resizeState = nil
            return
        }
        let t = state.duration == 0 ? 1 : min(1, (ProcessInfo.processInfo.systemUptime - state.started) / state.duration)
        let eased = CGFloat(1 - pow(1 - t, 3))
        let from = state.from, to = state.to
        let previousContentSize = surface.content.bounds.size
        let rect = CGRect(x: from.minX + (to.minX - from.minX) * eased, y: from.minY + (to.minY - from.minY) * eased,
                          width: from.width + (to.width - from.width) * eased, height: from.height + (to.height - from.height) * eased)
        surface.configureContent(frame: rect.offsetBy(dx: -state.canvas.minX, dy: -state.canvas.minY), expandedCanvas: true,
                                 arrow: arrow(inWindow: state.canvas))
        surface.layoutSubtreeIfNeeded()
        // 里面的内容跟着玻璃上沿走。
        if previousContentSize != surface.content.bounds.size { onLayout() }
        guard t >= 1 else { return }
        resizeTimer?.invalidate(); resizeTimer = nil; resizeState = nil
        applyCanvas(expanded: false)
    }

    private func applyCanvas(expanded: Bool) {
        guard let panel, let surface, let geometry else { return }
        let windowFrame = expanded ? geometry.canvasFrame : geometry.targetFrame
        let contentRect = geometry.targetFrame.offsetBy(dx: -windowFrame.minX, dy: -windowFrame.minY)
        let previousContentSize = surface.content.bounds.size
        usesExpandedCanvas = expanded
        let shadow = !expanded && !surface.usesDockGlass
        if panel.hasShadow != shadow { panel.hasShadow = shadow }
        if panel.frame != windowFrame { panel.setFrame(windowFrame, display: false) }
        surface.configureContent(frame: contentRect, expandedCanvas: expanded, arrow: arrow(inWindow: windowFrame))
        surface.layoutSubtreeIfNeeded()
        if previousContentSize != surface.content.bounds.size { onLayout() }
        if !expanded { panel.invalidateShadow() }
    }

    func present() {
        if isGrown { presentGrown(); return }
        guard let panel, let surface, let geometry else { return }
        let coldOpen = preparedFromSource || !panel.isVisible || wantsVisible
        if coldOpen {
            applyCanvas(expanded: !reduceMotion)
            surface.setPresentation(transform: reduceMotion ? .identity : geometry.transform(at: 0),
                                    opacity: 0, duration: 0)
        }
        onHidden = nil; wantsVisible = true
        panel.ignoresMouseEvents = false
        // 首次上屏时 AppKit 会在第一次显示时重置层基点；先以 alpha 0 完成这次显示/排版，
        // 再在 transition 里固定基点和起始变换后显示，避免动画前闪一帧从左展开的画布。
        panel.alphaValue = 0
        if takesKey { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
        panel.displayIfNeeded()
        preparedFromSource = false
        transition(to: 1, animated: true, coldOpen: coldOpen)
    }

    func dismiss(animated: Bool = true, onHidden: @escaping () -> Void) {
        if isGrown { dismissGrown(animated: animated, onHidden: onHidden); return }
        wantsVisible = false; self.onHidden = onHidden
        if animated, !reduceMotion { applyCanvas(expanded: true) }
        panel?.ignoresMouseEvents = true
        transition(to: 0, animated: animated)
    }

    /// 开合动画期间窗口扩成连着入口图标的画布，整块都接收点击；落在面板内容之外的点击返回其屏幕位置，
    /// 由调用方按“点到了下面”处理（例如再次点入口收起），否则这一下会被透明画布吞掉。
    func canvasClickOutsideContent(_ event: NSEvent) -> CGPoint? {
        guard usesExpandedCanvas, let panel, let surface, event.window === panel,
              let content = surface.contentFrameInScreen(of: panel) else { return nil }
        let point = panel.convertPoint(toScreen: event.locationInWindow)
        return content.contains(point) ? nil : point
    }

    /// 操作开始后直接落在最终坐标，拖动和右键菜单不依赖动画中的显示位置。
    func finishOpeningForInteraction() {
        guard wantsVisible, !isGrown else { return }
        transition(to: 1, animated: false, deferCanvasTightening: true)
    }

    // MARK: 从应用栏玻璃里长出

    private func canGrow(_ size: CGSize) -> Bool {
        surface?.usesDockGlass == true && site?.surface?.canGrowPanel(width: size.width) == true
    }

    /// 能长出来就用这条路：位置由应用栏按图标决定，这里只给尺寸。
    private func layoutGrown(_ size: CGSize) -> Bool {
        guard let panel, let surface else { return false }
        guard canGrow(size), let site, let host = site.surface else {
            if isGrown {
                // 从长出改为单独弹出：先把玻璃还给应用栏。
                let hidden = onHidden; onHidden = nil
                wantsVisible = false
                grownSite?.surface?.releasePanel(self, animated: false)
                panel.orderOut(nil); isGrown = false; surface.isGrown = false
                onHidden = hidden
            }
            return false
        }
        // 正单独弹着又长得下了（变窄），或换到另一条应用栏：都要重新展开。
        var reopens = false
        if !isGrown {
            reopens = wantsVisible; wantsVisible = false
            generation &+= 1
            resizeTimer?.invalidate(); resizeTimer = nil; resizeState = nil
            if panel.isVisible { panel.orderOut(nil) }
            usesExpandedCanvas = false; geometry = nil; targetProgress = 0
            isGrown = true; surface.isGrown = true
            panel.hasShadow = false
        }
        // 换到另一条应用栏：旧的那块玻璃收掉，在新的上面接着展开。先标成不再显示，免得被当成顶替、通知调用方收尾。
        if let old = grownSite, old.surface !== host || old.rides != site.rides {
            if wantsVisible { reopens = true; wantsVisible = false }
            onHidden = nil
            old.surface?.releasePanel(self, animated: false)
        }
        let next = CGSize(width: size.width, height: min(size.height, host.maximumGrowthHeight))
        if wantsVisible, next != grownSize {
            grownStretch = max(0, grownStretch + grownSize.height - next.height)
            grownRidesTop = ridesTopOnResize
        }
        grownSite = site; grownSize = next
        if wantsVisible { host.panelChanged(self) }
        else { grownStretch = 0; placeGrownWindow(CGRect(origin: panel.frame.origin, size: next)) }
        if reopens { presentGrown() }
        return true
    }

    private func presentGrown() {
        guard let panel, let surface, let site = grownSite, let host = site.surface else { return }
        onHidden = nil; wantsVisible = true
        grownVersion &+= 1
        grownRidesTop = false; grownStretch = 0
        surface.placeGrown(column: .zero, radius: 0, offset: 0, alpha: 0, settled: false)
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
        host.growPanel(self, rides: site.rides)
        if takesKey { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
    }

    private func dismissGrown(animated: Bool, onHidden: @escaping () -> Void) {
        self.onHidden = onHidden
        wantsVisible = false
        panel?.ignoresMouseEvents = true
        guard let host = grownSite?.surface else { finishGrown(); return }
        host.releasePanel(self, animated: animated && !reduceMotion)
    }

    private func finishGrown() {
        grownVersion &+= 1
        panel?.orderOut(nil)
        let finished = onHidden; onHidden = nil; finished?()
    }

    private func placeGrownWindow(_ content: CGRect) {
        guard let panel, let surface else { return }
        var frame = content; frame.size.height += grownStretch
        let previous = surface.content.bounds.size
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        surface.configureContent(frame: CGRect(origin: .zero, size: content.size), expandedCanvas: grownStretch > 0)
        surface.layoutSubtreeIfNeeded()
        if previous != surface.content.bounds.size { onLayout() }
    }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private func transition(to target: CGFloat, animated: Bool,
                            deferCanvasTightening: Bool = false, coldOpen: Bool = false) {
        guard let surface, let geometry else { return }
        generation &+= 1
        let token = generation
        let observed = surface.sampledPresentation
        let startTransform = geometry.startingTransform(coldOpen: coldOpen && !reduceMotion, current: observed.transform)
        let startOpacity: CGFloat = coldOpen && !reduceMotion ? 0 : observed.opacity
        let current = geometry.progress(of: startTransform)
        targetProgress = target
        let duration = animated && !reduceMotion ? (target == 1 ? 0.24 : 0.17) * Double(abs(target - current)) : 0
        surface.setPresentation(transform: reduceMotion ? .identity : geometry.transform(at: target),
                                opacity: Float(target), duration: duration,
                                fromTransform: startTransform, fromOpacity: startOpacity,
                                onCompletion: { [weak self] in
                                    self?.settled(token: token, deferCanvasTightening: deferCanvasTightening)
                                })
        // 起始基点和变换已经落到层上，再让窗口参与显示；首次开合不会先露旧画布。
        if wantsVisible, let panel, panel.alphaValue != 1 { panel.alphaValue = 1 }
    }

    private func settled(token: Int, deferCanvasTightening: Bool) {
        guard token == generation else { return }
        if wantsVisible, targetProgress == 1 {
            if deferCanvasTightening, usesExpandedCanvas {
                // 当前 mouseDown 的 locationInWindow 属于旧画布，先派发再收紧，避免首击坐标跳变。
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, self.wantsVisible else { return }
                    self.applyCanvas(expanded: false)
                }
            } else { applyCanvas(expanded: false) }
            return
        }
        guard !wantsVisible, targetProgress == 0 else { return }
        panel?.orderOut(nil)
        let finished = onHidden; onHidden = nil; finished?()
    }
}

extension PopupPresentation: DockGrownOccupant {
    var growthID: String { grownSite?.id ?? "" }
    var growthSize: CGSize { grownSize }
    var growthFollowsHover: Bool { followsHover }
    var growthButtons: [GlassOptionButton] { endButtons }

    func growthLayout(content: CGRect, column: CGRect, radius: CGFloat, closing: Bool, settled: Bool, reveal: CGFloat, delta: TimeInterval, reduceMotion: Bool) -> Bool {
        guard let panel, let surface else { return false }
        if settled, grownRidesTop || grownStretch > 0 { grownRidesTop = false; grownStretch = 0 }
        var expected = content; expected.size.height += grownStretch
        if panel.frame != expected || surface.content.bounds.size != content.size { placeGrownWindow(content) }
        // 收起时内容贴着玻璃上沿一起往下收，像整块收进应用栏。
        let offset = closing && !reduceMotion ? min(0, column.maxY - content.maxY) : grownRidesTop ? min(grownStretch, column.maxY - content.maxY) : 0
        surface.placeGrown(column: column.offsetBy(dx: -content.minX, dy: -content.minY), radius: radius, offset: offset, alpha: reveal, settled: settled)
        let changing = closing ? false : onGrowthFrame?(delta, reduceMotion) ?? false
        return changing
    }

    func growthEnded(evicted: Bool) {
        let requested = !wantsVisible
        wantsVisible = false
        panel?.ignoresMouseEvents = true
        if !requested { onEvicted?() }
        guard evicted, let surface, let panel, panel.isVisible, !reduceMotion else { finishGrown(); return }
        // 玻璃已经交给别的内容，自己很快淡出。
        grownVersion &+= 1
        let version = grownVersion
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.09
            surface.content.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.grownVersion == version, !self.wantsVisible else { return }
                self.finishGrown()
            }
        }
    }
}
