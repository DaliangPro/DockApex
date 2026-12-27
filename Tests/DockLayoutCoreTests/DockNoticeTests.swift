import Foundation
import Testing
@testable import DockLayoutCore

private func file(_ name: String, _ bytes: Int64? = 1000, fetched: Bool = true) -> DownloadedFile {
    DownloadedFile(url: URL(fileURLWithPath: "/下载/" + name), bytes: bytes, isFetched: fetched)
}
private let one = DockNotice.download([file("合同.pdf")], anchorID: "module:篮")
private let timer = DockNotice.timer(length: 1500, anchorID: "module:钟")
private func agent(_ title: String?, source: String = "claude") -> DockNotice {
    var info: [AnyHashable: Any] = ["source": source, "name": "Claude", "host": "com.example.app"]
    info["title"] = title
    return .agent(AgentFinish(info)!, application: URL(fileURLWithPath: "/Applications/示例.app"), anchorID: "app:示例")
}

@Test func `小条上写的字`() {
    #expect(one.title == "合同.pdf" && one.subtitle.hasPrefix("已下载 · "))
    let copied = DockNotice.download([file("解压.txt", fetched: false)], anchorID: "a")
    #expect(copied.subtitle.hasPrefix("已存到“下载” · "))
    #expect(DockNotice.download([file("文件夹", nil)], anchorID: "a").subtitle == "已下载")
    #expect(timer.title == "时间到" && timer.subtitle == "25 分钟倒计时")
    #expect(DockNotice.timer(length: 90, anchorID: "a").subtitle == "1 分 30 秒倒计时")
    #expect(DockNotice.timer(length: 45, anchorID: "a").subtitle == "45 秒倒计时")
    #expect(agent("整理会议纪要").title == "整理会议纪要" && agent("整理会议纪要").subtitle == "Claude 做完了")
    #expect(agent(nil).title == "Claude 做完了")
}

@Test func `停四秒收回且指针停在上面不收`() {
    var queue = DockNoticeQueue()
    queue.add(one, at: 0); queue.update(at: 0, hovering: false, blocked: false)
    #expect(queue.current == one)
    queue.update(at: 3.9, hovering: true, blocked: false)
    queue.update(at: 5.3, hovering: false, blocked: false)
    #expect(queue.current == one)
    queue.update(at: 5.5, hovering: false, blocked: false)
    #expect(queue.current == nil && queue.isIdle)
}

@Test func `一次一条且等上一条收回`() {
    var queue = DockNoticeQueue()
    queue.add(one, at: 0); queue.add(agent("甲"), at: 0)
    queue.update(at: 0, hovering: false, blocked: false)
    queue.update(at: 4, hovering: false, blocked: false)
    #expect(queue.current == nil)
    queue.update(at: 4.2, hovering: false, blocked: false)
    #expect(queue.current == nil)
    queue.update(at: 4.4, hovering: false, blocked: false)
    #expect(queue.current?.kind == .agent)
    // 同一家的后一条直接换字，重新计时。
    queue.add(agent("乙"), at: 8)
    queue.update(at: 11, hovering: false, blocked: false)
    #expect(queue.current?.title == "乙")
}

@Test func `一起下完的文件合成一条`() {
    var queue = DockNoticeQueue()
    queue.add(one, at: 0); queue.update(at: 0, hovering: false, blocked: false)
    queue.add(.download([file("合同.pdf"), file("照片.jpg")], anchorID: "module:篮"), at: 2)
    #expect(queue.current?.title == "2 个文件" && queue.current?.downloads.count == 2)
}

@Test func `响铃的插到最前并一直挂着`() {
    var queue = DockNoticeQueue()
    queue.add(one, at: 0); queue.update(at: 0, hovering: true, blocked: false)
    queue.add(agent("甲"), at: 1); queue.add(timer, at: 1)
    queue.update(at: 1.1, hovering: true, blocked: false)
    queue.update(at: 1.6, hovering: false, blocked: false)
    #expect(queue.current == timer)
    queue.update(at: 50, hovering: false, blocked: false)
    #expect(queue.current == timer)
    // 被面板顶掉后，面板收了再长出来。
    queue.interrupt(at: 50); queue.update(at: 51, hovering: false, blocked: true)
    #expect(queue.current == nil && queue.next == timer)
    queue.update(at: 52, hovering: false, blocked: false)
    #expect(queue.current == timer)
    queue.remove(timer.id, at: 53)
    #expect(queue.isIdle)
}

@Test func `开着菜单或面板时普通的不再弹`() {
    var queue = DockNoticeQueue()
    queue.add(one, at: 0); queue.update(at: 0, hovering: false, blocked: true)
    #expect(queue.isIdle)
    queue.add(one, at: 1); queue.update(at: 1, hovering: false, blocked: false); queue.interrupt(at: 2)
    #expect(queue.isIdle)
}

@Test func `外来的完成通知只取能用的`() {
    #expect(AgentFinish(nil) == nil && AgentFinish(["source": "claude"]) == nil && AgentFinish(["source": 3, "host": "a"]) == nil)
    let finish = AgentFinish(["source": "codex", "host": "com.example", "title": " 第一行\n第二行 " + String(repeating: "长", count: 90)])
    #expect(finish?.name == "codex" && finish?.title?.count == 60 && finish?.title?.contains("\n") == false)
    #expect(AgentFinish(["source": "codex", "host": "com.example", "title": "  "])?.title == nil)
}

@Test func `下载进度合成一条且太短的不显示`() {
    #expect(DownloadMeter.fraction([]) == nil)
    #expect(DownloadMeter.fraction([.init(completed: 5, total: 10, fraction: 0.5, age: 0.2)]) == nil)
    #expect(DownloadMeter.fraction([.init(completed: 5, total: 10, fraction: 0.5, age: 1), .init(completed: 0, total: 10, fraction: 0, age: 1)]) == 7.0 / 30)
    // 不知道总大小的按各自报的比例。
    #expect(DownloadMeter.fraction([.init(completed: 5, total: -1, fraction: 0.5, age: 1)]) == 0.5)
    #expect(DownloadMeter.fraction([.init(completed: 20, total: 10, fraction: 2, age: 1)]) == 1)
}

@Test func `认得出半截文件`() {
    for name in ["未确认 1.crdownload", "a.zip.download", "片.mkv.xltd", "片.mkv.xltd.cfg", "a.zip.baiduyun.p.downloading"] { #expect(PartialDownload.matches(name)) }
    for name in ["合同.pdf", "download", "app.cfg", "下载.zip"] { #expect(!PartialDownload.matches(name)) }
}

@Test func `小条宽度跟着字走并有上下限`() {
    #expect(DockNoticeLayout.width(text: 10, hasButton: false) == 160)
    #expect(DockNoticeLayout.width(text: 900, hasButton: false) == 280)
    let width = DockNoticeLayout.width(text: 100, hasButton: true)
    #expect(DockNoticeLayout.textWidth(width: width, hasButton: true) == 100)
}

@Test func `测试的小条一直挂着，真的来了先让开再长回来`() {
    let preview = DockNotice.agent(AgentFinish(["source": "claude", "name": "Claude", "host": "x", "title": "测试提示"])!,
                                   application: URL(fileURLWithPath: "/Applications/示例.app"), anchorID: "app:示例", isPreview: true)
    var queue = DockNoticeQueue()
    queue.add(preview, at: 0); queue.update(at: 0, hovering: false, blocked: false)
    queue.update(at: 500, hovering: false, blocked: false)
    #expect(queue.current == preview && preview.stays && !preview.rings)
    // 真的提示不会被它挡住，也不会和它合成一条；只停自己的 4 秒。
    queue.add(agent("甲"), at: 500); queue.update(at: 500, hovering: false, blocked: false)
    #expect(queue.current == nil)
    queue.update(at: 500.5, hovering: false, blocked: false)
    #expect(queue.current == agent("甲"))
    queue.update(at: 503, hovering: false, blocked: false)
    #expect(queue.current == agent("甲"))
    queue.update(at: 504.6, hovering: false, blocked: false); queue.update(at: 505.1, hovering: false, blocked: false)
    #expect(queue.current == preview)
    // 开过别的面板后再长出来；收起后就没有了。
    queue.interrupt(at: 506); queue.update(at: 507, hovering: false, blocked: true)
    #expect(queue.current == nil)
    queue.update(at: 508, hovering: false, blocked: false)
    #expect(queue.current == preview)
    queue.remove(preview.id, at: 509)
    #expect(queue.isIdle)
}
