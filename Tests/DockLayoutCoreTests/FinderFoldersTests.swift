import Foundation
import Testing
@testable import DockLayoutCore

@Suite struct FinderFoldersTests {
    private let home = "/Users/某人"

    @Test func 没改过时是桌面文稿下载() {
        let folders = FinderFolders(saved: nil, home: home)
        #expect(folders.entries.map(\.name) == ["桌面", "文稿", "下载"])
        #expect(folders.paths == ["/Users/某人/Desktop", "/Users/某人/Documents", "/Users/某人/Downloads"])
        #expect(folders.isFull)
    }

    @Test func 可以只放一两个或一个都不放() {
        #expect(FinderFolders(saved: [], home: home).entries.isEmpty)
        var folders = FinderFolders(saved: nil, home: home)
        folders.remove("/Users/某人/Documents")
        #expect(folders.entries.map(\.name) == ["桌面", "下载"])
        #expect(!folders.isFull)
        #expect(folders.remaining.contains { $0.name == "文稿" } && !folders.remaining.contains { $0.name == "桌面" })
    }

    @Test func 最多三个且不重复() {
        #expect(FinderFolders(saved: ["/a", "/a/", "/b", "/c", "/d"], home: home).paths == ["/a", "/b", "/c"])
        var folders = FinderFolders(saved: ["/a"], home: home)
        folders.add("/a/"); #expect(folders.paths == ["/a"])
        folders.add("/b"); folders.add("/c"); folders.add("/d")
        #expect(folders.paths == ["/a", "/b", "/c"])
    }

    @Test func 更换时位置不变已有的对调() {
        var folders = FinderFolders(saved: ["/a", "/b", "/c"], home: home)
        folders.replace("/b", with: "/x/"); #expect(folders.paths == ["/a", "/x", "/c"])
        folders.replace("/a", with: "/c"); #expect(folders.paths == ["/c", "/x", "/a"])
        folders.replace("/没有", with: "/y"); #expect(folders.paths == ["/c", "/x", "/a"])
    }

    @Test func 自己选的文件夹用普通文件夹图标() {
        let entry = FinderFolders(saved: ["/Users/某人/项目"], home: home).entries[0]
        #expect(entry.name == nil && entry.symbol == "folder")
    }

    @Test func 存下的选择能读回旧布局照常可读() throws {
        var options = ShelfOptions()
        #expect(options.finderFolders == nil)
        options.finderFolders = ["/a"]
        #expect(try JSONDecoder().decode(ShelfOptions.self, from: JSONEncoder().encode(options)) == options)
        options.appearance = .dark; options.glassOpacity = 35
        #expect(try JSONDecoder().decode(ShelfOptions.self, from: JSONEncoder().encode(options)) == options)
        let old = Data(#"{"iconSize":37,"maximumIconSize":62,"magnification":true,"showRunningIndicators":true,"showRecentApplications":true,"animateLaunching":true}"#.utf8)
        #expect(try JSONDecoder().decode(ShelfOptions.self, from: old).finderFolders == nil)
        let before = try JSONDecoder().decode(ShelfOptions.self, from: old)
        #expect(before.appearance == nil && before.glassShare == 0)
    }

    @Test func 玻璃最多不透明到八成() {
        var options = ShelfOptions()
        for (saved, share) in [(-5.0, 0.0), (0, 0), (50, 0.5), (80, 0.8), (100, 0.8)] {
            options.glassOpacity = saved
            #expect(options.glassShare == share)
        }
    }
}
