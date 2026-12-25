import AppKit
import ApplicationServices
import Darwin

struct NativeDockTile: Equatable, Sendable {
    var frame: CGRect
    var title: String
}

enum NativeDockGeometry {
    /// 系统 Dock 栏的 AXList 矩形，转换为 AppKit 坐标。只读。
    /// 系统 Dock 外框和各图标（AppKit 坐标）。名称标签只为有标题的图标出现，间隔块不计入。
    /// 只要外框时不逐个读图标。
    static func readNativeDock(includesTiles: Bool = true) -> (frame: CGRect, tiles: [NativeDockTile])? {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return nil }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.25)
        func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
            var result: AnyObject?
            return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
        }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        func frame(of element: AXUIElement) -> CGRect? {
            guard let positionValue = value(element, kAXPositionAttribute), let sizeValue = value(element, kAXSizeAttribute) else { return nil }
            var origin = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin)
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
            guard size.width > 1, size.height > 1 else { return nil }
            return CGRect(x: origin.x, y: primaryHeight - origin.y - size.height, width: size.width, height: size.height)
        }
        guard let children = value(app, kAXChildrenAttribute) as? [AXUIElement],
              let list = children.first(where: { (value($0, kAXRoleAttribute) as? String) == "AXList" }),
              let listFrame = frame(of: list) else { return nil }
        guard includesTiles else { return (listFrame, []) }
        let tiles = (value(list, kAXChildrenAttribute) as? [AXUIElement] ?? []).compactMap { item -> NativeDockTile? in
            guard let title = value(item, kAXTitleAttribute) as? String, !title.isEmpty, let tileFrame = frame(of: item) else { return nil }
            return NativeDockTile(frame: tileFrame, title: title)
        }
        return (listFrame, tiles)
    }


    /// 系统 Dock 主窗口的中心（AppKit 坐标；藏着时读不到辅助功能外框，窗口也标为不在屏上，但位置仍指向所在屏）。
    /// 要取全系统窗口列表，负载高时上百毫秒（10-23 卡顿栈里在主线程 13 次共约 2.2 秒），调用方放在后台线程。
    static func dockWindowCenter() -> CGPoint? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let dockLevel = Int(CGWindowLevelForKey(.dockWindow))
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        for window in list where (window[kCGWindowOwnerName as String] as? String).map({ ["Dock", "程序坞"].contains($0) }) == true
            && (window[kCGWindowLayer as String] as? Int) == dockLevel {
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let cg = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            return CGPoint(x: cg.midX, y: primaryHeight - cg.midY)
        }
        return nil
    }

    @MainActor static func screen(containing point: CGPoint?) -> NSScreen? {
        guard let point else { return nil }
        return NSScreen.screens.first { $0.frame.contains(point) }
    }

    /// 目标屏对应边上不与其他屏相接的一段，返回其中点（AppKit 坐标）。
    static func exposedEdgePoint(on screen: NSScreen, orientation: DockPosition, near pointer: CGPoint? = nil) -> CGPoint? {
        let frame = screen.frame
        let others = NSScreen.screens.map(\.frame).filter { $0 != frame }
        let segments = NativeDockPlacement.exposedSegments(on: frame, otherFrames: others, position: orientation)
        let usable = segments.filter { $0.upperBound - $0.lowerBound >= 40 }
        if let pointer {
            let axis = orientation == .bottom ? pointer.x : pointer.y
            guard usable.contains(where: { $0.contains(axis) }) else { return nil }
            switch orientation {
            case .bottom: return CGPoint(x: pointer.x, y: frame.minY)
            case .left: return CGPoint(x: frame.minX, y: pointer.y)
            case .right: return CGPoint(x: frame.maxX - 1, y: pointer.y)
            }
        }
        guard let best = usable.max(by: { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }) else { return nil }
        let middle = (best.lowerBound + best.upperBound) / 2
        switch orientation {
        case .bottom: return CGPoint(x: middle, y: frame.minY)
        case .left: return CGPoint(x: frame.minX, y: middle)
        case .right: return CGPoint(x: frame.maxX - 1, y: middle)
        }
    }

    /// 在边缘外侧持续推指针，让系统 Dock 按原生规则迁移到该屏，随后把指针放回原处。
    /// 进行中的推边：退出时要停下并把指针放回原处，否则进程退出后指针停在屏幕边上（10-24 实测遇到）。
    private final class PushState: @unchecked Sendable {
        let lock = NSLock()
        var cancelled = false
        var original: CGPoint?
    }
    private static let pushState = PushState()

    static func push(at point: CGPoint, orientation: DockPosition, restorePointer: Bool, count: Int = 40) {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let quartz = CGPoint(x: point.x, y: orientation == .bottom ? primaryHeight - point.y - 1 : primaryHeight - point.y)
        let original = CGEvent(source: nil)?.location
        pushState.lock.withLock { pushState.cancelled = false; pushState.original = restorePointer ? original : nil }
        for index in 0..<count {
            // 退出时 cancelPush 已先放回一次；这里可能刚又推了一下，停下前再放回一次。
            if pushState.lock.withLock({ pushState.cancelled }) {
                if restorePointer, let original { CGWarpMouseCursorPosition(original); CGAssociateMouseAndMouseCursorPosition(1) }
                return
            }
            guard let event = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition:
                    CGPoint(x: quartz.x + CGFloat(index % 2), y: quartz.y), mouseButton: .left) else { continue }
            switch orientation {
            case .bottom: event.setIntegerValueField(.mouseEventDeltaY, value: 8)
            case .left: event.setIntegerValueField(.mouseEventDeltaX, value: -8)
            case .right: event.setIntegerValueField(.mouseEventDeltaX, value: 8)
            }
            event.post(tap: .cghidEventTap)
            usleep(12_000)
        }
        let restore = pushState.lock.withLock { () -> CGPoint? in defer { pushState.original = nil }; return pushState.original }
        if let restore { CGWarpMouseCursorPosition(restore); CGAssociateMouseAndMouseCursorPosition(1) }
    }

    /// 开始退出时调用：停下进行中的推边，把借用的指针放回原处。
    static func cancelPush() {
        let restore = pushState.lock.withLock { () -> CGPoint? in
            pushState.cancelled = true
            defer { pushState.original = nil }
            return pushState.original
        }
        if let restore { CGWarpMouseCursorPosition(restore); CGAssociateMouseAndMouseCursorPosition(1) }
    }
}

/// 系统 Dock 图标尺寸的即时读写：CoreDock 私有接口，取值为 (尺寸 - 16) / 112，不重启 Dock。
/// 系统按向下取整生效（34 会成 33），写入时补一点余量。改完系统 Dock 会弹出来，调用方要随即重新开启自动隐藏。
enum CoreDockTileSize {
    private typealias Getter = @convention(c) () -> Float
    private typealias Setter = @convention(c) (Float) -> Void

    static func get() -> Double? {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CoreDockGetTileSize") else { return nil }
        return 16 + Double(unsafeBitCast(symbol, to: Getter.self)()) * 112
    }

    @discardableResult
    static func set(_ size: Double) -> Bool {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CoreDockSetTileSize") else { return false }
        unsafeBitCast(symbol, to: Setter.self)(Float((min(max(size, 16), 128) - 16 + 0.01) / 112))
        return true
    }
}

/// 系统 Dock 自动隐藏的即时开关：CoreDock 私有接口（系统偏好里的开关同样走它），不重启 Dock。
enum CoreDockAutoHide {
    private typealias Setter = @convention(c) (UInt8) -> Void
    /// 找不到接口时返回 false。
    @discardableResult
    static func set(_ enabled: Bool) -> Bool {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CoreDockSetAutoHideEnabled") else { return false }
        unsafeBitCast(symbol, to: Setter.self)(enabled ? 1 : 0)
        return true
    }
    private typealias Getter = @convention(c) () -> UInt8
    /// 系统 Dock 此刻的开关；找不到接口时返回 nil。
    static func get() -> Bool? {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "CoreDockGetAutoHideEnabled") else { return nil }
        return unsafeBitCast(symbol, to: Getter.self)() != 0
    }
}

/// 藏系统 Dock 并核对它真的收下了。系统 Dock 停在全屏页面上时会不理“重新打开自动隐藏”（12-22 实测），
/// 退出全屏后就露在应用栏后面；所以每次都回读，没收下就等退出全屏再试。只重试本应用自己发起的隐藏，
/// 用户另外关掉自动隐藏时不干预。
@MainActor
final class DockAutoHideKeeper {
    private let set: (Bool) -> Bool
    private let get: () -> Bool?
    /// 目标屏此刻在全屏页面上：先不试。
    private let isBlocked: () -> Bool
    /// 退出、换模式、正在挪屏时不许动。
    private let isAllowed: () -> Bool
    private let onRetry: (String) -> Void
    private let interval: TimeInterval
    private var check: DispatchWorkItem?
    private var attempts = 0
    private(set) var isPending = false

    init(interval: TimeInterval = 0.5, set: @escaping (Bool) -> Bool = CoreDockAutoHide.set, get: @escaping () -> Bool? = CoreDockAutoHide.get,
         isBlocked: @escaping () -> Bool, isAllowed: @escaping () -> Bool, onRetry: @escaping (String) -> Void) {
        self.interval = interval; self.set = set; self.get = get
        self.isBlocked = isBlocked; self.isAllowed = isAllowed; self.onRetry = onRetry
    }

    func hide() {
        attempts = 0; isPending = true
        _ = set(true)
        scheduleCheck()
    }

    /// 挪屏前临时露出来；找不到接口时返回 false。
    func reveal() -> Bool { cancel(); return set(false) }
    func cancel() { check?.cancel(); check = nil; isPending = false }

    /// 全屏状态变了：没藏好的话马上再试。
    func retryIfPending() {
        guard isPending, !isBlocked() else { return }
        attempts = 0
        verify()
    }

    private func scheduleCheck() {
        check?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.verify() }
        check = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func verify() {
        guard isPending else { return }
        guard isAllowed() else { cancel(); return }
        guard get() == false else { cancel(); return }
        // 全屏里试也没用，等 retryIfPending。
        guard !isBlocked() else { return }
        attempts += 1
        guard attempts <= 10 else { onRetry("系统 Dock 一直没有接受自动隐藏，停止重试。"); cancel(); return }
        if attempts == 1 { onRetry("系统 Dock 没有接受自动隐藏，已重新隐藏。") }
        _ = set(true)
        scheduleCheck()
    }
}
