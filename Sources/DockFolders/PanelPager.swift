import AppKit

/// 面板里左右滑动换页。滑动途中各页是事先画好的图，只挪图层；停稳后撤掉，回到面板自己画。
@MainActor
final class PanelPager {
    struct Source {
        var count: () -> Int
        var index: () -> Int
        /// 页面从面板的哪个高度开始，最高的一页有多高。
        var area: () -> (top: CGFloat, height: CGFloat)
        var draw: (Int) -> Void
        /// 换到这一页；页面还在滑。
        var show: (Int) -> Void
    }
    /// 两边各多带一点，图标的柔影不被切掉；相邻两页也因此隔开。
    private static let bleed: CGFloat = 8
    private unowned let host: WidgetPanelView
    private let source: Source
    private var swipe: PageSwipe
    private var strip: Strip?, track = CALayer(), pages: Set<Int> = [], area = CGRect.zero
    private var pitch: CGFloat { swipe.pitch }
    private var offset: CGFloat = 0, token = 0
    /// 正在滑：面板自己不画页面。
    var isActive: Bool { strip != nil }

    private final class Strip: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    init(host: WidgetPanelView, source: Source) {
        self.host = host; self.source = source
        swipe = PageSwipe(pitch: host.width + Self.bleed * 2)
    }

    /// 返回 false 表示这次滚动不归它管。
    func scroll(_ event: NSEvent) -> Bool {
        let phase: PageSwipe.Phase = !event.momentumPhase.isEmpty ? .momentum : event.phase.contains(.began) ? .began : event.phase.contains(.changed) ? .changed
            : event.phase.contains(.ended) ? .ended : event.phase.contains(.cancelled) ? .cancelled : .none
        // 手指刚放上去，还没动。
        if phase == .none, !event.phase.isEmpty { return true }
        if phase == .began { grab() }
        let action = swipe.feed(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY, phase: phase, precise: event.hasPreciseScrollingDeltas,
                                time: event.timestamp, index: source.index(), count: source.count(), offset: offset)
        switch action {
        case .pass:
            // 接住后没再横着滑就松手。
            if phase == .ended || phase == .cancelled { finish() }
            return false
        case .hold: break
        case .move(let offset): begin(); place(offset)
        case .settle(let step, let velocity):
            begin(); grab()
            let index = source.index()
            if step != 0 { offset += CGFloat(step) * pitch; source.show(index + step) }
            settle(velocity)
        }
        return true
    }

    /// 马上停稳。
    func finish() {
        guard let strip else { return }
        token += 1; offset = 0; self.strip = nil
        strip.removeFromSuperview(); track.removeAllAnimations()
        host.reload()
    }

    private func begin() {
        guard strip == nil else { return }
        let place = source.area()
        area = CGRect(x: -Self.bleed, y: place.top, width: pitch, height: place.height + Self.bleed)
        let strip = Strip(frame: area)
        strip.wantsLayer = true; strip.clipsToBounds = true
        track = CALayer(); track.anchorPoint = .zero; pages = []; offset = 0
        strip.layer?.addSublayer(track)
        // 两边淡出，不在玻璃里面一刀切断。
        let fade = CAGradientLayer(), edge = NSNumber(value: Self.bleed / pitch), far = NSNumber(value: 1 - Self.bleed / pitch)
        fade.frame = strip.bounds; fade.startPoint = CGPoint(x: 0, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        fade.locations = [0, edge, far, 1]
        strip.layer?.mask = fade
        self.strip = strip
        showCurrent()
        host.addSubview(strip)
        self.place(0)
        host.needsDisplay = true
    }
    /// 上一次还在滑就接住：从眼前的位置接着走。
    private func grab() {
        guard isActive, track.animation(forKey: "slide") != nil, let shown = track.presentation() else { return }
        token += 1
        let x = shown.position.x
        track.removeAnimation(forKey: "slide")
        place(x + CGFloat(source.index()) * pitch)
    }
    private func place(_ offset: CGFloat) {
        self.offset = offset
        let x = offset - CGFloat(source.index()) * pitch
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.position.x = x
        // 露出来的才画。
        let first = Int((-x / pitch).rounded(.down)), last = Int((-x / pitch).rounded(.up))
        for index in first...max(first, last) where (0..<source.count()).contains(index) { load(index) }
        CATransaction.commit()
    }
    /// 正在看的这一页面板上已经画着，截下来直接用，起手少等一拍。
    private func showCurrent() {
        guard !host.needsDisplay, let image = host.layer?.contents, CFGetTypeID(image as CFTypeRef) == CGImage.typeID else { return }
        let picture = image as! CGImage, scale = CGFloat(picture.width) / max(1, host.bounds.width), index = source.index()
        let part = area.intersection(host.bounds)
        guard !part.isEmpty, let page = picture.cropping(to: CGRect(x: (part.minX - host.bounds.minX) * scale, y: (part.minY - host.bounds.minY) * scale, width: part.width * scale, height: part.height * scale).integral) else { return }
        let layer = CALayer(), size = CGSize(width: CGFloat(page.width) / scale, height: CGFloat(page.height) / scale)
        layer.frame = CGRect(origin: CGPoint(x: CGFloat(index) * pitch, y: area.height - size.height), size: size)
        layer.contentsScale = scale; layer.contents = page
        track.addSublayer(layer); pages.insert(index)
    }
    private func load(_ index: Int) {
        guard pages.insert(index).inserted else { return }
        let page = CALayer()
        page.frame = CGRect(x: CGFloat(index) * pitch, y: 0, width: area.width, height: area.height)
        page.contentsScale = host.window?.backingScaleFactor ?? 2
        page.contents = host.snapshot(area) { source.draw(index) }
        track.addSublayer(page)
    }
    private func settle(_ velocity: CGFloat) {
        let from = offset
        guard from != 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { finish(); return }
        place(from) // 要去的那一页先画好。
        place(0)
        token += 1
        let token = token, spring = CASpringAnimation(keyPath: "position.x")
        spring.fromValue = track.position.x + from; spring.toValue = track.position.x
        spring.mass = 1; spring.stiffness = 260; spring.damping = 32
        spring.initialVelocity = max(-30, min(30, velocity / -from))
        spring.duration = min(0.6, spring.settlingDuration)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated { if let self, self.token == token { self.finish() } }
        }
        track.add(spring, forKey: "slide")
        CATransaction.commit()
    }
}
