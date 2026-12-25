import Foundation
import Testing
@testable import DockLayoutCore

private func part(_ id: String, _ percent: Int, charging: Bool = false) -> [String: Any] {
    ["Part Identifier": id, "Name": "我的耳机", "Current Capacity": percent, "Max Capacity": 100, "Is Charging": charging ? 1 : 0, "Is Charged": 0]
}
/// 与本机实际读到的 AirPods 同样的结构：耳机一项，里面分左右；盒子另一项，组合标识相同。
private func airPods(left: Int, right: Int, box: Int?, charging: Bool = false) -> [[String: Any]] {
    let ears: [String: Any] = [
        "Type": "Accessory Source", "Accessory Category": "Headset", "Name": "我的耳机", "Group Identifier": "组", "Part Identifier": "Combined", "Is Present": 1,
        "Current Capacity": 99, "Max Capacity": 100, "Vendor ID": 76, "Product ID": 8212,
        "Combined Parts": [part("Left", left, charging: charging), part("Right", right, charging: charging)],
    ]
    guard let box else { return [ears] }
    let shell: [String: Any] = [
        "Type": "Accessory Source", "Accessory Category": "Audio Battery Case", "Name": "我的耳机充电盒", "Group Identifier": "组", "Part Identifier": "Case", "Is Present": 1,
        "Current Capacity": box, "Max Capacity": 100, "Vendor ID": 76,
    ]
    return [shell, ears]
}
private func mouse(_ name: String, _ percent: Int, vendor: Int = 76, charging: Bool = false) -> [String: Any] {
    ["Type": "Accessory Source", "Accessory Category": "Mouse", "Name": name, "Accessory Identifier": name, "Is Present": 1,
     "Current Capacity": percent, "Max Capacity": 100, "Vendor ID": vendor, "Is Charging": charging ? 1 : 0]
}

@Test func `耳机左右和盒子合成一个，看电少的那只`() {
    let list = DeviceBattery.list(airPods(left: 82, right: 84, box: 91))
    #expect(list.count == 1 && list[0].name == "我的耳机" && list[0].percent == 82 && list[0].note == "左 82%　右 84%　盒 91%")
    #expect(list[0].symbol == "airpodspro" && !list[0].isLow)
    // 盒子没电不算耳机没电；只剩盒子时看盒子。
    #expect(DeviceBattery.list(airPods(left: 50, right: 60, box: 5))[0].isLow == false)
    let box = DeviceBattery.list(Array(airPods(left: 1, right: 1, box: 40).prefix(1)))
    #expect(box.count == 1 && box[0].percent == 40 && box[0].box == nil && box[0].note == nil)
    #expect(DeviceBattery.list(airPods(left: 10, right: 12, box: nil, charging: true))[0].isLow == false)
}

@Test func `鼠标键盘各一行，低了提醒充电`() {
    let inner: [String: Any] = ["Type": "InternalBattery", "Name": "InternalBattery-0", "Current Capacity": 50, "Max Capacity": 100, "Is Present": 1]
    var gone = mouse("走开的鼠标", 50); gone["Is Present"] = 0
    let sources = [inner, gone, mouse("妙控鼠标", 20), mouse("罗技鼠标", 60, vendor: 1133, charging: true)] + airPods(left: 9, right: 9, box: nil)
    let list = DeviceBattery.list(sources)
    #expect(list.count == 3)
    let own = list.first { $0.name == "妙控鼠标" }, other = list.first { $0.name == "罗技鼠标" }
    #expect(own?.isLow == true && own?.note == "该充电了" && own?.symbol == "magicmouse.fill")
    #expect(other?.symbol == "computermouse.fill" && other?.note == "正在充电")
    var twin = mouse("鼠标", 70); twin["Accessory Identifier"] = "另一个"
    #expect(DeviceBattery.list([mouse("鼠标", 60), twin]).map(\.name) == ["鼠标", "鼠标 2"])
}

@Test func `小号看电最少的，中号最多三个`() {
    let many = [80, 30, 60, 15].enumerated().map { DeviceBattery(name: "\($0)", kind: .mouse, percent: $1) }
    #expect(DeviceBattery.shown(many, hidden: [], span: 1).map(\.percent) == [15])
    #expect(DeviceBattery.shown(many, hidden: [], span: 2).map(\.percent) == [30, 60, 15])
    #expect(DeviceBattery.shown(many, hidden: ["3", "1"], span: 1).map(\.percent) == [60])
}

private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 0) -> Date {
    CountdownDay.calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
}

@Test func `日子按天数，不看几点`() {
    let trip = CountdownDay(name: "旅行", year: 2027, month: 1, day: 4)
    #expect(trip.daysLeft(at: date(2026, 12, 23, hour: 23)) == 12 && trip.daysLeft(at: date(2026, 12, 23)) == 12)
    #expect(trip.daysLeft(at: date(2027, 1, 4, hour: 20)) == 0 && trip.daysLeft(at: date(2027, 1, 5)) == nil)
    #expect(trip.dateText(at: date(2026, 12, 23), full: true) == "2027/01/04" && trip.dateText(at: date(2026, 12, 23), full: false) == "01/04")
}

@Test func `每年的日子过了就数到明年`() {
    let birthday = CountdownDay(name: "生日", year: 2026, month: 1, day: 19, yearly: true)
    #expect(birthday.daysLeft(at: date(2026, 12, 23)) == 27 && birthday.dateText(at: date(2026, 12, 23), full: true) == "2027/01/19")
    #expect(birthday.daysLeft(at: date(2026, 1, 19, hour: 9)) == 0 && birthday.daysLeft(at: date(2026, 1, 20)) == 364)
    // 定在后年的，先数到那一天。
    #expect(CountdownDay(name: "", year: 2028, month: 5, day: 1, yearly: true).dateText(at: date(2026, 12, 23), full: true) == "2028/05/01")
    let leap = CountdownDay(name: "", year: 2024, month: 2, day: 29, yearly: true)
    #expect(leap.dateText(at: date(2027, 1, 1), full: true) == "2027/02/28" && leap.dateText(at: date(2028, 1, 1), full: true) == "2028/02/29")
}

@Test func `栏上看最近的，定住的过了就换回最近的`() {
    let now = date(2026, 12, 23)
    let far = CountdownDay(name: "远", year: 2027, month: 6, day: 1), near = CountdownDay(name: "近", year: 2026, month: 12, day: 24)
    let past = CountdownDay(name: "过了", year: 2026, month: 12, day: 1), days = [far, past, near]
    #expect(CountdownDay.upcoming(days, at: now).map(\.name) == ["近", "远"])
    #expect(CountdownDay.shown(days, pinned: nil, at: now) == near && CountdownDay.shown(days, pinned: far.id.uuidString, at: now) == far)
    #expect(CountdownDay.shown(days, pinned: past.id.uuidString, at: now) == near && CountdownDay.shown([past], pinned: nil, at: now) == nil)
}

@Test func `日历每页对得上星期`() {
    // 2027 年 1 月 1 日是星期五。
    #expect(CountdownDay.grid(year: 2027, month: 1, firstWeekday: 1) == (5, 31))
    #expect(CountdownDay.grid(year: 2027, month: 1, firstWeekday: 2) == (4, 31))
    #expect(CountdownDay.grid(year: 2028, month: 2, firstWeekday: 1).count == 29)
}

@Test func `日子随布局存取，旧布局照常读`() throws {
    var shelf = ShelfConfiguration()
    shelf.days = [CountdownDay(name: "旅行", year: 2027, month: 1, day: 4, iconName: "travel")]
    let data = try JSONEncoder().encode(shelf), old = try JSONEncoder().encode(ShelfConfiguration())
    #expect(try JSONDecoder().decode(ShelfConfiguration.self, from: data).days == shelf.days)
    #expect(try JSONDecoder().decode(ShelfConfiguration.self, from: old).days == nil)
    #expect(CountdownDay(name: "", year: 2027, month: 1, day: 4, iconName: "以后才有").icon == .goal)
}
