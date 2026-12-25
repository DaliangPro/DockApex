import Foundation
import Testing
@testable import DockLayoutCore

@Suite struct AppReleaseTests {
    @Test func 逐段按数字比新旧() {
        func newer(_ a: String, _ b: String) -> Bool { AppRelease(tag: a)!.isNewer(than: b) }
        #expect(newer("1.43.2", "1.43.1") && newer("1.44.0", "1.43.9") && newer("2.0.0", "1.99.9"))
        #expect(newer("1.43.10", "1.43.9") && newer("1.43.1", "1.43"))
        #expect(!newer("1.43.1", "1.43.1") && !newer("1.43.0", "1.43.1") && !newer("1.43", "1.43.0"))
    }

    @Test func 版本号只认纯数字() {
        #expect(AppRelease(tag: "v1.44.0")?.version == "1.44.0" && AppRelease(tag: "1.44.0\n")?.version == "1.44.0")
        for tag in ["", "v", "latest", "1.44.0-beta", "../../别人/仓库", "1.44.0/../..", "1.44.0?x=1", "1..2", "1 .2", "١.٢", String(repeating: "1.", count: 40) + "1", "1.99999999999999999999"] {
            #expect(AppRelease(tag: tag) == nil, "“\(tag)”不该认")
        }
    }

    @Test func 下载页总在自己的仓库() {
        #expect(AppRelease(tag: "1.44.0")?.page.absoluteString == "https://github.com/DaliangPro/DockApex/releases/tag/v1.44.0")
    }

    @Test func 落点不是本仓库的发布页就不要() {
        func landing(_ string: String) -> String? { URL(string: string).flatMap(AppRelease.init(landing:))?.version }
        #expect(landing("https://github.com/DaliangPro/DockApex/releases/tag/v1.44.0") == "1.44.0")
        for string in ["http://github.com/DaliangPro/DockApex/releases/tag/v1.44.0", "https://github.com.example.com/DaliangPro/DockApex/releases/tag/v1.44.0",
                       "https://github.com@example.com/DaliangPro/DockApex/releases/tag/v1.44.0", "https://github.com/DaliangPro/DockApex-x/releases/tag/v1.44.0",
                       "https://github.com/x/DockApex/releases/tag/v1.44.0", "https://github.com/DaliangPro/DockApex/releases", "https://github.com/DaliangPro/DockApex/issues/tag/v1.44.0",
                       "https://github.com/login", "file:///DaliangPro/DockApex/releases/tag/v1.44.0"] {
            #expect(landing(string) == nil, "“\(string)”不该认")
        }
    }
}
