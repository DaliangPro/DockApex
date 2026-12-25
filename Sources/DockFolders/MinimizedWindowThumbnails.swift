import AppKit
@preconcurrency import ScreenCaptureKit

/// 单个窗口的截取，窗口预览和最小化缩略图共用。不含阴影和指针；截到全透明的空画面当作没截到。
enum WindowCapture {
    static func image(of window: SCWindow, size: CGSize, longSide: CGFloat) async -> CGImage? {
        guard size.width > 20, size.height > 20 else { return nil }
        let scale = min(1, longSide / max(size.width, size.height))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(size.width * scale)); configuration.height = max(1, Int(size.height * scale))
        configuration.showsCursor = false; configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true; configuration.shouldBeOpaque = false
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window),
                                                                      configuration: configuration), hasVisiblePixels(image) else { return nil }
        return image
    }

    /// 缩到 8×8 看有没有不透明的点。
    static func hasVisiblePixels(_ image: CGImage) -> Bool {
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        return pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return true }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return stride(from: 3, to: buffer.count, by: 4).contains { buffer[$0] > 8 }
        }
    }
}

/// 最小化窗口在应用栏上的缩略图（2026-12-23 用户同意）：窗口最小化后、以及启动时已最小化的窗口，各自动截一张，
/// 只存在内存里；窗口还原、关闭或 App 退出就丢掉。没截到（没有录屏权限、空画面）时仍用装着 App 图标的窗口框。
@MainActor
final class MinimizedWindowThumbnails {
    static let shared = MinimizedWindowThumbnails()

    struct Target: Sendable {
        let id: String
        let number: CGWindowID
        let pid: pid_t
        let size: CGSize?
    }
    typealias Capture = @Sendable ([Target], @escaping @MainActor @Sendable (String, CGImage?) -> Void) async -> Void

    private enum State {
        /// 正在截，图标先不露面。
        case waiting
        /// 等太久了，先露出窗口框，截到再换。
        case late
        case ready(CGImage)
        case failed
    }
    private struct Entry {
        let number: CGWindowID
        let requestedAt: TimeInterval
        var state = State.waiting
        var composed: (source: ObjectIdentifier, image: NSImage)?
    }

    /// 平时约 0.05 秒截好；超过这个时间就不再等。
    static let patience: TimeInterval = 0.3
    /// 某个窗口的图标有变化（截好、没截到、等太久）。
    var onChange: ((String) -> Void)?
    private var entries: [String: Entry] = [:]
    private var queued: [Target] = []
    private let capture: Capture
    private var captured = 0, failures = 0, lateCount = 0, lastMilliseconds = 0.0, warmUpMilliseconds: Double?

    init(capture: @escaping Capture = MinimizedWindowThumbnails.captureWindows) { self.capture = capture }

    /// 这个窗口此刻该用的图标；isPending 表示马上就有画面，图标先占位不露面。第一次问到时开始截。
    func icon(for window: AppWindowInfo, app: AppReference, pid: pid_t) -> (image: NSImage, isPending: Bool) {
        let fallback = DockIconProvider.shared.minimizedWindowIcon(for: app)
        guard let number = window.cgWindowID else { return (fallback, false) }
        if entries[window.id]?.number != number { request(Target(id: window.id, number: number, pid: pid, size: window.quartzFrame?.size)) }
        guard let entry = entries[window.id] else { return (fallback, false) }
        switch entry.state {
        case .waiting: return (fallback, true)
        case .late, .failed: return (fallback, false)
        case .ready(let thumbnail):
            let source = DockIconProvider.shared.icon(for: app)
            if let composed = entry.composed, composed.source == ObjectIdentifier(source) { return (composed.image, false) }
            let image = Self.compose(thumbnail, appIcon: source, appearance: NSApp.effectiveAppearance)
            entries[window.id]?.composed = (ObjectIdentifier(source), image)
            return (image, false)
        }
    }

    /// 只留还最小化着的窗口。
    func keep(_ ids: Set<String>) {
        entries = entries.filter { ids.contains($0.key) }
        queued.removeAll { !ids.contains($0.id) }
    }

    /// 启动预热：截图组件第一次用要初始化约 0.2 秒，先对自己的一个小窗口截一次，不涉及别的窗口。
    func warmUp() {
        guard #available(macOS 14.4, *) else { return }
        // 垫在壁纸后面，看不到。
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 32, height: 32), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.ignoresMouseEvents = true; window.backgroundColor = .gray
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.minimumWindow)) + 1)
        window.collectionBehavior = [.stationary, .ignoresCycle]
        window.setAccessibilityElement(false)
        window.orderBack(nil)
        let number = CGWindowID(window.windowNumber)
        Task { [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            let succeeded = await Task.detached(priority: .utility) {
                guard CGPreflightScreenCaptureAccess(), let content = try? await SCShareableContent.currentProcess,
                      let own = content.windows.first(where: { $0.windowID == number }) else { return false }
                return await WindowCapture.image(of: own, size: own.frame.size, longSide: 32) != nil
            }.value
            window.close()
            if succeeded { self?.warmUpMilliseconds = (ProcessInfo.processInfo.systemUptime - start) * 1000 }
        }
    }

    /// 仅诊断：只记数量与耗时，不记窗口标题和画面。
    var summary: [String: Any] {
        ["held": entries.count, "captured": captured, "failed": failures, "late": lateCount,
         "lastMilliseconds": lastMilliseconds, "warmUpMilliseconds": warmUpMilliseconds as Any? ?? NSNull()]
    }

    private func request(_ target: Target) {
        entries[target.id] = Entry(number: target.number, requestedAt: ProcessInfo.processInfo.systemUptime)
        queued.append(target)
        // 同一次刷新里问到的几个窗口合成一批，只查一次窗口列表。
        if queued.count == 1 {
            Task { [weak self] in
                guard let self, !self.queued.isEmpty else { return }
                let batch = self.queued, capture = self.capture
                self.queued = []
                await capture(batch) { [weak self] id, image in
                    guard let number = batch.first(where: { $0.id == id })?.number else { return }
                    self?.finish(id, number: number, image: image)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let entry = self.entries[target.id], entry.number == target.number, case .waiting = entry.state else { return }
                self.entries[target.id]?.state = .late
                self.lateCount += 1
                self.onChange?(target.id)
            }
        }
    }

    private func finish(_ id: String, number: CGWindowID, image: CGImage?) {
        // 截的时候窗口已经还原或关掉，这张不要。
        guard let entry = entries[id], entry.number == number else { return }
        if let image {
            entries[id]?.state = .ready(image)
            captured += 1
            lastMilliseconds = (ProcessInfo.processInfo.systemUptime - entry.requestedAt) * 1000
        } else {
            entries[id]?.state = .failed
            failures += 1
        }
        onChange?(id)
    }

    /// 在后台截；按两倍大小截再缩小，字和线条不会断。缩小后的图是自己的位图，不占着截图服务的画面缓存。
    nonisolated private static func captureWindows(_ targets: [Target], deliver: @escaping @MainActor @Sendable (String, CGImage?) -> Void) async {
        await Task.detached(priority: .userInitiated) {
            // 没有权限时不去截，免得系统弹出授权询问。
            let content = CGPreflightScreenCaptureAccess()
                ? try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) : nil
            for target in targets {
                var image: CGImage?
                if let window = content?.windows.first(where: { $0.windowID == target.number && $0.owningApplication?.processID == target.pid }),
                   let full = await WindowCapture.image(of: window, size: target.size ?? window.frame.size, longSide: MinimizedThumbnailGeometry.longSide * 4) {
                    image = reduced(full)
                }
                await deliver(target.id, image)
            }
        }.value
    }

    nonisolated static func reduced(_ image: CGImage) -> CGImage? {
        let scale = min(1, MinimizedThumbnailGeometry.longSide * 2 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded())), height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    static func compose(_ thumbnail: CGImage, appIcon: NSImage, appearance: NSAppearance) -> NSImage {
        let side = MinimizedThumbnailGeometry.canvas
        return DockIconProvider.bitmapImage(size: NSSize(width: side, height: side), appearance: appearance) { _ in
            let rect = MinimizedThumbnailGeometry.imageRect(for: CGSize(width: thumbnail.width, height: thumbnail.height))
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.saveGState()
            // 很浅的影子，浅色窗口在浅色玻璃上也分得出边。
            context.setShadow(offset: CGSize(width: 0, height: -2), blur: 8, color: CGColor(gray: 0, alpha: 0.28))
            context.draw(thumbnail, in: rect)
            context.restoreGState()
            appIcon.draw(in: MinimizedThumbnailGeometry.badgeRect(for: rect))
        }
    }
}
