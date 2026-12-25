import Foundation

/// 一个发布版本。外面只告诉我们版本号，下载页的网址一律按固定仓库自己拼：
/// 来源里写什么网址都不看，免得哪一路被换掉后把用户送到别处去下载。
struct AppRelease: Equatable, Sendable {
    static let repository = "DaliangPro/DockApex"
    let version: String

    /// 只认“1.2.3”或“v1.2.3”这种纯数字的写法，别的一律不要。
    init?(tag: String) {
        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard version.count <= 32, version.split(separator: ".", omittingEmptySubsequences: false)
            .allSatisfy({ !$0.isEmpty && $0.count <= 9 && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { return nil }
        self.version = version
    }

    /// GitHub 把 releases/latest 转到最新一版的页面，从落点读版本号；落点不是本仓库的发布页就不要。
    init?(landing url: URL) {
        let parts = url.pathComponents
        guard url.scheme == "https", url.host == "github.com", url.user == nil, url.password == nil, parts.count == 6,
              parts[1...4].joined(separator: "/") == Self.repository + "/releases/tag" else { return nil }
        self.init(tag: parts[5])
    }

    /// 给用户打开的下载页。
    var page: URL { URL(string: "https://github.com/\(Self.repository)/releases/tag/v\(version)")! }

    /// 逐段按数字比，缺的段当 0。
    func isNewer(than other: String) -> Bool {
        let mine = Self.numbers(version), theirs = Self.numbers(other)
        for index in 0..<max(mine.count, theirs.count) {
            let a = index < mine.count ? mine[index] : 0, b = index < theirs.count ? theirs[index] : 0
            if a != b { return a > b }
        }
        return false
    }
    private static func numbers(_ version: String) -> [Int] { version.split(separator: ".").map { Int($0) ?? 0 } }
}
