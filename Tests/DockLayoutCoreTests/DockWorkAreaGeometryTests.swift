import CoreGraphics
import Testing
@testable import DockLayoutCore

private let workScreen = CGRect(x: 0, y: 0, width: 1600, height: 1000)
private let workUsable = CGRect(x: 0, y: 0, width: 1600, height: 970)
private func workZone(_ position: DockPosition = .bottom) -> DockWorkAreaZone {
    let reserved: CGRect
    switch position {
    case .bottom: reserved = CGRect(x: 0, y: 0, width: 1600, height: 60)
    case .left: reserved = CGRect(x: 0, y: 0, width: 60, height: 1000)
    case .right: reserved = CGRect(x: 1540, y: 0, width: 60, height: 1000)
    }
    return DockWorkAreaZone(displayUUID: "主屏", screenFrame: workScreen, usableFrame: workUsable, reservedFrame: reserved, position: position)
}

@Test func `DeepSeek底部只留29点时补足28点并回读居中后的偏移`() {
    let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let zone = DockWorkAreaZone(displayUUID: "LG", screenFrame: screen,
                               usableFrame: CGRect(x: 0, y: 0, width: 2560, height: 1410),
                               reservedFrame: CGRect(x: 0, y: 0, width: 2560, height: 57), position: .bottom)
    let current = CGRect(x: 0, y: 29, width: 2560, height: 1352)
    let target = DockWorkAreaGeometry.adjustedFrame(current, zones: [zone], allowIntruding: true)?.frame
    #expect(target == CGRect(x: 0, y: 57, width: 2560, height: 1324))
    if let target {
        #expect(DockWorkAreaGeometry.writeSteps(from: current, to: target) == [.size])
        let recentered = CGRect(x: 0, y: 43, width: 2560, height: 1324)
        #expect(DockWorkAreaGeometry.writeSteps(from: recentered, to: target) == [.position])
        #expect(DockWorkAreaGeometry.adjustedFrame(target, zones: [zone], allowIntruding: true) == nil)
    }
    let moveOnly = CGRect(x: 100, y: 29, width: 2200, height: 1352)
    let moved = DockWorkAreaGeometry.adjustedFrame(moveOnly, zones: [zone], allowIntruding: true)?.frame
    #expect(moved == CGRect(x: 100, y: 57, width: 2200, height: 1352))
    if let moved { #expect(DockWorkAreaGeometry.writeSteps(from: moveOnly, to: moved) == [.position]) }
}

@Test func `底部收短保持左上角时只写尺寸且居中后补齐位置`() {
    let target = CGRect(x: 0, y: 60, width: 1600, height: 910)
    #expect(DockWorkAreaGeometry.writeSteps(from: workUsable, to: target) == [.size])
    let recentered = CGRect(x: 0, y: 30, width: 1600, height: 910)
    #expect(DockWorkAreaGeometry.writeSteps(from: recentered, to: target) == [.position])
    #expect(DockWorkAreaGeometry.writeSteps(from: target, to: target).isEmpty)
    #expect(DockWorkAreaGeometry.writeSteps(from: target, to: workUsable) == [.size])
}

@Test func `侧边收窄先缩后移而恢复先移后放大`() {
    let left = CGRect(x: 60, y: 0, width: 1540, height: 970)
    #expect(DockWorkAreaGeometry.writeSteps(from: workUsable, to: left) == [.size, .position])
    #expect(DockWorkAreaGeometry.writeSteps(from: left, to: workUsable) == [.position, .size])
    let right = CGRect(x: 0, y: 0, width: 1540, height: 970)
    #expect(DockWorkAreaGeometry.writeSteps(from: workUsable, to: right) == [.size])
}

@Test func `让位连续失败后降频而不永久停止重试`() {
    #expect(DockWorkAreaGeometry.retryDelay(after: 1) == 1)
    #expect(DockWorkAreaGeometry.retryDelay(after: 2) == 1)
    #expect(DockWorkAreaGeometry.retryDelay(after: 3) == 30)
    #expect(DockWorkAreaGeometry.retryDelay(after: 20) == 30)
    #expect(DockWorkAreaGeometry.nextRetry([100 + DockWorkAreaGeometry.retryDelay(after: 3)], now: 101) == 130)
}

@Test func `隐藏系统Dock残留57pt占位不会阻止内屏避让`() {
    let screen = CGRect(x: 1012, y: -1329, width: 2056, height: 1329)
    let staleNativeVisible = CGRect(x: 1012, y: -1272, width: 2056, height: 1233)
    let normalized = DockWorkAreaGeometry.normalizedUsableFrame(screenFrame: screen, reportedVisibleFrame: staleNativeVisible)
    #expect(normalized == CGRect(x: 1012, y: -1329, width: 2056, height: 1290))
    let zone = DockWorkAreaZone(displayUUID: "内屏", screenFrame: screen, usableFrame: normalized,
                               reservedFrame: CGRect(x: 1012, y: -1329, width: 2056, height: 60), position: .bottom)
    let filled = CGRect(x: 1012, y: -1329, width: 2056, height: 1290)
    #expect(DockWorkAreaGeometry.adjustedFrame(filled, zones: [zone])?.frame == CGRect(x: 1012, y: -1269, width: 2056, height: 1230))
}

@Test func `归一化去掉原生侧栏占位并保留菜单顶沿`() {
    let staleSide = CGRect(x: 57, y: 0, width: 1543, height: 970)
    #expect(DockWorkAreaGeometry.normalizedUsableFrame(screenFrame: workScreen, reportedVisibleFrame: staleSide) == workUsable)
}

@Test func `系统收回旧57pt底部占位后只补让3pt`() {
    let screen = CGRect(x: 1012, y: -1329, width: 2056, height: 1329)
    let usable = CGRect(x: 1012, y: -1329, width: 2056, height: 1290)
    let zone = DockWorkAreaZone(displayUUID: "内屏", screenFrame: screen, usableFrame: usable,
                               reservedFrame: CGRect(x: 1012, y: -1329, width: 2056, height: 60), position: .bottom)
    let nativeAdjusted = CGRect(x: 1012, y: -1272, width: 2056, height: 1233)
    let expected = CGRect(x: 1012, y: -1269, width: 2056, height: 1230)
    #expect(DockWorkAreaGeometry.adjustedFrame(nativeAdjusted, zones: [zone])?.frame == expected)
    #expect(DockWorkAreaGeometry.adjustedFrame(expected, zones: [zone]) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(CGRect(x: 1200, y: -1272, width: 600, height: 500), zones: [zone]) == nil)
}

@Test func `左右旧原生57pt占位只补足差额且不会再次收窄`() {
    let left = CGRect(x: 57, y: 0, width: 1543, height: 970)
    let right = CGRect(x: 0, y: 0, width: 1543, height: 970)
    let leftExpected = CGRect(x: 60, y: 0, width: 1540, height: 970)
    let rightExpected = CGRect(x: 0, y: 0, width: 1540, height: 970)
    #expect(DockWorkAreaGeometry.adjustedFrame(left, zones: [workZone(.left)])?.frame == leftExpected)
    #expect(DockWorkAreaGeometry.adjustedFrame(right, zones: [workZone(.right)])?.frame == rightExpected)
    #expect(DockWorkAreaGeometry.adjustedFrame(leftExpected, zones: [workZone(.left)]) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(rightExpected, zones: [workZone(.right)]) == nil)
}

@Test func `填充窗口底部让出基础条高度并保持顶部`() {
    #expect(DockWorkAreaGeometry.adjustedFrame(workUsable, zones: [workZone()])?.frame == CGRect(x: 0, y: 60, width: 1600, height: 910))
}

@Test func `全高半屏分栏和四分屏可以避让`() {
    let half = CGRect(x: 800, y: 0, width: 800, height: 970)
    let quarter = CGRect(x: 800, y: 0, width: 800, height: 485)
    #expect(DockWorkAreaGeometry.adjustedFrame(half, zones: [workZone()])?.frame == CGRect(x: 800, y: 60, width: 800, height: 910))
    #expect(DockWorkAreaGeometry.adjustedFrame(quarter, zones: [workZone()])?.frame == CGRect(x: 800, y: 60, width: 800, height: 425))
}

@Test func `系统平铺原有外边距保留在应用栏之外`() {
    let tiledWithMargin = CGRect(x: 808, y: 8, width: 784, height: 954)
    #expect(DockWorkAreaGeometry.adjustedFrame(tiledWithMargin, zones: [workZone()])?.frame == CGRect(x: 808, y: 68, width: 784, height: 894))
}

@Test func `普通小窗碰到底边也不移动`() {
    #expect(DockWorkAreaGeometry.adjustedFrame(CGRect(x: 220, y: 0, width: 600, height: 500), zones: [workZone()]) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(CGRect(x: 100, y: 30, width: 1400, height: 800), zones: [workZone()]) == nil)
}

@Test func `左右停靠仅收窄侵入侧并保留另一侧边缘`() {
    #expect(DockWorkAreaGeometry.adjustedFrame(workUsable, zones: [workZone(.left)])?.frame == CGRect(x: 60, y: 0, width: 1540, height: 970))
    #expect(DockWorkAreaGeometry.adjustedFrame(workUsable, zones: [workZone(.right)])?.frame == CGRect(x: 0, y: 0, width: 1540, height: 970))
}

@Test func `只影响有应用栏的对应屏幕`() {
    let second = CGRect(x: 1600, y: -900, width: 1400, height: 900)
    let secondZone = DockWorkAreaZone(displayUUID: "扩展屏", screenFrame: second, usableFrame: second,
                                      reservedFrame: CGRect(x: 1600, y: -900, width: 1400, height: 60), position: .bottom)
    #expect(DockWorkAreaGeometry.adjustedFrame(workUsable, zones: [secondZone]) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(second, zones: [workZone(), secondZone])?.frame == CGRect(x: 1600, y: -840, width: 1400, height: 840))
}

@Test func `跨屏大窗和已避让窗口不会再次缩小`() {
    #expect(DockWorkAreaGeometry.adjustedFrame(CGRect(x: 0, y: 0, width: 2100, height: 970), zones: [workZone()]) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(CGRect(x: 0, y: 60, width: 1600, height: 910), zones: [workZone()]) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(workUsable, zones: []) == nil)
}

@Test func `停止时只条件恢复仍等于本工具结果的窗口`() {
    let applied = CGRect(x: 0, y: 60, width: 1600, height: 910)
    #expect(DockWorkAreaGeometry.restoreFrame(original: workUsable, lastApplied: applied, current: applied) == workUsable)
    let changed = CGRect(x: 100, y: 80, width: 1300, height: 800)
    #expect(DockWorkAreaGeometry.restoreFrame(original: workUsable, lastApplied: applied, current: changed) == nil)
}

@Test func `三边已有系统占位的半屏四分屏和填充窗口均不重复缩小`() {
    for (position, frames) in [
        (DockPosition.bottom, [CGRect(x: 0, y: 60, width: 1600, height: 910),
                               CGRect(x: 800, y: 60, width: 800, height: 910),
                               CGRect(x: 800, y: 60, width: 800, height: 455)]),
        (.left, [CGRect(x: 60, y: 0, width: 1540, height: 970),
                 CGRect(x: 60, y: 0, width: 770, height: 970),
                 CGRect(x: 60, y: 485, width: 770, height: 485)]),
        (.right, [CGRect(x: 0, y: 0, width: 1540, height: 970),
                  CGRect(x: 770, y: 0, width: 770, height: 970),
                  CGRect(x: 770, y: 485, width: 770, height: 485)])
    ] {
        var zone = workZone(position)
        zone.reportedVisibleFrame = frames[0]
        for frame in frames { #expect(DockWorkAreaGeometry.adjustedFrame(frame, zones: [zone]) == nil) }
    }
}

@Test func `旧系统占位内的半屏和四分屏只补足新Dock差额`() {
    var zone = workZone()
    zone.reportedVisibleFrame = CGRect(x: 0, y: 57, width: 1600, height: 913)
    let half = CGRect(x: 800, y: 57, width: 800, height: 913)
    let quarter = CGRect(x: 800, y: 57, width: 800, height: 456.5)
    #expect(DockWorkAreaGeometry.adjustedFrame(half, zones: [zone])?.frame == CGRect(x: 800, y: 60, width: 800, height: 910))
    #expect(DockWorkAreaGeometry.adjustedFrame(quarter, zones: [zone])?.frame == CGRect(x: 800, y: 60, width: 800, height: 453.5))
    #expect(DockWorkAreaGeometry.adjustedFrame(CGRect(x: 220, y: 57, width: 600, height: 500), zones: [zone]) == nil)
}

@Test func `过大的旧区域和越界区域不充当平铺识别依据`() {
    var zone = workZone()
    for previous in [CGRect(x: 0, y: 100, width: 1600, height: 870),
                     CGRect(x: -20, y: 57, width: 1620, height: 913)] {
        zone.reportedVisibleFrame = previous
        #expect(DockWorkAreaGeometry.adjustedFrame(CGRect(x: 800, y: 57, width: 800, height: 913), zones: [zone]) == nil)
    }
}

@Test func `左右旧占位四分屏只补足差额`() {
    var left = workZone(.left)
    left.reportedVisibleFrame = CGRect(x: 57, y: 0, width: 1543, height: 970)
    let leftQuarter = CGRect(x: 57, y: 0, width: 771.5, height: 485)
    #expect(DockWorkAreaGeometry.adjustedFrame(leftQuarter, zones: [left])?.frame == CGRect(x: 60, y: 0, width: 768.5, height: 485))
    var right = workZone(.right)
    right.reportedVisibleFrame = CGRect(x: 0, y: 0, width: 1543, height: 970)
    let rightQuarter = CGRect(x: 771.5, y: 0, width: 771.5, height: 485)
    #expect(DockWorkAreaGeometry.adjustedFrame(rightQuarter, zones: [right])?.frame == CGRect(x: 771.5, y: 0, width: 768.5, height: 485))
}

@Test func `实机外屏底部57pt避让保留原3008或1504宽度`() {
    let screen = CGRect(x: 0, y: 0, width: 3008, height: 1692)
    let usable = CGRect(x: 0, y: 0, width: 3008, height: 1662)
    let zone = DockWorkAreaZone(displayUUID: "外屏", screenFrame: screen, usableFrame: usable,
                               reservedFrame: CGRect(x: 0, y: 0, width: 3008, height: 57), position: .bottom,
                               reportedVisibleFrame: usable)
    for width: CGFloat in [3008, 1504] {
        let original = CGRect(x: 0, y: 0, width: width, height: 1662)
        let expected = CGRect(x: 0, y: 57, width: width, height: 1605)
        #expect(DockWorkAreaGeometry.adjustedFrame(original, zones: [zone])?.frame == expected)
        #expect(DockWorkAreaGeometry.adjustedFrame(expected, zones: [zone]) == nil)
    }
}

/// 实测抖音：LG 左半屏大小，但整体下移 29 点，底边伸进 57 点占位一半。
private let lgScreen = CGRect(x: 0, y: 0, width: 3008, height: 1692)
private let lgZone = DockWorkAreaZone(displayUUID: "LG", screenFrame: lgScreen, usableFrame: CGRect(x: 0, y: 57, width: 3008, height: 1605),
                                      reservedFrame: CGRect(x: 0, y: 0, width: 3008, height: 57), position: .bottom)

@Test func `伸进应用栏的大窗口上方有空间时整体上移`() {
    let douyin = CGRect(x: 0, y: 29, width: 1504, height: 1604)
    #expect(DockWorkAreaGeometry.adjustedFrame(douyin, zones: [lgZone]) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(douyin, zones: [lgZone], allowIntruding: true)?.frame
            == CGRect(x: 0, y: 57, width: 1504, height: 1604))
}

@Test func `伸进应用栏的大窗口上方没空间时收短底边`() {
    let tall = CGRect(x: 200, y: 20, width: 1200, height: 1630)
    #expect(DockWorkAreaGeometry.adjustedFrame(tall, zones: [lgZone], allowIntruding: true)?.frame
            == CGRect(x: 200, y: 57, width: 1200, height: 1593))
}

@Test func `小窗口或拖到屏外的窗口不按伸进处理`() {
    let small = CGRect(x: 400, y: 20, width: 800, height: 600)
    let belowScreen = CGRect(x: 0, y: -200, width: 1504, height: 1604)
    let aboveUsable = CGRect(x: 0, y: 40, width: 1504, height: 1640)
    #expect(DockWorkAreaGeometry.adjustedFrame(small, zones: [lgZone], allowIntruding: true) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(belowScreen, zones: [lgZone], allowIntruding: true) == nil)
    #expect(DockWorkAreaGeometry.adjustedFrame(aboveUsable, zones: [lgZone], allowIntruding: true) == nil)
}

@Test func `侧边应用栏的大窗口伸进时向另一侧挪开`() {
    let left = CGRect(x: 30, y: 100, width: 800, height: 800)
    #expect(DockWorkAreaGeometry.adjustedFrame(left, zones: [workZone(.left)], allowIntruding: true)?.frame
            == CGRect(x: 60, y: 100, width: 800, height: 800))
    let right = CGRect(x: 770, y: 100, width: 800, height: 800)
    #expect(DockWorkAreaGeometry.adjustedFrame(right, zones: [workZone(.right)], allowIntruding: true)?.frame
            == CGRect(x: 740, y: 100, width: 800, height: 800))
}

@Test func `悬浮条按占位厚度上移并保留原间距`() {
    // 已运行的 App 以为底部没有 Dock，把语音条摆在离底 19 点；原生 Dock 下它在 57 + 19 = 76。
    let hud = CGRect(x: 1300, y: 19, width: 400, height: 44)
    #expect(DockWorkAreaGeometry.floatingAdjustment(hud, zones: [lgZone]) == CGPoint(x: 1300, y: 76))
    // 有一截伸到屏幕外（包括微信输入法语音胶囊底部带 30 点透明阴影留白）：至少挪到占位上沿。
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 1300, y: -10, width: 400, height: 44), zones: [lgZone])
            == CGPoint(x: 1300, y: 57))
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 1180, y: -30, width: 200, height: 130), zones: [lgZone])
            == CGPoint(x: 1180, y: 57))
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 1180, y: -30, width: 200, height: 56), zones: [lgZone])
            == CGPoint(x: 1180, y: 57))
}

@Test func `区分标准铺满平铺与普通伸进大窗以决定是否第一眼立即让位`() {
    let tiledAdj = DockWorkAreaGeometry.adjustedFrame(workUsable, zones: [workZone()], allowIntruding: true)
    #expect(tiledAdj?.isTiled == true)
    let intrudingAdj = DockWorkAreaGeometry.adjustedFrame(CGRect(x: 0, y: 29, width: 1504, height: 1604), zones: [lgZone], allowIntruding: true)
    #expect(intrudingAdj?.isTiled == false)
}

@Test func `没伸进应用栏或太高的窗口不按悬浮条处理`() {
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 1300, y: 60, width: 400, height: 44), zones: [lgZone]) == nil)
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 0, y: 29, width: 1504, height: 1604), zones: [lgZone]) == nil)
}

@Test func `侧边应用栏的悬浮条向屏内挪开`() {
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 10, y: 400, width: 200, height: 80), zones: [workZone(.left)])
            == CGPoint(x: 70, y: 400))
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 1390, y: 400, width: 200, height: 80), zones: [workZone(.right)])
            == CGPoint(x: 1330, y: 400))
}

@Test func `重试只按还在将来的时刻调度，过期没轮到的不再空转`() {
    #expect(DockWorkAreaGeometry.nextRetry([], now: 10) == nil)
    #expect(DockWorkAreaGeometry.nextRetry([9, 9.5], now: 10) == nil)
    #expect(DockWorkAreaGeometry.nextRetry([9, 11, 10.5], now: 10) == 10.5)
}

@Test func `浮窗回到被挪走前的原位置才算较劲`() {
    let original = CGRect(x: 1300, y: 19, width: 400, height: 44)
    let nearby = CGRect(x: 1302, y: 20, width: 400, height: 44)
    let followedCursor = CGRect(x: 700, y: 19, width: 400, height: 44)
    #expect(DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: original, movedAt: 100, current: original, now: 101))
    #expect(DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: original, movedAt: 100, current: nearby, now: 101))
    #expect(!DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: original, movedAt: 100, current: followedCursor, now: 101))
}

@Test func `浮窗较劲只认挪开后的一点五秒且必须记录过原位置`() {
    let original = CGRect(x: 1300, y: 19, width: 400, height: 44)
    #expect(!DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: original, movedAt: 100, current: original, now: 101.6))
    #expect(!DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: nil, movedAt: 100, current: original, now: 101))
    #expect(!DockWorkAreaGeometry.countsAsFloatingFight(movedFrom: original, movedAt: nil, current: original, now: 101))
}

@Test func `上下拼屏时下屏顶部刘海浮窗轻微越过拼缝不误推到上屏应用栏`() {
    let upperScreen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let lowerScreen = CGRect(x: 252, y: -1329, width: 2056, height: 1329)
    let upperZone = DockWorkAreaZone(displayUUID: "LG",
                                     screenFrame: upperScreen,
                                     usableFrame: CGRect(x: 0, y: 57, width: 2560, height: 1353),
                                     reservedFrame: CGRect(x: 0, y: 0, width: 2560, height: 57),
                                     position: .bottom)
    let allScreens = [upperScreen, lowerScreen]
    // 下屏顶部的刘海条轻微向上越过 y=0 拼缝 10 点，主体仍在下屏：不得误推上移到上屏。
    let lowerNotch = CGRect(x: 736, y: -28, width: 1088, height: 38)
    #expect(DockWorkAreaGeometry.floatingAdjustment(lowerNotch, zones: [upperZone], allScreenFrames: allScreens) == nil)
    // 上屏底部的浮窗即便带 30 点向下探入下屏的透明阴影，可见主体仍在上屏（>= 20 点）：照常上抬到 57 点。
    let upperCapsuleWithShadow = CGRect(x: 1180, y: -30, width: 200, height: 56)
    #expect(DockWorkAreaGeometry.floatingAdjustment(upperCapsuleWithShadow, zones: [upperZone], allScreenFrames: allScreens)
            == CGPoint(x: 1180, y: 57))
}

@Test("窗口归到它主要所在的那块屏，全屏时只暂停那一块")
func zoneContainingWindow() {
    func zone(_ name: String, _ screen: CGRect) -> DockWorkAreaZone {
        DockWorkAreaZone(displayUUID: name, screenFrame: screen, usableFrame: screen,
                         reservedFrame: CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: 57), position: .bottom)
    }
    let zones = [zone("LG", CGRect(x: 0, y: 0, width: 2560, height: 1440)), zone("内建屏", CGRect(x: 252, y: -1329, width: 2056, height: 1329))]
    #expect(DockWorkAreaGeometry.zone(containing: CGRect(x: 0, y: 57, width: 2560, height: 1350), zones: zones)?.displayUUID == "LG")
    #expect(DockWorkAreaGeometry.zone(containing: CGRect(x: 252, y: -1272, width: 2056, height: 1240), zones: zones)?.displayUUID == "内建屏")
    #expect(DockWorkAreaGeometry.zone(containing: CGRect(x: 300, y: -20, width: 900, height: 700), zones: zones)?.displayUUID == "LG")
    #expect(DockWorkAreaGeometry.zone(containing: CGRect(x: 5000, y: 0, width: 500, height: 500), zones: zones) == nil)
}

@Test("高大的透明浮条整体上移，铺满的遮罩和放不下的不动")
func tallFloatingWindows() {
    let lg = CGRect(x: 0, y: 0, width: 2560, height: 1440), builtIn = CGRect(x: 252, y: -1329, width: 2056, height: 1329)
    func zone(_ name: String, _ screen: CGRect, _ position: DockPosition = .bottom) -> DockWorkAreaZone {
        let reserved = switch position {
        case .bottom: CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: 57)
        case .left: CGRect(x: screen.minX, y: screen.minY, width: 57, height: screen.height)
        case .right: CGRect(x: screen.maxX - 57, y: screen.minY, width: 57, height: screen.height)
        }
        return DockWorkAreaZone(displayUUID: name, screenFrame: screen, usableFrame: CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - 30),
                                reservedFrame: reserved, position: position)
    }
    let zones = [zone("LG", lg), zone("内建屏", builtIn)]
    func moved(_ frame: CGRect, tall: Bool = true) -> CGPoint? {
        DockWorkAreaGeometry.floatingAdjustment(frame, zones: zones, allScreenFrames: [lg, builtIn], allowsTall: tall)
    }
    // Typeless 的录音浮条：750×500，底边贴着它以为的可用区底边。
    let bar = CGRect(x: 905, y: 0, width: 750, height: 500)
    #expect(moved(bar) == CGPoint(x: 905, y: 57))
    #expect(moved(bar, tall: false) == nil)
    #expect(moved(CGRect(x: 905, y: -1329, width: 750, height: 500)) == CGPoint(x: 905, y: -1272))
    #expect(moved(CGRect(x: 880, y: 20, width: 800, height: 800)) == CGPoint(x: 880, y: 77))
    #expect(moved(CGRect(x: 905, y: 57, width: 750, height: 500)) == nil)
    #expect(moved(lg) == nil && moved(CGRect(x: 0, y: 0, width: 2560, height: 1410)) == nil)
    #expect(moved(CGRect(x: 905, y: 0, width: 750, height: 1380)) == nil)
    #expect(moved(CGRect(x: 905, y: -40, width: 750, height: 700)) == nil)
    let left = [zone("LG", lg, .left)], right = [zone("LG", lg, .right)]
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 0, y: 300, width: 400, height: 800), zones: left, allowsTall: true) == CGPoint(x: 57, y: 300))
    #expect(DockWorkAreaGeometry.floatingAdjustment(CGRect(x: 2160, y: 300, width: 400, height: 800), zones: right, allowsTall: true) == CGPoint(x: 2103, y: 300))
}

@Test("输入法的语音条上移一个占位厚度，候选框和状态图标不动")
func inputMethodBars() {
    let lg = CGRect(x: 0, y: 0, width: 2560, height: 1440), builtIn = CGRect(x: 252, y: -1329, width: 2056, height: 1329)
    func zone(_ name: String, _ screen: CGRect) -> DockWorkAreaZone {
        DockWorkAreaZone(displayUUID: name, screenFrame: screen, usableFrame: CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - 30),
                         reservedFrame: CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: 57), position: .bottom)
    }
    let zones = [zone("LG", lg), zone("内建屏", builtIn)]
    func moved(_ frame: CGRect) -> CGPoint? { DockWorkAreaGeometry.inputBarAdjustment(frame, zones: zones, allScreenFrames: [lg, builtIn]) }
    // 微信输入法的语音条：200×130，底部 30 点是透明阴影，没拿到占位时伸到屏幕外。
    #expect(moved(CGRect(x: 1180, y: -30, width: 200, height: 130)) == CGPoint(x: 1180, y: 27))
    #expect(moved(CGRect(x: 1180, y: -1359, width: 200, height: 130)) == CGPoint(x: 1180, y: -1302))
    #expect(moved(CGRect(x: 1130, y: 0, width: 300, height: 60)) == CGPoint(x: 1130, y: 57))
    #expect(moved(CGRect(x: 1180, y: 57, width: 200, height: 130)) == nil)
    // 候选框跟着光标，不在正中；状态图标在右下角。
    #expect(moved(CGRect(x: 812, y: 20, width: 510, height: 32)) == nil)
    #expect(moved(CGRect(x: 2514, y: 10, width: 36, height: 36)) == nil)
    #expect(moved(lg) == nil)
}

@Test("丢了占位的输入法等空下来再重启，且不会接连重启")
func inputMethodRecovery() {
    func ready(_ key: Double, _ lift: Double, _ sync: Double?) -> Bool { DockWorkAreaGeometry.canRecoverInputMethod(sinceKey: key, sinceLift: lift, sinceSync: sync) }
    #expect(ready(8, 8, nil))
    #expect(ready(20, 20, 300))
    #expect(!ready(3, 20, nil))
    #expect(!ready(20, 3, nil))
    #expect(!ready(20, 20, 299))
}
