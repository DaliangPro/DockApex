import Foundation
import Testing
@testable import DockLayoutCore

private func date(_ text: String) -> Date { AIUsageParser.isoDate(text)! }
private let now = date("2026-12-24T03:00:00Z")

@Test func `Claude 的用量文字按会话和一周读出来`() throws {
    let text = """
    You are currently using your subscription to power your Claude Code usage

    Current session: 42% used · resets 1:41pm (Asia/Shanghai)
    Current week (all models): 23% used · resets Dec 27, 3pm (Asia/Shanghai)
    Current week (Sonnet only): 7% used
    """
    let reading = try #require(AIUsageParser.claude(text, now: now))
    #expect(reading.windows.map(\.label) == ["5h", "7d", "Sonnet · 7d"])
    #expect(reading.windows.map(\.percent) == [42, 23, 7])
    #expect(reading.windows.map(\.resetsAt) == [date("2026-12-24T05:41:00Z"), date("2026-12-27T07:00:00Z"), nil])
}

@Test func `Claude 没登录订阅账号时只有费用，算没读到`() {
    #expect(AIUsageParser.claude("Estimated cost:        $0.0000\nUsage:                 0 input, 0 output", now: now) == nil)
}

@Test func `Claude 的恢复时间跨年时取往后最近的一次`() {
    let end = date("2026-12-30T03:00:00Z")
    #expect(AIUsageParser.claudeDate("Jan 2, 9:30am (Asia/Shanghai)", now: end) == date("2027-01-02T01:30:00Z"))
    #expect(AIUsageParser.claudeDate("Jan 2, 2027, 9am (UTC)", now: end) == date("2027-01-02T09:00:00Z"))
    #expect(AIUsageParser.claudeDate("Dec 31 at 5pm (UTC)", now: end) == date("2026-12-31T17:00:00Z"))
    #expect(AIUsageParser.claudeDate("soon", now: end) == nil)
}

@Test func `Codex 只有一周窗口时也读得出来`() throws {
    let text = """
    {"id":0,"result":{"userAgent":"DockApex"}}
    {"method":"remoteControl/status/changed","params":{"status":"disabled"}}
    {"id":6,"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":78,"windowDurationMins":10080,"resetsAt":1798327124},"secondary":null,"planType":"pro"}}}
    """
    let reading = try #require(AIUsageParser.codex(text, now: now))
    #expect(reading.plan == "Pro")
    #expect(reading.windows == [AIUsageWindow(minutes: 10080, used: 0.78, resetsAt: Date(timeIntervalSince1970: 1798327124))])
    #expect(AIUsageParser.codex("{\"id\":6,\"error\":{\"message\":\"not logged in\"}}", now: now) == nil)
}

@Test func `Antigravity 把剩余换成已用并按模型分组`() throws {
    let json = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
    {"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.478,"reset_time":"2026-12-27T05:29:53Z"},{"window":"5h","remaining_fraction":0.93,"reset_time":"2026-12-24T06:18:50Z"}]},
    {"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":1}]}]}}}
    """
    let reading = try #require(AIUsageParser.antigravity(Data(json.utf8), now: now))
    #expect(reading.windows.map(\.label) == ["Gemini · 5h", "Gemini · 7d", "Claude · 5h"])
    #expect(reading.windows.map(\.percent) == [7, 52, 0])
    #expect(reading.windows.last?.resetsAt == nil)
}

@Test func `Grok 取日志里最近一次的额度，没写百分比按零算`() throws {
    let log = """
    {"ts":"2026-12-20T01:00:00.123Z","ctx":{"config":{"creditUsagePercent":100,"billingPeriodStart":"2026-12-16T07:03:37.271408+00:00","billingPeriodEnd":"2026-12-23T07:03:37.271408+00:00"},"subscriptionTier":"X Premium+"}}
    {"ts":"2026-12-23T13:01:04.885Z","ctx":{"config":{"billingPeriodStart":"2026-12-23T07:03:37.271408+00:00","billingPeriodEnd":"2026-12-30T07:03:37.271408+00:00"},"subscriptionTier":"X Premium+"}}
    {"ts":"2026-12-23T13:02:00.000Z","msg":"other"}
    """
    let reading = try #require(AIUsageParser.grok(log))
    #expect(reading.plan == "X Premium+")
    #expect(reading.date == date("2026-12-23T13:01:04Z"))
    #expect(reading.windows == [AIUsageWindow(minutes: 10080, used: 0, resetsAt: date("2026-12-30T07:03:37Z"))])
}

@Test func `栏上取用得最多的那一家，过了恢复时间的不算`() throws {
    func reading(_ used: Double, _ reset: String) -> AIUsageReading {
        AIUsageReading(windows: [AIUsageWindow(minutes: 300, used: used, resetsAt: date(reset))], date: now)
    }
    let readings: [AIService: AIUsageReading] = [.claude: reading(0.95, "2026-12-24T02:00:00Z"), .codex: reading(0.4, "2026-12-24T05:00:00Z"),
                                                 .grok: reading(0.6, "2026-12-24T05:00:00Z")]
    #expect(AIUsage.leading(readings, at: now)?.service == .grok)
    #expect(AIUsage.leading([:], at: now) == nil)
}

@Test func `恢复时间和更新时间的写法`() {
    let late = now.addingTimeInterval(2 * 86400 + 4 * 3600 - 20)
    #expect(AIUsage.remaining(until: late, from: now) == "2天4小时")
    #expect(AIUsage.shortRemaining(until: late, from: now) == "2d 4h")
    #expect(AIUsage.remaining(until: now.addingTimeInterval(12000), from: now) == "3小时20分")
    #expect(AIUsage.remaining(until: now.addingTimeInterval(30), from: now) == "1分钟")
    #expect(AIUsage.age(of: now, at: now) == "刚刚")
    #expect(AIUsage.age(of: now.addingTimeInterval(-7300), at: now) == "2 小时前")
}

@Test func `Claude 套餐名只取这一项`() {
    #expect(AIUsageParser.claudePlan(Data(#"{"loggedIn":true,"email":"a@example.com","subscriptionType":"max"}"#.utf8)) == "Max")
    #expect(AIUsageParser.claudePlan(Data(#"{"loggedIn":true,"subscriptionType":null}"#.utf8)) == nil)
    #expect(AIUsageParser.claudePlan(Data("Not logged in".utf8)) == nil)
}

@Test func `栏上勾了哪几家能存能读，读不懂的按用得最多算`() {
    #expect(AIUsageChoice(nil) == AIUsageChoice(leadingOnly: true) && AIUsageChoice(nil).stored == nil)
    #expect(AIUsageChoice("以后才有的") == AIUsageChoice(nil))
    // 1.30.0 存的“全部”和固定一家照旧。
    #expect(AIUsageChoice("all") == AIUsageChoice() && AIUsageChoice("grok") == AIUsageChoice([.grok]))
    for text in ["all", "grok", "claude,codex", "top:claude,codex", "codex,grok,antigravity"] { #expect(AIUsageChoice(text).stored == text) }
    #expect(AIUsageChoice("top:claude").stored == "claude")
}

@Test func `四家随意勾选，至少留一家`() {
    let all = AIService.allCases
    // 四家的十五种组合都能从任意一种点出来。
    for mask in 1..<16 {
        let target = Set(all.indices.filter { mask >> $0 & 1 == 1 }.map { all[$0] })
        var choice = AIUsageChoice()
        for service in all where !target.contains(service) { choice = choice.toggled(service, among: all) ?? choice }
        #expect(choice.services == target)
    }
    #expect(AIUsageChoice([.claude]).toggled(.claude, among: all) == nil)
    // 只剩一家时“用得最多的”自己关掉，再勾一家就两家都显示。
    let one = AIUsageChoice([.claude, .codex], leadingOnly: true).toggled(.codex, among: all)
    #expect(one == AIUsageChoice([.claude]) && one?.toggled(.grok, among: all) == AIUsageChoice([.claude, .grok]))
    // 只装了两家：都勾上存成“全部”，以后新装的也算在内。
    #expect(AIUsageChoice([.claude]).toggled(.codex, among: [.claude, .codex])?.stored == "all")
    #expect(AIUsageChoice().toggled(.codex, among: [.claude, .codex])?.stored == "claude")
    #expect(AIUsageChoice().toggled(.claude, among: [.claude]) == nil)
    #expect(AIUsageChoice().options([.claude, .codex]) == [.claude, .codex] && AIUsageChoice().options([]) == all)
    // 勾着的那家卸了也列着，不然看不出选的是谁。
    #expect(AIUsageChoice([.grok]).options([.claude]) == [.claude, .grok])
}

@Test func `再放一个时先看还没放的那家`() {
    let all = AIService.allCases
    #expect(AIUsageChoice.another(shown: [[.claude]], among: all) == AIUsageChoice([.codex]))
    #expect(AIUsageChoice.another(shown: [[.claude, .codex], [.antigravity]], among: all) == AIUsageChoice([.grok]))
    #expect(AIUsageChoice.another(shown: [Set(all), [.claude]], among: all) == AIUsageChoice([.codex]))
    #expect(AIUsageChoice.another(shown: all.map { [$0] }, among: all) == AIUsageChoice([.claude]))
}

@Test func `选定了看哪个额度的那家只按它算，没选的照旧取用得最多的`() {
    let gemini = AIUsageWindow(scope: "Gemini", minutes: 300, used: 0.09), claude = AIUsageWindow(scope: "Claude", minutes: 10080, used: 0.65)
    let readings: [AIService: AIUsageReading] = [.antigravity: AIUsageReading(windows: [gemini, claude], date: now),
                                                 .codex: AIUsageReading(windows: [AIUsageWindow(minutes: 10080, used: 0.3)], date: now)]
    #expect(AIUsage.leading(readings, at: now)?.window == claude)
    #expect(AIUsage.leading([.antigravity: readings[.antigravity]!], picked: ["antigravity": "Gemini:300"], at: now)?.window == gemini)
    #expect(AIUsage.leading(readings, picked: ["antigravity": "Gemini:300"], at: now)?.service == .codex)
    // 选定的没有了，不拿别的额度顶替。
    #expect(AIUsage.leading([.antigravity: readings[.antigravity]!], picked: ["antigravity": "300"], at: now) == nil)
}

@Test func `额度的存法和写法对得上`() {
    for window in [AIUsageWindow(minutes: 300, used: 0), AIUsageWindow(scope: "Gemini", minutes: 10080, used: 0), AIUsageWindow(scope: "a:b", minutes: 30, used: 0)] {
        #expect(AIUsageWindow.title(id: window.id) == window.title)
    }
    #expect(AIUsageWindow(scope: "Gemini", minutes: 300, used: 0).title == "Gemini 5 小时" && AIUsageWindow(minutes: 10080, used: 0).title == "7 天")
}

@Test func `在面板里点一家的额度：并排时加上它，单看时换成它`() {
    #expect(AIUsageChoice(nil).showing(.codex) == AIUsageChoice([.codex]))
    #expect(AIUsageChoice([.claude]).showing(.codex) == AIUsageChoice([.codex]))
    #expect(AIUsageChoice([.claude, .grok]).showing(.codex) == AIUsageChoice([.claude, .codex, .grok]))
    #expect(AIUsageChoice().showing(.codex) == AIUsageChoice())
}

@Test func `旧布局没有选定的额度，新的存得下读得回`() throws {
    let old = try JSONDecoder().decode(ShelfModule.self, from: Data(#"{"kind":"ai-usage","span":2,"uuid":"A35CB9DC-2EFA-4993-AFB4-6BAA3E665BCD"}"#.utf8))
    #expect(old.usageWindows == nil)
    var module = old; module.usageWindows = ["antigravity": "Gemini:300"]
    #expect(try JSONDecoder().decode(ShelfModule.self, from: JSONEncoder().encode(module)) == module)
}

private func usage(_ display: String?, _ windows: [String: String]? = nil) -> ShelfModule {
    var module = ShelfModule(kind: ShelfModule.aiUsage, span: 2, display: display); module.usageWindows = windows
    return module
}

@Test(arguments: [nil, "top:claude,grok", "claude", "codex", "all", "claude,grok"] as [String?])
func `点一行再点一下，回到点之前的样子`(display: String?) {
    let original = usage(display, ["claude": "10080"])
    var module = original; module.pinUsage("300", of: .codex)
    #expect(module.usageWindows?["codex"] == "300" && AIUsageChoice(module.display).services.contains(.codex))
    module.unpinUsage(of: .codex)
    #expect(module.usageWindows == original.usageWindows && AIUsageChoice(module.display) == AIUsageChoice(display) && module.usageBefore == nil)
}

@Test func `连着点几家再取消，回到第一次点之前`() {
    var module = usage(nil); let original = module
    module.pinUsage("Gemini:300", of: .antigravity); module.pinUsage("300", of: .codex); module.pinUsage("10080", of: .codex)
    #expect(AIUsageChoice(module.display) == AIUsageChoice([.codex]))
    module.unpinUsage(of: .codex)
    #expect(module == original)
}

@Test func `并排时取消一家，别的后加的那家不动`() {
    var module = usage("claude,grok"); let original = module
    module.pinUsage("300", of: .codex); module.pinUsage("Gemini:300", of: .antigravity)
    module.unpinUsage(of: .codex)
    #expect(AIUsageChoice(module.display) == AIUsageChoice([.claude, .grok, .antigravity]) && module.usageWindows == ["antigravity": "Gemini:300"])
    module.unpinUsage(of: .antigravity)
    #expect(module == original)
}

@Test func `点过之后在设置里明确选的，取消时不丢`() {
    var module = usage(nil); module.pinUsage("300", of: .codex); module.setUsageWindow("10080", of: .claude); module.unpinUsage(of: .codex)
    #expect(module.display == nil && module.usageWindows == ["claude": "10080"])
    module = usage(nil); module.pinUsage("300", of: .codex); module.setUsageChoice(AIUsageChoice([.codex, .grok])); module.unpinUsage(of: .codex)
    #expect(AIUsageChoice(module.display) == AIUsageChoice([.codex, .grok]) && module.usageWindows == nil)
}

@Test func `点之前的样子存得下读得回`() throws {
    var module = usage(nil); module.pinUsage("300", of: .codex)
    #expect(module.usageBefore != nil)
    #expect(try JSONDecoder().decode(ShelfModule.self, from: JSONEncoder().encode(module)) == module)
}
