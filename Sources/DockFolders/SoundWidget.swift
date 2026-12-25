import AppKit
import CoreAudio

/// 声音：栏上看设备和音量，指针停在上面滚动直接调；单击展开，静音、调音量、换输出和输入设备。
@MainActor
final class SoundWidget: DockWidget {
    var module: ShelfModule
    var onContentChange: (() -> Void)?
    var onModuleChange: ((ShelfModule, String) -> Void)?
    var onPanelContentChange: (() -> Void)?
    var onOpenRequest: (() -> Void)?

    private(set) var state = AudioState()
    private var engine: AudioDeviceEngine?
    /// 送出的操作；检查程序换成假的，不碰真的设备。
    var send: (AudioCommand) -> Void = { _ in }
    /// 刚在这里调过音量：系统回报的数会慢半拍，这段时间内以这里的为准，滑块才不会往回跳。
    private var adjustedAt = -Double.infinity
    private weak var panelView: SoundPanelView?

    init(module: ShelfModule, live: Bool = true) {
        self.module = module
        guard live else { return }
        let engine = AudioDeviceEngine { [weak self] in self?.receive($0) }
        self.engine = engine
        send = { [weak engine] in engine?.perform($0) }
        engine.start()
    }
    isolated deinit { engine?.stop() }

    func receive(_ next: AudioState) {
        var next = next
        if ProcessInfo.processInfo.systemUptime - adjustedAt < 0.4, next.output == state.output, state.volume != nil {
            next.volume = state.volume; next.isMuted = state.isMuted
        }
        show(next)
    }
    private func show(_ next: AudioState) {
        guard next != state else { return }
        state = next
        onContentChange?(); panelView?.reload()
    }

    func setVolume(_ value: Double) {
        guard state.volume != nil else { return }
        let value = max(0, min(1, value))
        adjustedAt = ProcessInfo.processInfo.systemUptime
        send(.volume(value))
        var next = state; next.volume = value
        if value > 0 { next.isMuted = false }
        show(next)
    }
    func toggleMute() {
        guard state.canMute else { return }
        adjustedAt = ProcessInfo.processInfo.systemUptime
        send(.mute(!state.isMuted))
        var next = state; next.isMuted.toggle()
        show(next)
    }
    func choose(_ id: AudioDeviceID, input: Bool) {
        adjustedAt = -.infinity
        send(input ? .input(id) : .output(id))
    }

    func scroll(_ step: Double) {
        guard let volume = state.volume, !state.isMuted || step > 0 else { return }
        setVolume((state.isMuted ? 0 : volume) + step)
    }

    private var percent: Int? { state.volume.map { Int(($0 * 100).rounded()) } }
    var summary: String {
        guard let device = state.current else { return "声音" }
        return "声音：\(device.name)" + (state.isMuted ? "，静音" : percent.map { " \($0)%" } ?? "")
    }
    func activate(unit: CGPoint?, span: Int) -> Bool { true }
    var panelWidth: CGFloat? { 300 }
    func makePanelContent(width: CGFloat) -> NSView? {
        let view = SoundPanelView(width: width)
        view.widget = self
        view.onHeightChange = { [weak self] in self?.onPanelContentChange?() }
        panelView = view
        return view
    }
    func menuItems() -> [NSMenuItem] {
        guard state.canMute else { return [] }
        return [ShelfMenuItem(state.isMuted ? "取消静音" : "静音") { [weak self] in self?.toggleMute() }]
    }

    func draw(in rect: CGRect, span: Int, base: CGFloat) {
        Self.draw(in: rect, span: span, symbol: state.current?.symbol ?? "speaker.wave.2.fill", name: state.current?.name ?? "没有输出设备",
                  volume: state.current == nil ? nil : percent, muted: state.isMuted, note: state.current == nil ? nil : "在显示器上调音量")
    }

    static func draw(in rect: CGRect, span: Int, symbol: String, name: String, volume: Int?, muted: Bool = false, note: String? = nil) {
        typealias Tile = DockWidgetTile
        let dark = DockWidgetDrawing.isDark, ink = dark ? NSColor.white : Tile.rgb(0x17305A), icon = dark ? NSColor.white : Tile.rgb(0x1F6FE8)
        // 整块就是音量条：小号从下往上，中号从左往右。
        Tile.flat(in: rect, fill: dark ? [Tile.rgb(0x3A4456), Tile.rgb(0x2A3242)] : [Tile.rgb(0xC3D2EA), Tile.rgb(0xAFC1DF)]) { context, box, _ in
            let part = CGFloat(muted ? 0 : volume ?? 0) / 100, small = span == 1
            context.setFillColor(Tile.rgb(dark ? 0x4C7FD6 : 0xFFFFFF).cgColor)
            context.fill(CGRect(x: box.minX, y: box.minY, width: small ? box.width : box.width * part, height: small ? box.height * part : box.height))
            let symbol = muted ? "speaker.slash.fill" : symbol
            if small {
                Tile.glyph(context, symbol, 11.4, CGPoint(x: box.midX, y: volume == nil ? box.midY : 12), icon)
                if let volume { Tile.text(context, muted ? "静音" : "\(volume)", muted ? 6.2 : 7.6, .bold, ink, x: box.midX, y: 24.2, anchor: 0.5, digits: true) }
                return
            }
            let x: CGFloat = 23.6, limit = box.maxX - 4 - x, second = volume.map { muted ? "静音" : "音量 \($0)%" } ?? note
            Tile.glyph(context, symbol, 11, CGPoint(x: 13.4, y: box.midY), icon)
            Tile.text(context, name, 6.6, .bold, ink, x: x, y: second == nil ? box.midY - 2.3 : 19.6, limit: limit)
            if let second { Tile.text(context, second, 5.2, .medium, ink.withAlphaComponent(0.8), x: x, y: 11.6, limit: limit, digits: true) }
        }
    }
}

@MainActor
final class SoundPanelView: WidgetPanelView {
    weak var widget: SoundWidget?
    private static let blue = DockWidgetTile.rgb(0x2F80F5), knob: CGFloat = 16

    override func compose() -> CGFloat {
        guard let widget else { return 40 }
        let state = widget.state, device = state.current
        let top = CGRect(x: 0, y: 0, width: width, height: state.volume == nil ? 54 : 80)
        fill(top, radius: 12, Self.blue.withAlphaComponent(0.14))
        let circle = CGRect(x: 11, y: 11, width: 32, height: 32)
        let hot = state.canMute && zone("mute", circle, state.isMuted ? "取消静音" : "静音", isOn: state.isMuted, press: { [weak widget] in widget?.toggleMute() })
        fill(circle, radius: 16, hot ? .controlAccentColor : Self.blue.withAlphaComponent(0.24))
        symbol(state.isMuted ? "speaker.slash.fill" : state.volume == nil ? device?.symbol ?? "speaker.fill" : "speaker.wave.2.fill", 14, hot ? .white : .labelColor, at: CGPoint(x: circle.midX, y: circle.midY))
        text(device?.name ?? "没有输出设备", 13, .semibold, x: 53, middle: 19, limit: width - 64)
        if device != nil {
            text(state.isMuted ? "静音" : state.volume.map { "\(Int(($0 * 100).rounded()))%" } ?? "音量要在显示器上调", 11, .regular, GlassInk.secondary, x: 53, middle: 35.5, digits: true)
        }
        if let volume = state.volume {
            // 滑块能落到的范围，两头各让出半个圆钮。
            let track = CGRect(x: 11 + Self.knob / 2, y: 58.5, width: width - 22 - Self.knob, height: 5)
            zone("volume", track.insetBy(dx: 0, dy: -9), "音量", value: "\(Int((volume * 100).rounded()))%", slide: { [weak widget] in widget?.setVolume(Double($0)) })
            let part = CGFloat(state.isMuted ? 0 : volume), groove = track.insetBy(dx: -Self.knob / 2, dy: 0), center = track.minX + track.width * part
            fill(groove, radius: 2.5, .labelColor.withAlphaComponent(0.14))
            fill(CGRect(x: groove.minX, y: groove.minY, width: center - groove.minX, height: 5), radius: 2.5, Self.blue)
            if painting, let context = NSGraphicsContext.current?.cgContext {
                context.saveGState()
                context.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor(white: 0, alpha: 0.35).cgColor)
                context.setFillColor(.white); context.fillEllipse(in: CGRect(x: center - Self.knob / 2, y: track.midY - Self.knob / 2, width: Self.knob, height: Self.knob))
                context.restoreGState()
            }
        }
        var y = top.maxY
        for (title, devices, current, input) in [("输出", state.outputs, state.output, false), ("输入", state.inputs, state.input, true)] where !devices.isEmpty {
            y += 12
            text(title, 11, .regular, GlassInk.secondary, x: 0, middle: y + 7)
            y += 20
            // 太多时留下正在用的和前几个。
            let shown = devices.count <= 8 ? devices : devices.filter { $0.id == current } + devices.filter { $0.id != current }.prefix(7)
            card(CGRect(x: 0, y: y, width: width, height: CGFloat(shown.count) * 28 + 8))
            for (index, item) in shown.enumerated() {
                let row = CGRect(x: 4, y: y + 4 + CGFloat(index) * 28, width: width - 8, height: 28), chosen = item.id == current
                let hot = zone("\(title)-\(item.id)", row, item.name, value: title, isOn: chosen, press: { [weak widget] in widget?.choose(item.id, input: input) })
                // 正在用的铺一层淡蓝，和快速控制里开着的一样。
                if hot { fill(row, radius: 9, .controlAccentColor) } else if chosen { fill(row, radius: 9, Self.lit) }
                symbol(item.symbol, 13, hot ? .white : .labelColor, at: CGPoint(x: row.minX + 16, y: row.midY))
                text(item.name, 13, chosen ? .semibold : .regular, hot ? .white : .labelColor, x: row.minX + 32, middle: row.midY, limit: row.width - 60, plain: hot)
                if chosen { symbol("checkmark", 11, hot ? .white : .labelColor, at: CGPoint(x: row.maxX - 14, y: row.midY)) }
            }
            y += CGFloat(shown.count) * 28 + 8
        }
        return y
    }
}
