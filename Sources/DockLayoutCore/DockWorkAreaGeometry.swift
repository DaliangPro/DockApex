import Foundation
import CoreGraphics

struct DockWorkAreaZone: Equatable, Sendable {
    var displayUUID: String
    var screenFrame: CGRect
    var usableFrame: CGRect
    var reservedFrame: CGRect
    var position: DockPosition
    /// 系统 Dock 隐藏前留下的可用区域，供仍保持旧半屏/四分屏几何的窗口辨认。
    var reportedVisibleFrame: CGRect? = nil
}

struct DockWorkAreaAdjustment: Equatable, Sendable {
    var frame: CGRect
    var displayUUID: String
    /// 标准铺满/分屏/平铺几何可第一眼直接收短；仅因高度过半伸进占位的大窗仍做两次观察，避开缩放动画中间帧。
    var isTiled: Bool = true
}

/// 公开 AX 兼容避让的几何规则；不声称改变系统真正的 visibleFrame。
enum DockWorkAreaGeometry {
    enum WriteStep: Equatable { case size, position }

    /// AX 的位置以左上角为准。只改真正变化的属性，避免相同尺寸的写入再次触发 App 的缩放/平铺约束。
    static func writeSteps(from current: CGRect, to target: CGRect) -> [WriteStep] {
        let resize = abs(current.width - target.width) > 0.5 || abs(current.height - target.height) > 0.5
        let move = abs(current.minX - target.minX) > 0.5 || abs(current.maxY - target.maxY) > 0.5
        let shrinking = target.width <= current.width && target.height <= current.height
        return (shrinking ? [WriteStep.size, .position] : [.position, .size]).filter {
            $0 == .size ? resize : move
        }
    }

    /// 连续失败后降为低频重试，既不与 App 反复争抢，也不把短暂繁忙变成永久失效。
    static func retryDelay(after failures: Int) -> TimeInterval { failures >= 3 ? 30 : 1 }

    /// 隐藏系统 Dock 后 NSScreen 可能短暂保留其旧的底部或侧边占位。
    /// 兼容避让以整屏左右和底边为基准，只保留真实菜单栏/刘海所在的顶部边界。
    static func normalizedUsableFrame(screenFrame: CGRect, reportedVisibleFrame: CGRect) -> CGRect {
        guard screenFrame.width > 0, screenFrame.height > 0,
              reportedVisibleFrame.maxY.isFinite else { return screenFrame }
        let top = min(screenFrame.maxY, max(screenFrame.minY, reportedVisibleFrame.maxY))
        guard top > screenFrame.minY else { return screenFrame }
        return CGRect(x: screenFrame.minX, y: screenFrame.minY, width: screenFrame.width, height: top - screenFrame.minY)
    }

    /// `allowIntruding`：另外接纳“大窗口伸进应用栏”——不是铺满或平铺，但高度过半、没有越出可用区顶边，
    /// 只是靠栏的一边伸进了占位（例如 App 自己按别的占位摆出的窗口）。这类窗口离栏另一侧有空间就整体挪开，
    /// 没有空间才收短靠栏的一边。用户或 App 改回去后由调用方停止接纳，避免来回较劲。
    static func adjustedFrame(_ frame: CGRect, zones: [DockWorkAreaZone], tolerance: CGFloat = 12,
                              allowIntruding: Bool = false) -> DockWorkAreaAdjustment? {
        guard frame.width >= 280, frame.height >= 160,
              frame.origin.x.isFinite, frame.origin.y.isFinite, frame.width.isFinite, frame.height.isFinite else { return nil }
        let ranked = zones.sorted { intersectionArea(frame, $0.screenFrame) > intersectionArea(frame, $1.screenFrame) }
        guard let zone = ranked.first, intersectionArea(frame, zone.screenFrame) >= frame.width * frame.height * 0.96 else { return nil }
        let tiled = isFilledOrTiled(frame, usableFrame: zone.usableFrame, tolerance: tolerance)
            || previousUsableFrame(for: zone).map({ isFilledOrTiled(frame, usableFrame: $0, tolerance: tolerance) }) == true
        let intruding = !tiled && allowIntruding && isLargeWindow(frame, zone: zone, tolerance: tolerance)
        guard tiled || intruding else { return nil }
        var target = frame
        switch zone.position {
        case .bottom:
            let inset = frame.minY - zone.screenFrame.minY
            guard inset >= -tolerance,
                  frame.minY < zone.reservedFrame.maxY - 1 else { return nil }
            // 小间距属于平铺外边距；较大的旧系统 Dock 占位只补足差额，不能叠加。
            let tiledGap = inset <= tolerance ? max(0, inset) : 0
            target.origin.y = zone.reservedFrame.maxY + tiledGap
            if !intruding || zone.usableFrame.maxY - frame.maxY < target.minY - frame.minY {
                target.size.height = frame.maxY - target.minY
            }
        case .left:
            let inset = frame.minX - zone.screenFrame.minX
            guard inset >= -tolerance,
                  frame.minX < zone.reservedFrame.maxX - 1 else { return nil }
            let tiledGap = inset <= tolerance ? max(0, inset) : 0
            target.origin.x = zone.reservedFrame.maxX + tiledGap
            if !intruding || zone.usableFrame.maxX - frame.maxX < target.minX - frame.minX {
                target.size.width = frame.maxX - target.minX
            }
        case .right:
            let inset = zone.screenFrame.maxX - frame.maxX
            guard inset >= -tolerance,
                  frame.maxX > zone.reservedFrame.minX + 1 else { return nil }
            let tiledGap = inset <= tolerance ? max(0, inset) : 0
            let shift = frame.maxX - (zone.reservedFrame.minX - tiledGap)
            if intruding, frame.minX - zone.usableFrame.minX >= shift { target.origin.x -= shift }
            else { target.size.width = zone.reservedFrame.minX - tiledGap - frame.minX }
        }
        guard target.width >= 280, target.height >= 160, !approximatelyEqual(target, frame) else { return nil }
        return DockWorkAreaAdjustment(frame: target, displayUUID: zone.displayUUID, isTiled: tiled)
    }

    /// 悬浮条（HUD 等小浮窗）伸进应用栏时的新位置（左下原点）。已运行的 App 读不到应用栏占位，
    /// 会按“底部没有 Dock”摆放；整体挪开一个占位厚度，保留它原本离屏幕边的间距（与原生 Dock 下的位置一致），
    /// 至少挪到占位外侧；挪了会越出可用区就贴着可用区边，仍放不下返回 nil。平时只看高度不过可用区 35% 的窗口。
    /// `allowsTall`：浮在普通窗口上面的窗口不限高度。很多浮条是一扇高大的透明窗口，只在最下面画一小条（Typeless 高 500 点），
    /// 按可用区底边摆放；只要没有探出屏幕、整个挪开一个占位厚度还放得下就挪。铺满整屏的遮罩放不下，自然不动。
    /// 部分语音胶囊自带向下探出屏幕底边的透明阴影留白，屏内面积可能低于一半，因此按相交面积排序并放宽到 25%。
    /// 多屏上下/左右拼接时，相邻无应用栏屏幕顶边/侧边的贴边刘海浮窗若仅轻微越过拼缝（< 20 点）且主体面积在邻屏，不误推到本屏。
    static func floatingAdjustment(_ frame: CGRect, zones: [DockWorkAreaZone],
                                   allScreenFrames: [CGRect] = [], allowsTall: Bool = false) -> CGPoint? {
        guard frame.width >= 1, frame.height >= 1,
              [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) else { return nil }
        let ranked = zones.sorted { intersectionArea(frame, $0.screenFrame) > intersectionArea(frame, $1.screenFrame) }
        for zone in ranked {
            let reserved = zone.reservedFrame, usable = zone.usableFrame
            let zoneArea = intersectionArea(frame, zone.screenFrame)
            guard frame.intersects(reserved), zoneArea >= frame.width * frame.height * 0.25,
                  frame.height <= usable.height * 0.35 || (allowsTall && fitsAfterFullShift(frame, zone: zone)) else { continue }
            if !belongsToZoneAtDisplaySeam(frame, zone: zone, zoneArea: zoneArea, allScreenFrames: allScreenFrames) {
                continue
            }
            var origin = frame.origin
            switch zone.position {
            case .bottom:
                guard frame.minY < reserved.maxY - 1 else { continue }
                origin.y = min(frame.minY + max(reserved.height, reserved.maxY - frame.minY), usable.maxY - frame.height)
                guard origin.y >= reserved.maxY - 0.5 else { return nil }
            case .left:
                guard frame.minX < reserved.maxX - 1 else { continue }
                origin.x = min(frame.minX + max(reserved.width, reserved.maxX - frame.minX), usable.maxX - frame.width)
                guard origin.x >= reserved.maxX - 0.5 else { return nil }
            case .right:
                guard frame.maxX > reserved.minX + 1 else { continue }
                origin.x = max(frame.minX - max(reserved.width, frame.maxX - reserved.minX), usable.minX)
                guard origin.x + frame.width <= reserved.minX + 0.5 else { return nil }
            }
            return origin
        }
        return nil
    }

    /// 输入法窗口底部常带一圈透明阴影，最多这么高；伸进占位的只是它时不算盖住。
    static let inputBarShadow: CGFloat = 36

    /// 丢了占位的输入法现在能不能重启：语音条刚收起、刚打过字时不打断，两次之间至少隔 5 分钟。
    static func canRecoverInputMethod(sinceKey: TimeInterval, sinceLift: TimeInterval, sinceSync: TimeInterval?) -> Bool {
        sinceKey >= 8 && sinceLift >= 8 && (sinceSync ?? .infinity) >= 300
    }

    /// 输入法的语音条该挪到哪里：只认左右居中、伸进底部应用栏的。打字的候选框跟着光标走、状态图标在角上，都不动。
    /// 按占位厚度整体上移，和它自己拿到占位时摆的位置一样（向下的阴影仍留在占位里）。
    static func inputBarAdjustment(_ frame: CGRect, zones: [DockWorkAreaZone], allScreenFrames: [CGRect] = []) -> CGPoint? {
        guard frame.width >= 1, frame.height >= 1,
              [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) else { return nil }
        for zone in zones where zone.position == .bottom {
            let reserved = zone.reservedFrame, zoneArea = intersectionArea(frame, zone.screenFrame)
            guard abs(frame.midX - zone.screenFrame.midX) <= 1.5, frame.intersects(reserved), frame.minY < reserved.maxY - 1,
                  zoneArea >= frame.width * frame.height * 0.25, frame.height <= zone.usableFrame.height * 0.35,
                  belongsToZoneAtDisplaySeam(frame, zone: zone, zoneArea: zoneArea, allScreenFrames: allScreenFrames) else { continue }
            return CGPoint(x: frame.minX, y: max(frame.minY + reserved.height, reserved.maxY - inputBarShadow))
        }
        return nil
    }

    /// 整扇窗口都在屏内，并且挪开一个占位厚度后仍在可用区里。
    private static func fitsAfterFullShift(_ frame: CGRect, zone: DockWorkAreaZone, tolerance: CGFloat = 2) -> Bool {
        let screen = zone.screenFrame.insetBy(dx: -tolerance, dy: -tolerance), usable = zone.usableFrame, reserved = zone.reservedFrame
        guard screen.contains(frame) else { return false }
        switch zone.position {
        case .bottom: return frame.maxY + reserved.height <= usable.maxY + tolerance
        case .left: return frame.maxX + reserved.width <= usable.maxX + tolerance
        case .right: return frame.minX - reserved.width >= usable.minX - tolerance
        }
    }

    private static func belongsToZoneAtDisplaySeam(_ frame: CGRect, zone: DockWorkAreaZone,
                                                   zoneArea: CGFloat, allScreenFrames: [CGRect]) -> Bool {
        guard !allScreenFrames.isEmpty else { return true }
        let maxOtherArea = allScreenFrames
            .filter { !approximatelyEqual($0, zone.screenFrame, tolerance: 2) }
            .map { intersectionArea(frame, $0) }
            .max() ?? 0
        guard maxOtherArea > zoneArea else { return true }
        let minVisibleBodyInZone: CGFloat = 20
        switch zone.position {
        case .bottom: return frame.maxY - zone.screenFrame.minY >= minVisibleBodyInZone
        case .left:   return frame.maxX - zone.screenFrame.minX >= minVisibleBodyInZone
        case .right:  return zone.screenFrame.maxX - frame.minX >= minVisibleBodyInZone
        }
    }

    /// 挪开后很快又伸进栏，只有回到被我们挪走前的原位置才算较劲；跟着光标换到新位置是 App 不知道占位，应再挪一次。
    static func countsAsFloatingFight(movedFrom: CGRect?, movedAt: TimeInterval?, current: CGRect, now: TimeInterval) -> Bool {
        guard let movedFrom, let movedAt, now - movedAt < 1.5 else { return false }
        return approximatelyEqual(movedFrom, current, tolerance: 4)
    }

    /// 窗口主要落在哪块屏的占位区；不在任何一块屏上返回 nil。
    static func zone(containing frame: CGRect, zones: [DockWorkAreaZone]) -> DockWorkAreaZone? {
        zones.filter { intersectionArea(frame, $0.screenFrame) > 0 }
            .max { intersectionArea(frame, $0.screenFrame) < intersectionArea(frame, $1.screenFrame) }
    }

    /// 只恢复仍保持本工具最后应用尺寸的窗口，用户自己拖动或改尺寸后不再接管。
    static func restoreFrame(original: CGRect, lastApplied: CGRect, current: CGRect, tolerance: CGFloat = 1.5) -> CGRect? {
        approximatelyEqual(current, lastApplied, tolerance: tolerance) ? original : nil
    }

    /// 收短写入没生效的窗口下次重试的时刻，只算还在将来的。过期却没轮到的（App 已退出、隐藏或移出可见范围，
    /// 这一轮没有扫描它）不算，否则调度每 0.05 秒就再跑一轮完整检查，一直空转。
    static func nextRetry(_ retryTimes: [TimeInterval], now: TimeInterval) -> TimeInterval? {
        retryTimes.filter { $0 > now }.min()
    }

    static func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 1.5) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance && abs(lhs.height - rhs.height) <= tolerance
    }

    /// 只接纳屏幕内、菜单顶沿一致且旧占位不大于当前占位的系统区域。
    /// 不以窗口自身位置猜测旧区域，避免把手动拖放的普通窗口认作平铺。
    private static func previousUsableFrame(for zone: DockWorkAreaZone) -> CGRect? {
        guard let previous = zone.reportedVisibleFrame,
              previous.width > 0, previous.height > 0,
              [previous.minX, previous.minY, previous.width, previous.height].allSatisfy(\.isFinite),
              zone.screenFrame.insetBy(dx: -0.01, dy: -0.01).contains(previous),
              abs(previous.maxY - zone.usableFrame.maxY) < 0.01 else { return nil }
        switch zone.position {
        case .bottom:
            guard abs(previous.minX - zone.usableFrame.minX) < 0.01, abs(previous.width - zone.usableFrame.width) < 0.01,
                  previous.minY > zone.screenFrame.minY, previous.minY <= zone.reservedFrame.maxY else { return nil }
        case .left:
            guard abs(previous.minY - zone.usableFrame.minY) < 0.01, abs(previous.maxX - zone.usableFrame.maxX) < 0.01,
                  previous.minX > zone.screenFrame.minX, previous.minX <= zone.reservedFrame.maxX else { return nil }
        case .right:
            guard abs(previous.minY - zone.usableFrame.minY) < 0.01, abs(previous.minX - zone.usableFrame.minX) < 0.01,
                  previous.maxX < zone.screenFrame.maxX, previous.maxX >= zone.reservedFrame.minX else { return nil }
        }
        return previous
    }

    private static func isFilledOrTiled(_ frame: CGRect, usableFrame bounds: CGRect, tolerance: CGFloat) -> Bool {
        guard bounds.width > 0, bounds.height > 0,
              frame.minX >= bounds.minX - tolerance, frame.maxX <= bounds.maxX + tolerance,
              frame.minY >= bounds.minY - tolerance, frame.maxY <= bounds.maxY + tolerance else { return false }
        let fillsHeight = abs(frame.minY - bounds.minY) <= tolerance && abs(frame.maxY - bounds.maxY) <= tolerance
        let fillsWidth = abs(frame.minX - bounds.minX) <= tolerance && abs(frame.maxX - bounds.maxX) <= tolerance
        if fillsHeight, frame.width >= bounds.width * 0.22 { return true }
        if fillsWidth, frame.height >= bounds.height * 0.22 { return true }
        // 四分屏也要避让，但普通恰好碰到屏幕底边的小窗口不能因此被移动。
        func matchesGrid(_ coordinate: CGFloat, start: CGFloat, length: CGFloat) -> Bool {
            [CGFloat(0), 0.5, 1].contains { abs(coordinate - (start + length * $0)) <= tolerance }
        }
        return frame.width >= bounds.width * 0.45 && frame.height >= bounds.height * 0.45
            && matchesGrid(frame.minX, start: bounds.minX, length: bounds.width)
            && matchesGrid(frame.maxX, start: bounds.minX, length: bounds.width)
            && matchesGrid(frame.minY, start: bounds.minY, length: bounds.height)
            && matchesGrid(frame.maxY, start: bounds.minY, length: bounds.height)
    }

    /// 高度过半、没有越出可用区顶边（菜单栏以下），左右都在屏内。
    private static func isLargeWindow(_ frame: CGRect, zone: DockWorkAreaZone, tolerance: CGFloat) -> Bool {
        frame.height >= zone.usableFrame.height * 0.5 && frame.maxY <= zone.usableFrame.maxY + tolerance
            && frame.minX >= zone.screenFrame.minX - tolerance && frame.maxX <= zone.screenFrame.maxX + tolerance
    }

    private static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let rect = lhs.intersection(rhs)
        return rect.isNull ? 0 : rect.width * rect.height
    }
}
