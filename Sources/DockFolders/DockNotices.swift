import AppKit

/// 下一条提示要长出的那个图标此刻的样子，都是屏幕坐标。
@MainActor
enum DockNoticeSpot {
    /// 开着菜单或面板、正在拖动、在全屏页面上，或者栏上没有这个图标。
    case blocked
    /// 马上就好：应用栏正滑出来，或上一块玻璃正收回去。
    case wait
    case ready(anchor: CGRect, site: DockGrowthSite, position: DockPosition, visible: CGRect)
}

/// 从应用栏图标上长出的一小条：下载完成、倒计时到点、AI 做完了。排队规则在 DockNoticeQueue。
@MainActor
final class DockNoticeController {
    struct Host {
        var spot: (_ id: String) -> DockNoticeSpot
        /// 之后的保持显示算在长出它的那条应用栏头上。
        var claim: (_ id: String) -> Void
        var visibility: (Bool) -> Void
        /// 点了它。
        var open: (DockNotice) -> Void
    }

    /// 测试的小条挂出来或收掉了，设置里的“停止”跟着变。
    var onPreviewChange: ((Bool) -> Void)?
    private var isPreviewing = false { didSet { if oldValue != isPreviewing { onPreviewChange?(isPreviewing) } } }
    /// 检查程序换成假的时间和指针。
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var pointer: () -> CGPoint = { NSEvent.mouseLocation }
    private let host: Host
    private var queue = DockNoticeQueue()
    private var timer: Timer?
    private(set) var shown: DockNotice?
    private var place: (anchor: CGRect, site: DockGrowthSite, position: DockPosition, visible: CGRect)?
    private var isHolding = false
    private var waitingSince: TimeInterval?
    private var window: NSPanel?
    private var presentation: PopupPresentation?
    private let view = DockNoticeView(frame: CGRect(x: 0, y: 0, width: 200, height: DockNoticeLayout.height))

    init(host: Host) {
        self.host = host
        view.onClick = { [weak self] in self?.clicked() }
    }

    func add(_ notice: DockNotice) {
        queue.add(notice, at: now())
        if timer == nil {
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            timer.tolerance = 0.02
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        tick()
    }

    /// 铃声停了、App 切过去了：不用再提示。
    func remove(_ id: String) { queue.remove(id, at: now()); tick() }
    func remove(where matches: (DockNotice) -> Bool) {
        for notice in [queue.current].compactMap({ $0 }) + queue.pending where matches(notice) { queue.remove(notice.id, at: now()) }
        tick()
    }

    /// 应用栏要让位（调度中心、进出全屏）：马上收起，响铃的等会儿再长出来。
    func interrupt() {
        guard shown != nil else { return }
        queue.interrupt(at: now()); show(nil, animated: false); tick()
    }

    func stop() {
        queue = DockNoticeQueue(); waitingSince = nil
        show(nil, animated: false); hold(false)
        timer?.invalidate(); timer = nil
        isPreviewing = false
    }

    func tick() {
        let time = now()
        defer { isPreviewing = ([queue.current].compactMap { $0 } + queue.pending).contains { $0.isPreview } }
        var blocked = false
        if queue.current == nil, let next = queue.next {
            switch host.spot(next.anchorID) {
            case .blocked: blocked = true; waitingSince = nil
            case .wait:
                let since = waitingSince ?? time
                waitingSince = since
                // 应用栏平时藏着的先叫出来；迟迟不出来就算了。
                guard time - since > 2 else { host.claim(next.anchorID); hold(true); return }
                blocked = true
            case .ready(let anchor, let site, let position, let visible):
                place = (anchor, site, position, visible); waitingSince = nil
            }
        }
        queue.update(at: time, hovering: shown != nil && window?.frame.contains(pointer()) == true, blocked: blocked)
        if queue.current != shown { show(queue.current) }
        if shown == nil, blocked || queue.next == nil { hold(false) }
        if queue.next == nil { waitingSince = nil }
        if queue.isIdle { timer?.invalidate(); timer = nil }
    }

    private func hold(_ active: Bool) {
        guard active != isHolding else { return }
        isHolding = active
        host.visibility(active)
    }

    private func show(_ notice: DockNotice?, animated: Bool = true) {
        guard let notice else {
            guard shown != nil else { return }
            shown = nil
            presentation?.dismiss(animated: animated) {}
            return
        }
        guard let place else { return }
        if window == nil { makeWindow() }
        guard let presentation else { return }
        let opens = shown == nil
        shown = notice
        if opens { host.claim(notice.anchorID); hold(true) }
        let width = view.set(notice)
        presentation.site = place.site
        presentation.showsArrow = false
        let layout = DockWidgetPanelGeometry.layout(anchor: place.anchor, contentHeight: DockNoticeLayout.height, position: place.position,
                                                    visible: place.visible, minimumWidth: width)
        presentation.setLayout(frame: layout.frame, anchor: place.anchor, position: place.position)
        guard opens else { return }
        presentation.present()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: notice.title + "，" + notice.subtitle, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }

    private func clicked() {
        guard let notice = shown else { return }
        queue.remove(notice.id, at: now())
        tick()
        host.open(notice)
    }

    private func makeWindow() {
        let window = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "DockApex · 提示"
        window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = false; window.hidesOnDeactivate = false
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 3)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        let surface = PopupSurfaceView(content: view, radius: DockGlassGrownShape.topRadius, dockGlass: true)
        window.contentView = surface
        let presentation = PopupPresentation(panel: window, surface: surface)
        presentation.takesKey = false
        presentation.followsHover = false
        // 点开了别的面板，或应用栏要藏起来：让给它。
        presentation.onEvicted = { [weak self] in
            guard let self, self.shown != nil else { return }
            self.queue.interrupt(at: self.now()); self.show(nil, animated: false); self.hold(false)
        }
        self.window = window; self.presentation = presentation
    }
}

/// 小条的内容：左边图标，右边两行字；响铃的带“停止”。整条都能点。
@MainActor
final class DockNoticeView: GlassCanvasView {
    var onClick: (() -> Void)?
    private var notice: DockNotice?
    private var hovered = false { didSet { if oldValue != hovered { needsDisplay = true } } }
    private var pressed = false

    private static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let subtitleFont = NSFont.systemFont(ofSize: 11)

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true); setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError("不支持从归档创建") }

    /// 换内容，返回放得下这些字的宽度。
    func set(_ notice: DockNotice) -> CGFloat {
        self.notice = notice; pressed = false
        needsDisplay = true
        setAccessibilityLabel(notice.title + "，" + notice.subtitle)
        setAccessibilityHelp(notice.rings ? "单击停止响铃" : notice.isPreview ? "单击收起" : "单击打开")
        let text = max((notice.title as NSString).size(withAttributes: [.font: Self.titleFont]).width,
                       (notice.subtitle as NSString).size(withAttributes: [.font: Self.subtitleFont]).width)
        return DockNoticeLayout.width(text: text.rounded(.up), hasButton: notice.rings)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let notice, let context = NSGraphicsContext.current?.cgContext else { return }
        let icon = DockNoticeLayout.icon, dark = DockWidgetDrawing.isDark
        let width = bounds.width
        switch notice.kind {
        case .download:
            drawIcon(notice.downloads.last?.url, in: icon)
        case .timer:
            DockWidgetDrawing.draw(symbol: NSImage(systemSymbolName: "bell.fill", accessibilityDescription: nil), pointSize: 22,
                                   color: DockWidgetTile.rgb(dark ? 0x5BA6FF : 0x1F78F0), center: CGPoint(x: icon.midX, y: icon.midY))
        case .agent:
            if let service = notice.service.flatMap(AIService.init(rawValue:)) {
                context.saveGState()
                context.translateBy(x: 0, y: icon.maxY + icon.minY); context.scaleBy(x: 1, y: -1)
                AIUsageTile.draw(service, context, center: CGPoint(x: icon.midX, y: icon.midY), size: 27, ink: nil, dark: dark)
                context.restoreGState()
            } else { drawIcon(notice.application, in: icon) }
        }
        let room = DockNoticeLayout.textWidth(width: width, hasButton: notice.rings)
        line(notice.title, font: Self.titleFont, color: .labelColor, centerY: DockNoticeLayout.titleY, width: room, middle: notice.kind == .download)
        line(notice.subtitle, font: Self.subtitleFont, color: GlassInk.secondary, centerY: DockNoticeLayout.subtitleY, width: room, middle: false)
        if notice.rings {
            GlassInk.capsule("停止", in: DockNoticeLayout.buttonFrame(width: width), font: .systemFont(ofSize: 12, weight: .semibold), hovered: hovered)
        }
    }

    private func drawIcon(_ url: URL?, in rect: CGRect) {
        guard let url else { return }
        DockWidgetIconCache.shared.icon(forFile: url.path, then: { [weak self] in self?.needsDisplay = true })?.draw(in: rect)
    }

    private func line(_ text: String, font: NSFont, color: NSColor, centerY: CGFloat, width: CGFloat, middle: Bool) {
        let style = NSMutableParagraphStyle(); style.lineBreakMode = middle ? .byTruncatingMiddle : .byTruncatingTail
        let attributes = GlassInk.attributes(font, color, style: style)
        let height = (text as NSString).size(withAttributes: attributes).height
        (text as NSString).draw(in: CGRect(x: DockNoticeLayout.textX, y: centerY - height / 2, width: width + 1, height: height), withAttributes: attributes)
    }

    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); needsDisplay = true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        guard pressed else { return }
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}
