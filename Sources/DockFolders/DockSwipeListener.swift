import CoreGraphics
import Foundation

/// 只听触控板的三指滑动，不拦截、不改动；手势一开始就告诉调度中心探针。
/// 窗口服务的事件比全局监听（要经过主线程）早到，也带方向和阶段。
final class DockSwipeListener: @unchecked Sendable {
    /// 三指滑动的事件类型与字段，公开头文件里没有。
    private static let dockSwipe: UInt32 = 30
    private static let direction = CGEventField(rawValue: 123)!
    private static let phase = CGEventField(rawValue: 132)!

    private let onSwipe: @Sendable (_ direction: Int64, _ phase: Int64) -> Void
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var stopped = false

    init(onSwipe: @escaping @Sendable (_ direction: Int64, _ phase: Int64) -> Void) { self.onSwipe = onSwipe }

    func start() {
        // 线程持有监听器，停下来才放开，回调里的指针始终有效。
        let thread = Thread { self.run() }
        thread.name = "io.daliang.dockfolders.swipe-listener"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        let (tap, loop) = lock.withLock { stopped = true; return (self.tap, self.runLoop) }
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let loop { CFRunLoopStop(loop) }
    }

    private func run() {
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                          eventsOfInterest: CGEventMask(1) << CGEventMask(Self.dockSwipe),
                                          callback: { _, type, event, info in
                                              if let info { Unmanaged<DockSwipeListener>.fromOpaque(info).takeUnretainedValue().handle(type, event) }
                                              return Unmanaged.passUnretained(event)
                                          }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return }
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, source, .commonModes)
        let shouldRun = lock.withLock { () -> Bool in
            self.tap = tap; self.runLoop = loop
            return !stopped
        }
        if shouldRun { CGEvent.tapEnable(tap: tap, enable: true) }
        while !lock.withLock({ stopped }) { CFRunLoopRunInMode(.defaultMode, 60, false) }
        CFRunLoopRemoveSource(loop, source, .commonModes)
        CFMachPortInvalidate(tap)
        lock.withLock { self.tap = nil; self.runLoop = nil }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = lock.withLock({ stopped ? nil : self.tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        guard type.rawValue == Self.dockSwipe else { return }
        onSwipe(event.getIntegerValueField(Self.direction), event.getIntegerValueField(Self.phase))
    }
}
