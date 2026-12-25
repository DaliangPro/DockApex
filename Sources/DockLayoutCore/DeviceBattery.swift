import Foundation

/// 一个报得出电量的配件：耳机、鼠标、键盘、触控板、手柄。
struct DeviceBattery: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case headset, keyboard, mouse, trackpad, gamepad, speaker, other }
    var name: String
    var kind: Kind
    /// 用来看还能用多久的数字；耳机取左右里少的那只，盒子不算。
    var percent: Int
    var left, right, box: Int?
    var isCharging = false
    /// 苹果的配件有专门的图标。
    var isApple = false
    var product = 0

    /// 低到该充电了；正在充的不算。
    static let low = 20
    var isLow: Bool { percent <= Self.low && !isCharging }

    /// 名字底下的小字。
    var note: String? {
        let parts = [("左", left), ("右", right), ("盒", box)].compactMap { name, value in value.map { "\(name) \($0)%" } }
        if parts.count > 1 { return parts.joined(separator: "　") }
        return isCharging ? (percent >= 100 ? "已充满" : "正在充电") : isLow ? "该充电了" : nil
    }

    var symbol: String {
        switch kind {
        case .headset:
            guard isApple else { return "headphones" }
            // 名字常被改掉，再认型号。
            if name.contains("Max") || [0x200A, 0x201F].contains(product) { return "airpodsmax" }
            if name.contains("Pro") || [0x200E, 0x2014, 0x2024].contains(product) { return "airpodspro" }
            return name.contains("AirPods") || [0x2002, 0x200F, 0x2013].contains(product) ? "airpods" : "headphones"
        case .keyboard: return "keyboard.fill"
        case .mouse: return isApple ? "magicmouse.fill" : "computermouse.fill"
        case .trackpad: return "hand.point.up.left.fill"
        case .gamepad: return "gamecontroller.fill"
        case .speaker: return "hifispeaker.fill"
        case .other: return "battery.75percent"
        }
    }

    /// 系统“配件电池”列表里的每一项都是一张表；同一副耳机的左、右、盒分几项给，按组合到一起。
    static func list(_ sources: [[String: Any]]) -> [DeviceBattery] {
        func text(_ source: [String: Any], _ key: String) -> String? { source[key] as? String }
        func number(_ source: [String: Any], _ key: String) -> Int? { (source[key] as? NSNumber)?.intValue }
        func isOn(_ source: [String: Any], _ key: String) -> Bool { (source[key] as? NSNumber)?.boolValue == true }
        func percent(_ source: [String: Any]) -> Int? {
            guard let value = number(source, "Current Capacity") else { return nil }
            let whole = number(source, "Max Capacity") ?? 100
            return whole > 0 ? min(100, max(0, Int((Double(value) / Double(whole) * 100).rounded()))) : nil
        }
        func isBox(_ source: [String: Any]) -> Bool { text(source, "Part Identifier") == "Case" || text(source, "Accessory Category") == "Audio Battery Case" }

        var order: [String] = [], groups: [String: [[String: Any]]] = [:]
        for source in sources where text(source, "Type") != "InternalBattery" && (source["Is Present"] == nil || isOn(source, "Is Present")) && percent(source) != nil {
            guard let key = text(source, "Group Identifier") ?? text(source, "Accessory Identifier") ?? text(source, "Name") else { continue }
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(source)
        }
        var found = order.compactMap { key -> DeviceBattery? in
            guard let group = groups[key], let main = group.first(where: { !isBox($0) }) ?? group.first, let name = text(main, "Name") else { return nil }
            let parts = group.flatMap { [$0] + ($0["Combined Parts"] as? [[String: Any]] ?? []) }
            func part(_ id: String) -> [String: Any]? { parts.first { text($0, "Part Identifier") == id } }
            let ears = [part("Left"), part("Right")].compactMap { $0 }
            guard let shown = ears.compactMap(percent).min() ?? percent(main) else { return nil }
            var device = DeviceBattery(name: name, kind: kind(text(main, "Accessory Category") ?? "", name: name), percent: shown)
            device.left = part("Left").flatMap(percent); device.right = part("Right").flatMap(percent)
            device.box = isBox(main) ? nil : group.first(where: isBox).flatMap(percent)
            device.isCharging = (ears.isEmpty ? [main] : ears).allSatisfy { isOn($0, "Is Charging") || isOn($0, "Is Charged") }
            device.isApple = number(main, "Vendor ID") == 0x4C || number(main, "Vendor ID") == 0x05AC
            device.product = number(main, "Product ID") ?? 0
            return device
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // 勾选按名字认，两个同名的加上序号。
        var seen: [String: Int] = [:]
        for index in found.indices {
            let count = (seen[found[index].name] ?? 0) + 1
            seen[found[index].name] = count
            if count > 1 { found[index].name += " \(count)" }
        }
        return found
    }

    private static func kind(_ category: String, name: String) -> Kind {
        let words = category + " " + name
        func has(_ options: String...) -> Bool { options.contains { words.localizedCaseInsensitiveContains($0) } }
        if has("trackpad", "触控板") { return .trackpad }
        if has("keyboard", "键盘") { return .keyboard }
        if has("mouse", "鼠标") { return .mouse }
        if has("headset", "headphone", "audio battery case", "airpods", "耳机") { return .headset }
        if has("game", "手柄") { return .gamepad }
        return has("speaker", "音箱") ? .speaker : .other
    }

    /// 栏上显示哪几个：去掉没勾的；小号只看电最少的，中号最多三个，多了先留电少的，前后次序不变。
    static func shown(_ devices: [DeviceBattery], hidden: [String], span: Int) -> [DeviceBattery] {
        let kept = devices.filter { !hidden.contains($0.name) }, count = span > 1 ? 3 : 1
        guard kept.count > count else { return kept }
        let least = kept.indices.sorted { (kept[$0].percent, $0) < (kept[$1].percent, $1) }.prefix(count)
        return least.sorted().map { kept[$0] }
    }
}
