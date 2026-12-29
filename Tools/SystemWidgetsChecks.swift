import AppKit
import CoreAudio

/// 快速控制、声音、天气、时钟、计时器、AI 用量、设备电量、日期倒计时、系统状态、外接磁盘的离屏检查：系统开关、声音设备、电量、时钟和铃声都是假的，不切换真的设置，也不联网。
@main
@MainActor
struct SystemWidgetsChecks {
    static var checks = 0
    static func check(_ value: Bool, _ reason: String) { precondition(value, "未通过：\(reason)"); checks += 1 }
    static func spin(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    /// 把面板放进屏幕外的窗口，返回窗口。
    static func host(_ view: WidgetPanelView) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 300, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(); window.contentView?.addSubview(view)
        view.place(in: CGRect(x: 14, y: 14, width: view.width, height: view.fittingSize.height))
        return window
    }
    static func zone(_ view: WidgetPanelView, _ label: String) -> WidgetPanelView.Zone? { _ = view.fittingSize; return view.zones.first { $0.label == label } }
    static func press(_ view: WidgetPanelView, _ label: String) {
        guard let zone = zone(view, label) else { preconditionFailure("找不到“\(label)”") }
        send(view, .leftMouseDown, CGPoint(x: zone.rect.midX, y: zone.rect.midY)); send(view, .leftMouseUp, CGPoint(x: zone.rect.midX, y: zone.rect.midY))
    }
    /// 选右键菜单里的一项；要先放进菜单才执行得了。
    static func choose(_ item: NSMenuItem) {
        if item.menu == nil { let menu = NSMenu(); menu.autoenablesItems = false; menu.addItem(item); DockGrownMenu.perform(item); menu.removeAllItems() } else { DockGrownMenu.perform(item) }
    }
    /// 按住一项拖到另一项上松手；分几步走，和真的拖动一样。
    static func drag(_ view: WidgetPanelView, _ label: String, onto other: String) {
        guard let from = zone(view, label)?.rect, let to = zone(view, other)?.rect else { preconditionFailure("找不到“\(label)”或“\(other)”") }
        let start = CGPoint(x: from.midX, y: from.midY), end = CGPoint(x: to.minX > from.minX ? to.maxX - 2 : to.minX + 2, y: to.midY)
        send(view, .leftMouseDown, start)
        for step in 1...12 { let part = CGFloat(step) / 12; send(view, .leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * part, y: start.y + (end.y - start.y) * part)) }
        send(view, .leftMouseUp, end)
    }
    static func send(_ view: WidgetPanelView, _ type: NSEvent.EventType, _ point: CGPoint) {
        let event = NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [], timestamp: 0, windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        switch type { case .leftMouseDown: view.mouseDown(with: event); case .leftMouseDragged: view.mouseDragged(with: event); case .mouseMoved: view.mouseMoved(with: event); default: view.mouseUp(with: event) }
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        quick(); sound(); weather(); cities(); swipe(); clock(); timer(); usage(); batteries(); days(); yearlyOff(); statusRelease(); memoryPanelOpensWhole(); ponds(); status(); disks(); settingsPage(); samples()
        print("通过 \(checks) 项")
    }

    // MARK: 快速控制

    static func quick() {
        var dark = false, icons = true, night: Bool? = false, done: [String] = []
        SystemSwitches.shared.backend = .init(isDark: { dark }, setDark: { dark = $0; done.append("深色") }, showsDesktopIcons: { icons }, setDesktopIcons: { icons = $0; done.append("图标") },
                                              isNightShift: { night }, setNightShift: { night = $0; done.append("夜览") }, lock: { done.append("锁屏") }, startScreenSaver: { done.append("屏保") })
        let center = KeepAwakeCenter.shared
        var widget: QuickControlsWidget? = QuickControlsWidget(module: ShelfModule(kind: ShelfModule.quickControls, span: 2))
        var redrawn = 0, saved: [Int?] = []
        widget!.onContentChange = { redrawn += 1 }
        widget!.onModuleChange = { [weak widget] module, _ in saved.append(module.minutes); widget?.module = module }

        for span in [1, 2] {
            for x in [0.15, 0.38, 0.62, 0.88] { for y in [0.3, 0.7] { check(widget!.activate(unit: CGPoint(x: x, y: y), span: span), "点栏上哪里都只展开面板") } }
        }
        check(!center.isOn && !dark && icons && done.isEmpty && redrawn == 0, "点栏上不切换任何开关")
        check(!widget!.actsOnClick && widget!.menuItems().isEmpty, "单击就是展开，右键里不用再放一项")

        let view = widget!.makePanelContent(width: 272) as! QuickControlsPanelView, window = host(view)
        let full = view.fittingSize.height
        press(view, "防休眠"); check(center.isOn && redrawn > 0, "面板里开防休眠，栏上的圆钮要重画")
        press(view, "防休眠"); check(!center.isOn, "再点一下关")
        press(view, "深色模式"); check(dark, "面板里切深色模式")
        press(view, "桌面图标"); check(!icons && widget!.state(.icons) == "已隐藏", "面板里切桌面图标")
        press(view, "锁屏"); check(done.last == "锁屏", "面板里锁屏")
        press(view, "夜览"); check(night == true && zone(view, "夜览")?.value == "开着", "面板里切夜览")
        press(view, "屏幕保护"); check(done.last == "屏保", "面板里开屏幕保护")
        press(view, "30 分钟"); check(center.isOn && center.minutes == 30 && saved == [30], "选时长就打开并记住")
        check(zone(view, "30 分钟")?.isOn == true && zone(view, "一直")?.isOn == false, "正开着的那一档选中")
        press(view, "防休眠"); check(!center.isOn, "再点关掉")
        press(view, "防休眠"); check(center.minutes == 30, "再开沿用上次的时长")
        night = nil; check(zone(view, "夜览") == nil && view.fittingSize.height == full, "不支持夜览的 Mac 不出现这一项")
        window.close()
        widget = nil; check(!center.isOn, "小组件移走了就关掉")
        let controller = DockWidgetController(), old = ShelfModule(kind: "keep-awake", span: 1), clock = ShelfModule(kind: ShelfModule.clock, span: 1)
        controller.sync([old, clock])
        check(DockWidgetController.kind("keep-awake") == nil && controller.widget(for: old.id) == nil && controller.widget(for: clock.id) != nil, "旧布局里的防休眠不再显示，别的照常")
        controller.sync([])
    }

    // MARK: 声音

    static func sound() {
        let speaker = AudioDevice(id: 1, name: "本机扬声器", symbol: "laptopcomputer"), screen = AudioDevice(id: 2, name: "显示器", symbol: "display"), mic = AudioDevice(id: 3, name: "本机麦克风", symbol: "mic.fill")
        let widget = SoundWidget(module: ShelfModule(kind: ShelfModule.sound, span: 2), live: false)
        var sent: [AudioCommand] = []
        widget.send = { sent.append($0) }
        let state = AudioState(outputs: [speaker, screen], inputs: [mic], output: 1, input: 3, volume: 0.5, isMuted: false, canMute: true)
        widget.receive(state)
        check(widget.summary == "声音：本机扬声器 50%", "悬停提示写设备和音量")
        widget.scroll(0.1); check(sent == [.volume(0.6)] && widget.state.volume == 0.6, "滚动调音量，画面马上跟")
        widget.receive(state); check(widget.state.volume == 0.6, "系统慢半拍的回报不让滑块往回跳")
        widget.scroll(5); check(sent.last == .volume(1), "最多到头")
        spin(0.45); widget.receive(state); check(widget.state.volume == 0.5, "过了一会儿听系统的")
        widget.toggleMute(); check(sent.last == .mute(true) && widget.summary.hasSuffix("静音"), "静音")
        widget.scroll(0.02); check(sent.last == .volume(0.02) && !widget.state.isMuted, "静音时往上推，从零开始变响")
        widget.toggleMute(); let muted = sent.count
        widget.scroll(-0.1); check(sent.count == muted && widget.state.isMuted, "静音时往下推，不把音量清零")
        widget.toggleMute()

        spin(0.45); widget.receive(state)
        let view = widget.makePanelContent(width: 272) as! SoundPanelView, window = host(view)
        let slider = zone(view, "音量")!.rect
        send(view, .leftMouseDown, CGPoint(x: slider.minX + slider.width * 0.25, y: slider.midY)); check(sent.last == .volume(0.25), "点滑块跳过去")
        send(view, .leftMouseDragged, CGPoint(x: slider.maxX + 80, y: slider.midY - 60)); check(sent.last == .volume(1), "按住拖出去也跟着，到头为止")
        send(view, .leftMouseUp, CGPoint(x: slider.maxX + 80, y: slider.midY))
        press(view, "显示器"); check(sent.last == .output(2), "换输出设备")
        press(view, "本机麦克风"); check(sent.last == .input(3), "换输入设备")
        var other = state; other.output = 2; other.volume = nil; other.canMute = false
        widget.receive(other)
        let before = sent.count; widget.scroll(0.1); widget.toggleMute()
        check(sent.count == before && zone(view, "音量") == nil && zone(view, "静音") == nil, "显示器的音量调不了，不给滑块和静音")
        check(zone(view, "显示器")?.isOn == true, "正在用的打勾")
        window.close()

        func describe(_ name: String, _ uid: String, _ transport: UInt32, _ input: Bool) -> AudioDevice { AudioDeviceEngine.describe(id: 9, name: name, uid: uid, transport: transport, input: input, isLaptop: true) }
        check(describe("MacBook Pro扬声器", "BuiltInSpeakerDevice", kAudioDeviceTransportTypeBuiltIn, false).name == "本机扬声器", "内建扬声器的叫法")
        check(describe("MacBook Pro麦克风", "BuiltInMicrophoneDevice", kAudioDeviceTransportTypeBuiltIn, true).name == "本机麦克风", "内建麦克风的叫法")
        check(describe("外接耳机", "BuiltInHeadphoneOutputDevice", kAudioDeviceTransportTypeBuiltIn, false) == AudioDevice(id: 9, name: "外接耳机", symbol: "headphones"), "插着的耳机用原名")
        check(describe("某某的 AirPods Pro", "x", kAudioDeviceTransportTypeBluetooth, false).symbol == "airpodspro", "AirPods Pro 的图标")
        // 图标名写错时系统只是不画，这里逐个确认。
        for name in ["laptopcomputer", "desktopcomputer", "headphones", "airpodspro", "airpodsmax", "airpods", "homepod.fill", "iphone", "mic.fill", "display", "airplayaudio", "hifispeaker.fill", "speaker.wave.2.fill", "speaker.slash.fill", "speaker.fill",
                     "timer", "stopwatch.fill", "bell.fill", "play.fill", "pause.fill", "location.fill", "chevron.left", "magnifyingglass"] + QuickControlsWidget.Control.allCases.map(\.symbol)
                     + [0, 1, 3, 45, 51, 56, 61, 65, 71, 95].flatMap({ [WeatherReport.symbol($0, isDay: true), WeatherReport.symbol($0, isDay: false)] }) {
            check(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "系统没有图标 \(name)")
        }
    }

    // MARK: 天气

    static func weather() {
        let widget = WeatherWidget(module: ShelfModule(kind: ShelfModule.weather, span: 2), live: false)
        var saved: [String?] = []
        widget.onModuleChange = { [weak widget] module, _ in saved.append(module.places?.first?.name); widget?.module = module }
        let view = widget.makePanelContent(width: 272) as! WeatherPanelView, window = host(view)
        var resized = 0; view.onHeightChange = { resized += 1 }
        widget.store.fill(nil, city: "", problem: .noPlace)
        check(widget.face.note == "选个城市" && zone(view, "用当前位置") != nil, "没选城市时给两个选择")
        view.search = { query in query == "断网" ? try { throw URLError(.notConnectedToInternet) }() : query == "杭州" ? [ShelfPlace(name: "杭州", region: "浙江", latitude: 30.2, longitude: 120.2)] : [] }
        press(view, "选城市")
        guard let picker = view.picker else { preconditionFailure("没有出现输入框") }
        check(view.subviews.contains { $0 is NSTextField }, "有输入框")
        picker.find("断网"); spin(0.6); check(picker.message == .failed, "连不上写清楚")
        picker.find("没有这个地方"); spin(0.6); check(picker.message == .empty, "找不到写清楚")
        picker.find("杭"); picker.find("杭州"); spin(0.6); check(picker.results.map(\.name) == ["杭州"], "停下输入才找")
        press(view, "杭州"); check(saved == ["杭州"] && view.picker == nil && view.subviews.isEmpty, "选中后存下并收起输入框")

        widget.store.fill(sample(), city: "杭州", problem: nil)
        check(widget.summary == "杭州：晴 24°" && widget.face.note == "杭州" && zone(view, "杭州 24°")?.order == nil, "只有一个时不能拖；栏上写气温和城市")
        check(resized > 0, "内容变了面板跟着改高度")
        var wet = sample(); wet.code = 61
        widget.store.fill(wet, city: "杭州", problem: .offline)
        check(widget.face.note == "小雨", "下雨时写天气")
        window.close()
        check(PlaceDirectory.unique([ShelfPlace(name: "杭州", latitude: 30.25, longitude: 120.17), ShelfPlace(name: "杭州", latitude: 30.29, longitude: 120.16), ShelfPlace(name: "杭州", latitude: 31, longitude: 100)], limit: 6).count == 2, "同一个地方不列两遍")
    }

    static func cities() {
        let widget = WeatherWidget(module: ShelfModule(kind: ShelfModule.weather, span: 2), live: false)
        widget.onModuleChange = { [weak widget] module, _ in widget?.module = module }
        let view = widget.makePanelContent(width: 300) as! WeatherPanelView, window = host(view)
        func names() -> [String] { widget.tabs.map(\.name) }
        func city(_ name: String, _ latitude: Double) -> ShelfPlace { ShelfPlace(name: name, latitude: latitude, longitude: 100) }
        func fill(_ degrees: Double, _ name: String) { var report = sample(); report.temperature = degrees; widget.seenStore.fill(report, city: name, problem: nil) }
        widget.store.fill(nil, city: "", problem: .noPlace)
        check(widget.tabs.isEmpty && zone(view, "加一个城市") == nil, "还没选看哪里时没有标签")
        fill(24, "杭州")
        check(names() == ["杭州"] && widget.module.places == nil && zone(view, "杭州 24°")?.isOn == true, "只看当前位置时也有它的标签")
        widget.add(city("东京", 35.7))
        check(names() == ["杭州", "东京"] && widget.module.places?.first?.isHere == true && widget.summary == "杭州：晴 24°" && widget.seenIndex == 1, "加城市时留着当前位置，面板里看新加的，栏上不变")
        fill(6, "东京"); widget.add(city("伦敦", 51.5)); fill(9, "伦敦")
        check(widget.summary == "杭州：晴 24°" && names() == ["杭州", "东京", "伦敦"], "栏上是排第一的那个")
        press(view, "东京 6°")
        check(widget.summary == "杭州：晴 24°" && widget.seenStore.city == "东京" && zone(view, "东京 6°")?.isOn == true && zone(view, "伦敦 9°")?.isOn == false, "点标签只是看看，栏上不变")
        widget.add(city("伦敦", 51.5)); check(names().count == 3 && widget.seenIndex == 2, "加过的不重复加，直接看它")
        let items = widget.menuItems()
        check(items.map(\.title) == ["刷新", "", "杭州", "东京", "伦敦"] && items.map { $0.state == .on } == [false, false, true, false, false], "右键勾着栏上那个")
        choose(items[4]); check(names() == ["伦敦", "杭州", "东京"] && widget.summary == "伦敦：晴 9°" && widget.seenIndex == 0, "右键选一个就排到最前、显示在栏上")
        drag(view, "东京 6°", onto: "伦敦 9°"); check(names() == ["东京", "伦敦", "杭州"] && widget.summary == "东京：晴 6°", "把标签拖到最前，栏上换成它")
        drag(view, "东京 6°", onto: "杭州 24°"); check(names() == ["伦敦", "杭州", "东京"], "往后拖")
        check(widget.seenStore.city == "伦敦", "松手不算点一下")
        press(view, "杭州 24°"); widget.panelVisibilityChanged(false); check(widget.seenIndex == 0, "面板收起后回到栏上那个")
        guard let chip = zone(view, "东京 6°") else { preconditionFailure("没有标签") }
        check(zone(view, "去掉东京") == nil, "平时没有减号")
        send(view, .mouseMoved, CGPoint(x: chip.rect.midX, y: chip.rect.midY)); press(view, "去掉东京")
        check(names() == ["伦敦", "杭州"] && widget.summary.hasPrefix("伦敦"), "去掉别的城市，栏上的不变")
        widget.remove(0); check(names() == ["杭州"] && widget.summary == "杭州：晴 24°", "去掉第一个，栏上换成下一个")
        widget.remove(0); check(names() == ["杭州"], "至少留一个")
        for index in 0..<8 { widget.add(city("城市\(index)", Double(index))) }
        check(names().count == ShelfModule.maxWeatherPlaces && zone(view, "加一个城市") == nil, "存满后没有加号")
        check(view.zones.allSatisfy { $0.rect.maxX <= view.width }, "标签放不下时换行")
        window.close()

        var old = ShelfModule(kind: ShelfModule.weather, span: 2); old.places = [city("洛杉矶", 34)]
        let single = WeatherWidget(module: old, live: false)
        check(single.tabs.map(\.name) == ["洛杉矶"] && !single.hasHere, "原来存的城市照常用")
    }

    /// 造一次滚动：phase 1 起手、2 途中、4 松手。
    static func wheel(dx: Double = 0, dy: Double = 0, phase: Int64 = 0, momentum: Int64 = 0, precise: Bool = true) -> NSEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line, wheelCount: 2, wheel1: Int32(dy), wheel2: Int32(dx), wheel3: 0)!
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase); event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        event.timestamp = CGEventTimestamp(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        return NSEvent(cgEvent: event)!
    }
    /// 手指横着划过 distance，分十步，最后停一下再松手。
    static func fling(_ view: NSView, _ distance: Double, dy: Double = 0) {
        view.scrollWheel(with: wheel(phase: 1))
        for _ in 0..<10 { spin(0.008); view.scrollWheel(with: wheel(dx: distance / 10, dy: dy / 10, phase: 2)) }
        spin(0.1); view.scrollWheel(with: wheel(phase: 4))
    }
    static func swipe() {
        var module = ShelfModule(kind: ShelfModule.weather, span: 2)
        module.places = [("杭州", 30.0), ("东京", 35), ("伦敦", 51)].map { ShelfPlace(name: $0.0, latitude: $0.1, longitude: 100) }
        let widget = WeatherWidget(module: module, live: false)
        for index in 0..<3 { widget.store(at: index).fill(index == 2 ? nil : sample(), city: module.places![index].name, problem: index == 2 ? .offline : nil) }
        let view = widget.makePanelContent(width: 272) as! WeatherPanelView, window = host(view)
        window.orderFrontRegardless(); spin(0.05)
        let first = widget.seenStore, high = view.fittingSize.height
        var heights: [CGFloat] = []; view.onHeightChange = { heights.append(view.fittingSize.height) }
        fling(view, -40); check(view.pager.isActive && widget.seenIndex == 0, "划一小段弹回")
        spin(0.7); check(!view.pager.isActive && view.subviews.isEmpty, "弹回后撤掉图层")
        fling(view, -160); check(widget.seenIndex == 1 && widget.store === first, "往左划看下一个城市，栏上不变")
        fling(view, -160); check(widget.seenIndex == 2 && view.pager.isActive, "还没停稳就接着划")
        check(heights.last.map { $0 < high } == true, "内容少的城市面板跟着变矮")
        spin(0.7); check(!view.pager.isActive && zone(view, "再试一次") != nil, "停稳后按钮能点")
        fling(view, -200); check(widget.seenIndex == 2, "最后一个再划弹回"); spin(0.7)
        fling(view, 20, dy: -160); check(widget.seenIndex == 2 && !view.pager.isActive, "竖着划不换")
        view.scrollWheel(with: wheel(dx: 90, momentum: 2)); check(widget.seenIndex == 2, "惯性不算")
        view.scrollWheel(with: wheel(dy: 1, precise: false)); check(widget.seenIndex == 1, "滚轮往上一格看上一个")
        view.scrollWheel(with: wheel(dy: 1, precise: false)); check(widget.seenIndex == 1, "一下滚好几格只换一个")
        press(view, "伦敦"); check(widget.seenIndex == 2 && !view.pager.isActive, "滑动途中点标签照样有用")
        fling(view, 160); widget.module.places = [module.places![1]]; check(!view.pager.isActive && widget.seenIndex == 0, "滑动途中城市变了马上停稳")
        fling(view, 160); check(!view.pager.isActive, "只有一个城市时不动")
        window.close()
    }

    // MARK: AI 用量

    static func usage() {
        let now = Date(), used: [AIService: Double] = [.claude: 0.63, .codex: 0.41, .grok: 0.88], asked = Counter()
        let store = AIUsageStore { service in
            asked.add()
            if service == .antigravity { return .failed("没登录") }
            return .reading(AIUsageReading(windows: [AIUsageWindow(minutes: 300, used: used[service]!, resetsAt: now.addingTimeInterval(7200))], date: now))
        }
        let widget = AIUsageWidget(module: ShelfModule(kind: ShelfModule.aiUsage, span: 2), store: store)
        var messages: [String] = [], redrawn = 0
        widget.onModuleChange = { [weak widget] module, message in messages.append(message); widget?.module = module }
        widget.onContentChange = { redrawn += 1 }
        // 第二个共用同一份用量。
        var second: AIUsageWidget? = AIUsageWidget(module: ShelfModule(kind: ShelfModule.aiUsage, span: 1, display: "codex"), store: store)
        var secondRedrawn = 0; second!.onContentChange = { secondRedrawn += 1 }
        store.refresh(); spin(0.3)
        check(asked.value == 4 && redrawn > 0 && secondRedrawn > 0 && second!.summary.hasPrefix("Codex 5 小时用了 41%"), "放两个只问一遍，两个都更新")
        weak let gone = second; second = nil; store.refresh(); spin(0.3)
        check(gone == nil && asked.value == 8, "移除的那个放掉，剩下的照常更新")

        // 玻璃菜单里连着勾：菜单不收，勾选跟着变，项数和高度不变。
        let menu = NSMenu(); menu.autoenablesItems = false
        for item in widget.menuItems() { menu.addItem(item) }
        let grown = DockGrownMenu(id: "用量", menu: menu), size = grown.size
        func item(_ title: String) -> NSMenuItem { menu.items.first { $0.title == title }! }
        func ticked() -> [String] { menu.items.filter { $0.state == .on }.map(\.title) }
        func pick(_ title: String) { check(grown.performKeepingOpen(item(title)), "点“\(title)”菜单不收") }
        check(menu.items.map(\.title) == ["刷新", "", "Claude", "Codex", "Grok", "Antigravity", "", "只显示用得最多的"], "右键列出四家")
        check(ticked() == ["Claude", "Codex", "Grok", "Antigravity", "只显示用得最多的"] && widget.summary.hasPrefix("Grok 5 小时用了 88%"), "默认是四家里用得最多的")
        pick("Grok"); check(widget.summary.hasPrefix("Claude 5 小时用了 63%") && widget.module.display == "top:claude,codex,antigravity", "去掉一家，在剩下的里挑最多的")
        pick("只显示用得最多的"); pick("Antigravity")
        check(widget.face == .all([.init(service: .claude, percent: 63, remaining: "2小时"), .init(service: .codex, percent: 41, remaining: "2小时")]) && ticked() == ["Claude", "Codex"], "两家一起看，带多久恢复")
        check(messages.last == "AI 用量改为显示Claude、Codex。", "日志写明是哪几家")
        pick("Claude"); check(widget.summary.hasPrefix("Codex 5 小时用了 41%") && !item("只显示用得最多的").isEnabled, "只看一家时没有“用得最多的”")
        let count = messages.count; pick("Codex"); check(ticked() == ["Codex"] && messages.count == count, "最后一家去不掉")
        pick("Antigravity"); pick("Codex"); check(widget.face == .empty(.antigravity, "问不到"), "这家没有数字时写明问不到")
        for name in ["Claude", "Codex", "Grok"] { pick(name) }
        check(widget.module.display == "all" && widget.summary == "AI 用量：Claude 63%，Codex 41%，Grok 88%，Antigravity 问不到", "全部勾上，逐家读出")
        check(grown.size == size && !grown.performKeepingOpen(item("刷新")), "菜单大小不变，别的项点了照常收起")

        for count in 2...4 { for span in [1, 2] { for percent in [7, 100, nil] {
            let cells = AIService.allCases.prefix(count).map { AIUsageTile.Cell(service: $0, percent: percent, remaining: "6天23小时") }
            let image = DockWidgetDrawing.image(size: CGSize(width: span == 2 ? 76 : 37, height: 37)) { AIUsageTile.draw(.all(cells), in: $0, span: span) }
            let bitmap = image.representations.first as? NSBitmapImageRep
            check((bitmap?.colorAt(x: 40, y: 74)?.alphaComponent ?? 0) > 0.9 && (bitmap?.colorAt(x: 1, y: 1)?.alphaComponent ?? 1) < 0.02, "\(count) 家时画得出来")
        } } }

        usageWindows(now)

        // 从设置或右键再放一个。
        let controller = DockWidgetController(), kind = DockWidgetController.kind(ShelfModule.aiUsage)!
        check(!kind.single && controller.newModule(kind).module.display == nil && controller.newModule(kind).beside == nil, "第一个看用得最多的")
        var first = ShelfModule(kind: ShelfModule.aiUsage, span: 1, display: "claude"); first.after = "app:/示例.app"
        controller.sync([first])
        let next = controller.newModule(kind)
        check(next.module.display == "codex" && next.module.span == 1 && next.module.after == first.after && next.beside == first.uuid, "再放一个看还没放的那家，大小照旧，挨着放")
        controller.sync([first, next.module]); check(controller.newModule(kind).module.display == "grok", "第三个接着换一家")
        check((controller.widget(for: first.id) as? AIUsageWidget)?.summary != nil && AIUsageStore.shared === AIUsageStore.shared, "共用一份用量")
        controller.sync([])
    }
    /// 选定看哪个额度：面板里点一行、设置里选，以及选定的那个暂时没有数字。
    static func usageWindows(_ now: Date) {
        let given = FiveHours(now.addingTimeInterval(7200))
        let store = AIUsageStore { service in
            func window(_ scope: String?, _ minutes: Int, _ used: Double, _ reset: Date) -> AIUsageWindow { .init(scope: scope, minutes: minutes, used: used, resetsAt: reset) }
            let week = now.addingTimeInterval(3 * 86400), (fiveHours, hasFiveHours) = given.value
            switch service {
            case .claude: return .reading(.init(plan: "Max", windows: [window(nil, 300, 0.12, fiveHours), window(nil, 10080, 0.4, week)], date: now))
            case .codex: return .reading(.init(windows: (hasFiveHours ? [window(nil, 300, 0.2, fiveHours)] : []) + [window(nil, 10080, 0.3, week)], date: now))
            case .grok: return .missing
            case .antigravity: return .reading(.init(windows: [window("Gemini", 300, 0.09, fiveHours), window("Gemini", 10080, 0.08, week), window("Claude", 300, 0, week), window("Claude", 10080, 0.65, week)], date: now))
            }
        }
        let widget = AIUsageWidget(module: ShelfModule(kind: ShelfModule.aiUsage, span: 2), store: store)
        var messages: [String] = []
        widget.onModuleChange = { [weak widget] module, message in messages.append(message); widget?.module = module }
        store.refresh(); spin(0.3)
        check(widget.summary.hasPrefix("Antigravity Claude 7 天用了 65%"), "没选时照旧是用得最多的，悬停写明是哪个额度")

        let view = widget.makePanelContent(width: 308) as! AIUsagePanelView, height = view.fittingSize.height
        let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 308, height: height), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = NSView(); window.contentView?.addSubview(view)
        view.place(in: CGRect(x: 0, y: 0, width: 308, height: height))
        func press(_ service: AIService, _ id: String) {
            let rect = view.rows.first { $0.service == service && $0.id == id }!.rect
            view.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: view.convert(CGPoint(x: rect.midX, y: rect.midY), to: nil), modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        func lit() -> [String] { view.content.sections.flatMap { section in section.rows.filter(\.isPicked).map { section.service.rawValue + " " + $0.id } } }
        check(view.rows.count == 8 && lit().isEmpty, "八个额度都能点，没选时不铺底色")
        press(.antigravity, "Gemini:300")
        check(widget.face == .usage(.antigravity, percent: 9, remaining: "2小时") && lit() == ["antigravity Gemini:300"] && view.fittingSize.height == height, "点一行，栏上马上看它，面板不变高")
        check(widget.choiceTitle == "Antigravity Gemini 5 小时" && messages.last == "AI 用量固定显示 Antigravity Gemini 5 小时额度。", "设置里和日志写明是哪个")
        press(.codex, "300"); check(widget.face == .usage(.codex, percent: 20, remaining: "2小时") && lit() == ["codex 300"], "单看时点别家就换过去")
        press(.codex, "300")
        check(widget.summary.hasPrefix("Antigravity Claude 7 天用了 65%") && lit().isEmpty && widget.module.display == nil && widget.module.usageWindows == nil && widget.module.usageBefore == nil, "再点一下回到点之前：四家里用得最多的，中间点过的也不留")
        // 并排时只换那一家的那一格，再点一下别家不动；点没勾的那家是加进来，再点一下去掉。
        widget.setLeadingOnly(false); widget.toggle(.antigravity); press(.antigravity, "Gemini:300"); press(.claude, "300")
        check(widget.choice.services.contains(.antigravity) && lit() == ["claude 300", "antigravity Gemini:300"], "点没勾的那家，并排加上它")
        press(.claude, "300"); check(widget.choice.services.contains(.antigravity) && lit() == ["antigravity Gemini:300"], "取消一家，后加的那家还在")
        press(.antigravity, "Gemini:300"); check(widget.face == .all([.init(service: .claude, percent: 40, remaining: "3天"), .init(service: .codex, percent: 30, remaining: "3天")]) && widget.module.usageBefore == nil, "取消后加的那家，回到原来两家")
        widget.toggle(.antigravity); widget.pick("Gemini:300", of: .antigravity); press(.claude, "300")
        check(widget.face == .all([.init(service: .claude, percent: 12), .init(service: .codex, percent: 30), .init(service: .antigravity, percent: 9)]) && lit() == ["claude 300", "antigravity Gemini:300"], "并排时各看各的额度")
        // 设置里选不改勾了哪几家。
        check(widget.windowOptions(.antigravity).map(\.title) == ["用得最多的", "Gemini 5 小时", "Gemini 7 天", "Claude 5 小时", "Claude 7 天"] && widget.windowOptions(.grok).isEmpty, "设置里列出这家全部额度")
        widget.pick("300", of: .codex); widget.pick(nil, of: .claude); widget.setLeadingOnly(true)
        check(widget.face == .usage(.claude, percent: 40, remaining: "3天"), "只显示最多的时，按各家选定的额度比")
        press(.codex, "10080"); press(.codex, "300")
        // 到了恢复时间、新数字还没来；以及这家不再给出它：都不拿别的额度顶替。
        given.value.reset = now.addingTimeInterval(-60); store.refresh(); spin(0.3)
        check(widget.face == .empty(.codex, "已恢复"), "过了恢复时间写已恢复")
        given.value.isGiven = false; store.refresh(); spin(0.3)
        check(widget.face == .empty(.codex, "没有这项") && widget.windowOptions(.codex).map(\.isOn) == [false, false, true], "没有这个额度时写明，设置里仍看得出选的是它")
        window.close()
    }
    /// 假的 5 小时额度：什么时候恢复，Codex 还给不给。
    private final class FiveHours: @unchecked Sendable {
        private let lock = NSLock(); private var stored: (reset: Date, isGiven: Bool)
        init(_ reset: Date) { stored = (reset, true) }
        var value: (reset: Date, isGiven: Bool) {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var count = 0
        func add() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    static func sample() -> WeatherReport {
        let now = Date()
        return WeatherReport(temperature: 23.6, feels: 25, humidity: 38, wind: 12, code: 0, isDay: true,
                             hours: (0..<8).map { .init(start: now.addingTimeInterval(Double($0) * 3600 - 600), temperature: 24 - Double($0), code: $0 > 4 ? 61 : 0, isDay: $0 < 2, rain: $0 * 10) },
                             days: (0..<5).map { .init(start: now.addingTimeInterval(Double($0) * 86400), code: $0, high: 24 - Double($0), low: 13, rain: 0) }, zone: .current, fetched: now)
    }

    // MARK: 时钟

    static func clock() {
        let widget = ClockWidget(module: ShelfModule(kind: ShelfModule.clock, span: 2))
        widget.onModuleChange = { [weak widget] module, _ in widget?.module = module }
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!, now = Date(timeIntervalSince1970: 1_798_016_040)
        widget.now = { now }
        check(ClockWidget.time(now, zone: shanghai, twelve: false) == "16:54", "24 小时制")
        check(ClockWidget.time(now, zone: shanghai, twelve: true) == "4:54" && ClockWidget.time(now, zone: shanghai, twelve: true, half: true) == "下午4:54", "12 小时制")
        check(!ClockWidget.usesTwelveHours(Locale(identifier: "zh_CN")) && ClockWidget.usesTwelveHours(Locale(identifier: "en_US")), "跟系统的小时制")
        let view = widget.makePanelContent(width: 272) as! ClockPanelView, window = host(view)
        let empty = view.fittingSize.height
        press(view, "加一个城市")
        view.picker?.find("纽"); spin(0.1)
        check(view.picker?.results.first?.name == "纽约", "按中文找城市")
        view.picker?.find("tokyo"); spin(0.1); check(view.picker?.results.first?.name == "东京", "按英文也能找")
        press(view, "东京"); check(widget.module.places?.map(\.name) == ["东京"] && view.fittingSize.height == empty + 114 && widget.shown.isHome, "列出本机和新加的，栏上仍是本机")
        let place = widget.module.places![0]
        widget.add(place); check(widget.module.places?.count == 1, "不重复加")
        for name in ["纽约", "伦敦", "巴黎", "悉尼", "旧金山"] { widget.add(PlaceDirectory.clockPlaces(name)[0]) }
        check(widget.module.places?.count == 6 && zone(view, "加一个城市") == nil, "满六个收起加号")
        let home = PlaceDirectory.cityName(.current)
        check(zone(view, home)?.isOn == true && zone(view, "去掉\(home)") == nil, "栏上那个标出来")
        let before = widget.summary
        drag(view, "东京", onto: home)
        check(widget.shown.name == "东京" && widget.spots[1].isHome && widget.summary != before && !widget.summary.contains("东京"), "把东京拖到最前，栏上换成东京的时间，不写城市名")
        check(widget.menuItems().filter { $0.state == .on }.map(\.title) == ["东京"], "右键勾着栏上那个")
        choose(widget.menuItems().first { $0.title == home }!); check(widget.shown.isHome && widget.summary == before, "右键换回本机")
        hover(view, home); check(zone(view, "去掉\(home)") == nil, "本机不能去掉")
        let row = zone(view, "东京")!.rect
        send(view, .mouseMoved, CGPoint(x: row.minX + 60, y: row.midY)); press(view, "去掉东京")
        check(widget.module.places?.contains(place) == false && zone(view, "加一个城市") != nil, "停在一行上能去掉")
        for place in widget.module.places ?? [] where place.timeZone != nil { widget.remove(place) }
        check(widget.module.places == nil, "都去掉后不留空列表")
        window.close()

        // 再放一个：城市照抄，显示还没放上去的。
        for (name, make) in [(ShelfModule.clock, { ShelfPlace(name: $0, timeZone: $1) }), (ShelfModule.weather, { ShelfPlace(name: $0, region: $1, latitude: 1, longitude: 2) })] as [(String, (String, String) -> ShelfPlace)] {
            let controller = DockWidgetController(), kind = DockWidgetController.kind(name)!
            var first = ShelfModule(kind: name, span: 1); first.places = [make("东京", "Asia/Tokyo"), make("巴黎", "Europe/Paris")]
            controller.sync([first])
            let next = controller.newModule(kind)
            func shown(_ module: ShelfModule) -> String? { name == ShelfModule.clock ? module.clockPlaces.first?.name : module.places?.first?.name }
            check(!kind.single && DockWidgetController.isRepeatable(name) && next.beside == first.uuid && next.module.span == 1, "时钟和天气能再放一个")
            check(shown(first) == (name == ShelfModule.clock ? "当前位置" : "东京") && shown(next.module) == (name == ShelfModule.clock ? "东京" : "巴黎"), "再放一个显示下一个城市")
            controller.sync([])
        }
    }

    // MARK: 计时器

    static func timer() {
        var now = Date(timeIntervalSince1970: 1_800_000_000), rings: [Bool] = [], redrawn = 0, saved: [Int?] = []
        let widget = TimerWidget(module: ShelfModule(kind: ShelfModule.timer, span: 2))
        widget.now = { now }; widget.ring = { rings.append($0) }
        widget.onContentChange = { redrawn += 1 }
        widget.onModuleChange = { [weak widget] module, _ in saved.append(module.seconds); widget?.module = module }
        check(widget.face == .init(time: "5:00", length: 300), "默认五分钟")
        check(widget.activate(unit: nil, span: 2) == false && widget.face.isRunning, "点一下开始，不展开面板")
        redrawn = 0; now += 0.3; widget.tick(); now += 0.3; widget.tick()
        check(redrawn == 0, "写的字没变就不重画")
        now += 0.5; widget.tick(); check(redrawn == 1, "过了一秒重画一次")
        now += 76.9; widget.tick(); check(widget.face.time == "3:42" && widget.face.part == 0.74, "剩下的时间和占比")
        _ = widget.activate(unit: nil, span: 2); now += 100
        check(widget.summary == "计时器：3:42，已暂停", "再点一下暂停")
        _ = widget.activate(unit: nil, span: 2); widget.choose(.stopwatch); now += 222.01; widget.tick()
        check(widget.face.isFinished && widget.mode == .countdown && rings == [true], "到点响铃，并换回计时器")
        widget.tick(); check(rings == [true], "只响一次")
        _ = widget.activate(unit: nil, span: 2); check(rings.last == false && widget.face == .init(time: "5:00", length: 300), "点一下停铃，回到开始前")
        var opened = 0; widget.onOpenRequest = { opened += 1 }
        let items = widget.menuItems()
        check(items.map(\.title) == ["5 分钟", "10 分钟", "25 分钟", "打开计时器…"], "右键是常用时长")
        widget.choose(.stopwatch); choose(items[1]); check(widget.mode == .countdown && widget.face.time == "10:00" && widget.face.isRunning, "选了时长马上开始")
        now += 60; widget.tick(); choose(items[0]); check(widget.face.time == "5:00" && widget.face.isRunning, "走着时再选，从头来过")
        choose(items[3]); check(opened == 1 && widget.face.isRunning, "打开面板不影响计时")
        widget.reset(); saved = []

        let view = widget.makePanelContent(width: 272) as! TimerPanelView, window = host(view)
        press(view, "25 分钟"); check(saved == [1500] && zone(view, "25 分钟")?.isOn == true, "选常用时长并记住")
        press(view, "加 30 秒"); check(widget.countdown.length == 1530, "自定义加 30 秒")
        press(view, "开始"); check(zone(view, "暂停") != nil && zone(view, "重置") != nil, "走着时是暂停和重置")
        press(view, "重置"); check(zone(view, "重置") == nil && widget.face.part == nil, "重置")
        press(view, "秒表"); press(view, "开始"); now += 65; widget.tick(); press(view, "分段")
        check(widget.stopwatch.laps == [65] && widget.face.time == "1:05", "秒表记分段")
        press(view, "暂停"); press(view, "重置"); check(widget.stopwatch.laps.isEmpty, "秒表重置")
        window.close()
    }

    // MARK: 系统状态和外接磁盘的面板

    static func hover(_ view: WidgetPanelView, _ label: String) {
        guard let zone = zone(view, label) else { preconditionFailure("找不到“\(label)”") }
        send(view, .mouseMoved, CGPoint(x: zone.rect.midX, y: zone.rect.midY))
    }

    /// 两块屏各有一条应用栏时，同一个小组件在两边都要有水。
    static func ponds() {
        for span in [1, 2] {
            let controller = DockWidgetController(), module = ShelfModule(kind: ShelfModule.systemStatus, span: span)
            controller.sync([module])
            guard let widget = controller.widget(for: module.id) as? SystemStatusWidget else { preconditionFailure("要有系统状态") }
            func read(_ used: UInt64) { widget.receive(.init(time: 1, cpu: 0.2, memoryUsed: used, memoryTotal: 100, downloadPerSecond: 0, uploadPerSecond: 0, topApps: [])) }
            func item() -> DockDisplayItem { controller.displayItems(position: .bottom, iconSize: 37)[0] }
            read(50)
            let first = item(); var bars = [DockMotionIcon(item: first), DockMotionIcon(item: first)]
            func water(_ icon: DockMotionIcon) -> CALayer? { icon.layer?.sublayers?.first { $0.mask != nil } }
            check(water(bars[0]) != nil && water(bars[1]) != nil && water(bars[0]) !== water(bars[1]), "两条应用栏上都有水")
            let before = bars.map { water($0)! }, level = before.map { $0.sublayers![0].mask!.position.y }
            read(70); for icon in bars { icon.update(item()) }
            check(zip(bars, before).allSatisfy { water($0) === $1 }, "读数变了还是原来那份水，波浪不断")
            check(zip(before, level).allSatisfy { $0.sublayers![0].mask!.position.y > $1 + 3 }, "两边的水位一起涨")
            bars.removeLast(); read(40); bars[0].update(item())
            check(water(bars[0])!.sublayers![0].mask!.position.y < level[0], "拔掉一块屏后另一边照常")
            controller.sync([])
        }
    }

    static func status() {
        let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder")[0]
        guard let other = NSWorkspace.shared.runningApplications.first(where: { $0.activationPolicy == .regular && $0.bundleIdentifier != "com.apple.finder" }) else { preconditionFailure("要有一个正在运行的 App") }
        let gigabyte: UInt64 = 1_073_741_824, name = finder.localizedName ?? "", otherName = other.localizedName ?? ""
        func sample(_ first: pid_t, _ second: pid_t, battery: Bool = true) -> SystemStatusSample {
            .init(time: 1, cpu: 0.28, memoryUsed: 10 * gigabyte, memoryTotal: 16 * gigabyte, downloadPerSecond: 0, uploadPerSecond: 0, topApps: [.init(pid: first, cpu: 0.2), .init(pid: second, cpu: 0.1)],
                  topMemory: [.init(pid: first, bytes: 2 * gigabyte), .init(pid: second, bytes: gigabyte)], battery: battery ? .init(level: 0.8, isCharging: false) : nil)
        }
        let view = SystemStatusPanelView(width: 272, display: .memory), window = host(view)
        check(view.fittingSize.height == 20, "没有读数时一行字")
        view.update(sample(other.processIdentifier, finder.processIdentifier))
        check(view.fittingSize.height == 100 + 8 + 86 + 23 + 68, "一池水、三行读数、占用最高")
        let list = view.list
        check(zone(list, otherName)?.value == "2.0 GB" && zone(list, "退出“\(name)”") == nil, "按内存排；访达不能退出")
        hover(list, "退出“\(otherName)”"); check(list.hovered == "quit-\(other.processIdentifier)", "指针停在退出上才亮")
        view.update(sample(finder.processIdentifier, other.processIdentifier))
        check(list.hovered == nil && zone(list, "退出“\(otherName)”")?.needsHover == true, "排名变了，等指针再动才算")
        check(view.scroll.frame.height == list.frame.height, "放得下就不用滚")
        // 行多时只露出六行半，其余滚着看；滚的时候次序不动。
        func many(_ count: Int) -> SystemStatusSample { var many = sample(finder.processIdentifier, other.processIdentifier); many.topMemory = (0..<count).map { .init(pid: $0 == 0 ? other.processIdentifier : finder.processIdentifier, bytes: UInt64(count - $0) * gigabyte) }; return many }
        view.update(many(20))
        check(view.fittingSize.height == 100 + 8 + 86 + 23 + 199 && list.frame.height == 608 && list.entries.count == 20, "二十个 App 只露出六行半")
        spin(0.5); view.scrollWheel(with: wheel(dy: -3, precise: false)); spin(0.3)
        let moved = view.scroll.contentView.bounds.minY
        check(moved > 0, "指针在读数上滚也是滚列表")
        view.scroll.contentView.scroll(to: CGPoint(x: 0, y: 409)); view.update(many(12))
        check(list.entries.count == 20, "正在滚时次序不动")
        spin(0.5); view.update(many(12)); check(list.entries.count == 12 && view.scroll.contentView.bounds.maxY <= list.frame.height, "停下再排，行少了不会滚过头")
        for _ in 0..<3 { view.scrollWheel(with: wheel(dy: -3, precise: false)) } // 到底后传回来的不会来回转。
        // 只核对标记，不去点真实 App 的退出；没亮时点了不算，用外接磁盘的推出来试。
        window.close()
        let all = SystemStatusPanelView(width: 272, display: .all)
        all.update(sample(finder.processIdentifier, other.processIdentifier)); check(all.fittingSize.height == 92 + 8 + 86 + 23 + 68, "全局状态两池水")
        all.update(sample(finder.processIdentifier, other.processIdentifier, battery: false)); check(all.fittingSize.height == 92 + 8 + 60 + 23 + 68, "没有电池就少一行")
    }

    static func disks() {
        let a = ExternalDisk(url: URL(fileURLWithPath: "/检查甲"), name: "甲", free: 40_000_000_000, total: 100_000_000_000), b = ExternalDisk(url: URL(fileURLWithPath: "/检查乙"), name: "乙", free: 0, total: 0)
        let view = DiskPanelView(width: 272), window = host(view)
        var opened: [String] = [], ejected: [[String]] = []
        view.onOpen = { opened.append($0.name) }; view.onEject = { ejected.append($0.map(\.name)) }
        view.update(disks: [a], ejecting: []); check(view.fittingSize.height == 72 && zone(view, "全部推出") == nil, "一个磁盘没有全部推出")
        view.update(disks: [a, b], ejecting: []); check(view.fittingSize.height == 190, "两个磁盘")
        press(view, "推出“甲”"); check(ejected.isEmpty && opened.isEmpty, "没亮的推出点了不算，也不打开")
        hover(view, "推出“甲”"); press(view, "推出“甲”"); check(ejected == [["甲"]] && opened.isEmpty, "只推出这一个")
        press(view, "乙"); check(opened == ["乙"], "点卡片在访达打开")
        hover(view, "推出“乙”"); view.update(disks: [b], ejecting: []); check(view.hovered == nil, "行换了位置就不亮")
        view.update(disks: [a, b], ejecting: ["/检查甲"]); check(zone(view, "推出“甲”") == nil && zone(view, "推出“乙”") != nil, "正在推出的没有按钮")
        press(view, "全部推出"); check(ejected.last == ["甲", "乙"], "全部推出")
        window.close()
    }

    // MARK: 设备电量

    static func batteries() {
        let store = DeviceBatteryStore { [] }
        let widget = BatteryWidget(module: ShelfModule(kind: ShelfModule.batteries, span: 2), store: store)
        spin(0.2)
        var redrawn = 0, messages: [String] = []
        widget.onContentChange = { redrawn += 1 }
        widget.onModuleChange = { [weak widget] module, message in messages.append(message); widget?.module = module }
        check(!widget.isShown && widget.summary == "设备电量", "没连设备时不在栏上")
        store.receive(BatteryWidget.sample)
        check(widget.isShown && redrawn == 1 && widget.summary == "AirPods Pro 82%，妙控鼠标 64%，妙控键盘 17%", "连上后出现")
        let view = widget.makePanelContent(width: 272) as! BatteryPanelView, window = host(view)
        let row = zone(view, "妙控键盘")
        check(view.fittingSize.height == 194 && row?.value == "17%，该充电了" && row?.press == nil, "每个设备一行")

        let menu = NSMenu(); menu.autoenablesItems = false
        for item in widget.menuItems() { menu.addItem(item) }
        let grown = DockGrownMenu(id: "电量", menu: menu)
        func pick(_ title: String) { check(grown.performKeepingOpen(menu.items.first { $0.title == title }!), "点“\(title)”菜单不收") }
        pick("妙控键盘"); check(widget.visible.map(\.name) == ["AirPods Pro", "妙控鼠标"] && messages == ["设备电量不再显示妙控键盘。"], "去掉一个")
        check(zone(view, "妙控键盘") != nil, "展开仍列出全部")
        pick("AirPods Pro"); pick("妙控鼠标"); check(widget.visible.map(\.name) == ["妙控鼠标"] && menu.items.map(\.state) == [.off, .on, .off], "最后一个去不掉")
        store.receive([BatteryWidget.sample[0]]); check(!widget.isShown, "勾着的都断开了就不在栏上")
        check(widget.menuItems().isEmpty, "只有一个设备时没什么可选")
        window.close()
        for devices in [[BatteryWidget.sample[2]], Array(BatteryWidget.sample.prefix(2)), BatteryWidget.sample] {
            for span in [1, 2] { drawn("设备电量", span) { BatteryWidget.draw(DeviceBattery.shown(devices, hidden: [], span: span), in: $0, span: span) } }
        }
    }
    static func drawn(_ name: String, _ span: Int, _ draw: @escaping (CGRect) -> Void) {
        let bitmap = DockWidgetDrawing.image(size: CGSize(width: span == 2 ? 76 : 37, height: 37), draw: draw).representations.first as? NSBitmapImageRep
        check((bitmap?.colorAt(x: 40, y: 74)?.alphaComponent ?? 0) > 0.9 && (bitmap?.colorAt(x: 1, y: 1)?.alphaComponent ?? 1) < 0.02, "\(name)画得出来")
    }

    // MARK: 系统状态

    static func statusRelease() {
        weak var removed: SystemStatusWidget?
        autoreleasepool {
            let widget = SystemStatusWidget(module: ShelfModule(kind: ShelfModule.systemStatus, span: 1))
            removed = widget; spin(0.2)
        }
        spin(0.3)
        check(removed == nil, "移除后释放，不再采样")
    }

    /// 内存面板一展开就是完整的：列表、高度、图标都齐，后面更新数字时高度不变。用真实读数，只读不改。
    static func memoryPanelOpensWhole() {
        var module = ShelfModule(kind: ShelfModule.systemStatus, span: 1); module.display = SystemStatusWidget.Display.memory.rawValue
        let widget = SystemStatusWidget(module: module)
        spin(1)
        var resized = 0; widget.onPanelContentChange = { resized += 1 }
        let started = ProcessInfo.processInfo.systemUptime
        let view = widget.makePanelContent(width: 272) as! SystemStatusPanelView
        let cost = (ProcessInfo.processInfo.systemUptime - started) * 1000, height = view.fittingSize.height, count = view.list.entries.count
        print(String(format: "内存面板准备 %.1f 毫秒，%d 个 App，高 %.0f", cost, count, height))
        check(count > 0 && !view.scroll.isHidden, "第一下就有 App 占用")
        check(cost < 100, "准备得够快，点了不觉得慢")
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            check(view.list.entries.allSatisfy { $0.app.bundleURL.map { DockWidgetIconCache.shared.icon(forFile: $0.path) {} != nil } ?? true }, "图标已经备好")
        }
        let window = host(view)
        widget.receive(SystemStatusSample(time: 1, cpu: 0.2, memoryUsed: 1, memoryTotal: 2, downloadPerSecond: 0, uploadPerSecond: 0, topApps: []))
        check(view.list.entries.count == count, "展开前那次读数晚到，列表不会被清掉")
        widget.panelVisibilityChanged(true); spin(2.5); widget.panelVisibilityChanged(false)
        check(resized == 0 && view.fittingSize.height == height, "展开后高度不再变")
        window.close()
    }

    // MARK: 日期倒计时

    /// 往年起每年重复的日子，今年已经过了：关掉重复后换成下一次那天，不会消失。
    static func yearlyOff() {
        let now = CountdownDay.calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 10))!
        let widget = DayWidget(module: DockWidgetController.kind(ShelfModule.days)!.newModule()); widget.now = { now }
        widget.days = [CountdownDay(name: "生日", year: 2025, month: 12, day: 20, yearly: true)]
        var saved: [CountdownDay] = []; widget.onDaysChange = { days, _ in saved = days }
        let view = widget.makePanelContent(width: 272) as! DayPanelView, window = host(view)
        press(view, "生日"); press(view, "每年重复"); press(view, "完成")
        check(saved.first.map { [$0.year, $0.month, $0.day] } == [2027, 12, 20] && saved.first?.yearly == false, "关掉每年重复后换成下一次那天")
        window.close()
    }

    static func days() {
        let calendar = CountdownDay.calendar, now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 10))!
        let controller = DockWidgetController(), kind = DockWidgetController.kind(ShelfModule.days)!
        var saved: [CountdownDay] = [], modules = [controller.newModule(kind).module], messages: [String] = [], opened: [String] = []
        func widget(_ index: Int) -> DayWidget { let one = controller.widget(for: modules[index].id) as! DayWidget; one.now = { now }; return one }
        func sync() { controller.sync(modules, days: saved) }
        controller.onDaysChange = { days, message in saved = days; messages.append(message); sync() }
        controller.onModuleChange = { module, message in modules[modules.firstIndex { $0.uuid == module.uuid }!] = module; messages.append(message); sync() }
        controller.onOpenRequest = { opened.append($0) }
        sync()
        check(!kind.single && widget(0).face == nil && widget(0).summary == "日期倒计时", "一开始没有日子")
        let view = widget(0).makePanelContent(width: 272) as! DayPanelView, window = host(view)
        check(view.editor != nil && zone(view, "12月22日") == nil && zone(view, "12月23日") != nil && zone(view, "上个月") == nil, "没有日子时直接填，过了的选不了")
        let height = view.fittingSize.height
        view.editor?.setName("  去云南  "); press(view, "下个月")
        check(view.editor!.page == (2027, 1) && view.fittingSize.height == height, "翻月时面板不变高")
        check(zone(view, "添加") == nil, "没点日期不能添加"); view.editor?.save(); check(saved.isEmpty, "没点日期按回车也不存")
        press(view, "1月4日"); press(view, "添加")
        check(saved.count == 1 && saved.first?.name == "去云南" && view.editor == nil && widget(0).face == .init(icon: .travel, name: "去云南", date: "01/04", days: 12), "加上一个")
        check(widget(0).summary == "去云南：还有 12 天" && zone(view, "去云南")?.value == "12 天，2027/01/04" && view.fittingSize.height == 140, "展开时栏上那个是大块，下面是添加")

        press(view, "添加日子"); press(view, "生日"); check(view.editor!.draft.yearly, "生日默认每年")
        press(view, "每年重复"); press(view, "纪念日"); check(!view.editor!.draft.yearly, "自己改过就不再替换")
        press(view, "生日"); press(view, "每年重复"); press(view, "下个月"); press(view, "1月19日"); press(view, "添加")
        check(saved.map(\.name) == ["去云南", "生日"] && zone(view, "生日")?.value == "27 天，2027/01/19，每年", "没填名字就用图标的名字")
        press(view, "去云南"); check(view.editor!.page == (2027, 1) && zone(view, "1月4日")?.isOn == true, "点一行修改")
        press(view, "返回"); check(view.editor == nil && saved.count == 2, "返回不改")

        let items = widget(0).menuItems()
        check(items.map(\.title) == ["添加日子", "", "最近的一个", "去云南", "生日"] && items[2].state == .on, "右键选看哪一个")
        _ = items[4].target?.perform(items[4].action, with: items[4])
        check(widget(0).face?.name == "生日" && messages.last == "日期倒计时改为显示“生日”。", "定住一个")
        let next = controller.newModule(kind); modules.append(next.module); sync()
        check(next.beside == modules[0].uuid && widget(1).face?.name == "去云南", "再放一个看另一个日子")
        let add = widget(1).menuItems()[0]; _ = add.target?.perform(add.action, with: add)
        check(opened == [modules[1].id] && (widget(1).makePanelContent(width: 272) as! DayPanelView).editor != nil, "右键添加直接进填写")
        press(view, "生日"); press(view, "删除"); check(saved.map(\.name) == ["去云南"] && widget(0).face?.name == "去云南", "删掉定住的，换回最近的")
        let first = widget(0)
        first.now = { calendar.date(byAdding: .day, value: 12, to: now)! }; first.changed(); check(first.summary == "去云南：今天", "当天写今天")
        first.now = { calendar.date(byAdding: .day, value: 13, to: now)! }; first.changed(); check(first.face == nil, "过了不再显示")
        window.close(); controller.sync([])
        for face in [DayWidget.Face.sample, .init(icon: .birthday, name: "外婆八十大寿生日", date: "04/30", days: 1280), .init(icon: .show, name: "演唱会", date: "02/06", days: 0), nil] {
            for span in [1, 2] { drawn("日期倒计时", span) { DayWidget.draw(face, in: $0, span: span) } }
        }
    }

    // MARK: 设置里的小组件页

    /// 加减、换大小、选中谁；配置是假的，不碰真实布局。
    static func settingsPage() {
        for kind in DockWidgetController.kinds {
            check(kind.single != DockWidgetController.isRepeatable(kind.kind), "\(kind.name) 能不能多放前后一致")
            check(DockWidgetController.canAdd(kind, to: []), "\(kind.name) 没放时能加")
            check(kind.kind == ShelfModule.systemStatus || DockWidgetController.canAdd(kind, to: [kind.newModule()]) == !kind.single, "\(kind.name) 放了一个后能不能再加")
        }
        var conf = ShelfConfiguration(items: [], position: .bottom)
        conf.modules = []
        let widgets = DockWidgetController(); var settings: SettingsWindowController!
        func sync() { widgets.sync(conf.modules ?? []); settings.model.configuration = conf; settings.model.refreshStage() }
        settings = SettingsWindowController(widgets: widgets, actions: .init(change: { _, _ in }, size: { _, _ in }, magnification: { _, _ in }, glass: { _, _ in }, display: { _, _ in }, groups: { _ in }, dissolve: { _ in }, createGroup: { _ in nil },
            addWidget: { kind, span in
                var (module, beside) = widgets.newModule(kind)
                if let span { module.span = span }
                conf.modules!.insert(module, at: beside.flatMap { id in conf.modules!.firstIndex { $0.uuid == id } }.map { $0 + 1 } ?? conf.modules!.count)
                sync(); return module.id
            }, updateWidget: { module, _ in conf.modules![conf.modules!.firstIndex { $0.uuid == module.uuid }!] = module; sync() },
            removeWidget: { id in conf.modules!.removeAll { $0.id == id }; sync() }, toggleLogin: {}, testAgentNotice: { _ in }))
        let model = settings.model, status = DockWidgetController.kind(ShelfModule.systemStatus)!, shortcuts = DockWidgetController.kind(ShelfModule.shortcuts)!
        model.page = .widgets; sync()
        check(model.selectedModule == nil && model.selectedKind.kind == DockWidgetController.kinds[0].kind && model.sizes.map(\.span) == [1, 2], "什么都没放时也看得到第一种的各种大小")

        model.select(shortcuts)
        check(model.selectedModule == nil && conf.modules!.isEmpty && model.sizes.map(\.span) == [1, 2, 4], "点没放的卡片只看样子，不会放上去")
        check(model.sizes[0].image.size.width < model.sizes[1].image.size.width && model.sizes[1].image.size.width < model.sizes[2].image.size.width && model.sizes.allSatisfy { $0.image.size.height == SettingsModel.previewBase }, "各种大小按真实宽度画")
        model.choose(span: 4)
        check(conf.modules!.map(\.span) == [4] && model.selectedModule?.kind == shortcuts.kind, "点一种大小就按这个大小放上去并选中")
        model.choose(span: 1)
        check(conf.modules!.map(\.span) == [1], "放着的点另一种大小就换过去")
        let button = widgets.widget(for: model.selectedWidgetID!) as! ShortcutsWidget
        button.onModuleChange = { module, _ in conf.modules![0] = module; sync() }
        button.assign("示例", slot: 0); check(conf.modules![0].shortcuts == ["示例"] && button.name(at: 0) == "示例", "设置里能选快捷指令")
        button.assign(nil, slot: 0); check(conf.modules![0].shortcuts == nil, "设置里能清除快捷指令")

        model.addWidget(status); model.addWidget(status)
        let shown = conf.modules!.filter { $0.kind == status.kind }
        check(shown.map(SystemStatusWidget.display(of:)) == [.memory, .cpu] && !DockWidgetController.canAdd(status, to: conf.modules!), "系统状态再加一个看另一项，两项都有了不再给加")
        check(DockWidgetController.canAdd(status, to: Array(shown.prefix(1))) && widgets.newModule(status).beside == shown[1].uuid, "只放一个时还能加，挨着放")
        model.select(shown[0].id); model.removeWidget(status)
        check(conf.modules!.filter { $0.kind == status.kind }.map(\.id) == [shown[1].id] && model.selectedWidgetID == shown[1].id, "减号去掉选中的那个，换选同一种的另一个")
        check(DockWidgetController.canAdd(status, to: conf.modules!) && SystemStatusWidget.display(of: widgets.newModule(status).module) == .memory, "去掉内存后再加又是内存")
        model.removeWidget(status)
        check(model.selectedModule == nil && model.selectedKind.kind == status.kind && model.sizes.count == 2, "去掉最后一个后留在这一种，随时能放回来")
        model.select(shortcuts); model.removeWidget(status)
        check(conf.modules!.count == 1, "没放的种类点减号不动别的")

        conf.position = .left; sync()
        check(model.sizes.map(\.span) == [1], "左右两侧只有一种大小")
        model.choose(span: 1); check(conf.modules!.count == 1, "左右两侧点大小不重复添加")

        let menu = StatusMenu.bar(NSMenu(), kinds: DockWidgetController.kinds, modules: [ShelfModule(kind: ShelfModule.systemOverview, span: 2)]) { _ in }
        let items = menu.items[0].submenu!.items
        check(items.first { $0.title == "全局状态" }?.isEnabled == false && items.first { $0.title == "系统状态" }?.isEnabled == true, "右键菜单里全局状态只能放一个")
        conf.modules = [ShelfModule(kind: ShelfModule.clock, span: 2), ShelfModule(kind: ShelfModule.timer, span: 1)]; conf.position = .bottom
        widgets.sync(conf.modules!)
        let fresh = SettingsModel(widgets: widgets, actions: model.actions)
        fresh.configuration = conf; fresh.page = .widgets
        check(fresh.selectedWidgetID == conf.modules![0].id, "打开时选中栏上第一个")
        conf.modules = []; sync()

        let finder = AppReference(path: "/System/Library/CoreServices/Finder.app", name: "Finder", bundleIdentifier: "com.apple.finder")
        let name = FileManager.default.displayName(atPath: finder.path)
        check(ShelfAppActions.displayName(finder) == (name as NSString).deletingPathExtension, "显示系统里的名字")
        check(ShelfAppActions.displayName(AppReference(path: "/不存在/Second.app", name: "微信二", bundleIdentifier: nil)) == "微信二", "App 不在了用存下的名字")
    }

    // MARK: 登记和样例

    static func samples() {
        for kind in [ShelfModule.quickControls, ShelfModule.sound, ShelfModule.weather, ShelfModule.clock, ShelfModule.timer] {
            guard let entry = DockWidgetController.kind(kind) else { preconditionFailure("\(kind) 没有登记") }
            check(entry.single != DockWidgetController.isRepeatable(kind) && entry.spans == [1, 2] && entry.newModule().span == 2, "\(entry.name) 能选小号中号，默认中号，能不能多放前后一致")
            for span in entry.spans {
                let image = DockWidgetDrawing.image(size: CGSize(width: span == 2 ? 76 : 37, height: 37)) { entry.sample($0, span, 37) }
                let bitmap = image.representations.first as? NSBitmapImageRep
                check((bitmap?.colorAt(x: 40, y: 74)?.alphaComponent ?? 0) > 0.9, "\(entry.name) 的样例画出来了")
                check((bitmap?.colorAt(x: 1, y: 1)?.alphaComponent ?? 1) < 0.02, "\(entry.name) 的投影不碰画布边")
            }
        }
    }
}
