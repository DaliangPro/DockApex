import AppKit

/// 废纸篓里有什么。没有“完全磁盘访问权限”时列不出 ~/.Trash 的目录，所以清单由访达给出（清空废纸篓用的同一项“自动化”授权）；
/// 拿到路径后，移入日期、图标和内容都能直接读到，文件也能直接移出（2026-12-22 实测）。
enum TrashContents {
    struct Entry: Sendable {
        let url: URL
        let name: String
        let trashed: Date
        let directory: Bool
    }

    enum Failure: Error { case notPermitted, finder(OSStatus) }

    static var folder: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true) }

    /// 本机和外接磁盘上的废纸篓。
    static func contains(_ url: URL) -> Bool {
        let parts = url.standardizedFileURL.pathComponents
        return parts.contains(".Trashes") || url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/")
    }

    /// 最近移入的排最前。要等访达回复，只在后台线程调用。asking 为 false 时，还没授权就直接算读不到，不弹系统询问。
    static func read(asking: Bool = true) -> Result<[Entry], Failure> {
        func code(_ text: String) -> FourCharCode { text.utf8.reduce(0) { $0 << 8 | FourCharCode($1) } }
        func specifier(want: String, form: String, data: NSAppleEventDescriptor, from container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
            let record = NSAppleEventDescriptor.record()
            record.setDescriptor(.init(typeCode: code(want)), forKeyword: code("want"))
            record.setDescriptor(.init(enumCode: code(form)), forKeyword: code("form"))
            record.setDescriptor(data, forKeyword: code("seld"))
            record.setDescriptor(container, forKeyword: code("from"))
            return record.coerce(toDescriptorType: code("obj "))
        }
        let finder = NSAppleEventDescriptor(bundleIdentifier: "com.apple.finder")
        let permission = finder.aeDesc.map { AEDeterminePermissionToAutomateTarget($0, code("core"), code("getd"), asking) } ?? OSStatus(procNotFound)
        guard permission != OSStatus(errAEEventNotPermitted) else { return .failure(.notPermitted) }
        guard permission == noErr else { return .failure(.finder(permission)) }
        // 每个项目的网址：URL of every item of trash。
        var all = code("all ")
        guard let every = NSAppleEventDescriptor(descriptorType: code("abso"), bytes: &all, length: MemoryLayout<FourCharCode>.size),
              let trash = specifier(want: "prop", form: "prop", data: .init(typeCode: code("trsh")), from: .null()),
              let items = specifier(want: "cobj", form: "indx", data: every, from: trash),
              let urls = specifier(want: "prop", form: "prop", data: .init(typeCode: code("pURL")), from: items) else { return .failure(.finder(OSStatus(paramErr))) }
        let event = NSAppleEventDescriptor(eventClass: code("core"), eventID: code("getd"), targetDescriptor: finder,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(urls, forKeyword: code("----"))
        let reply: NSAppleEventDescriptor
        do { reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 15) }
        catch { return .failure(.finder(OSStatus((error as NSError).code))) }
        if let error = reply.paramDescriptor(forKeyword: code("errn"))?.int32Value, error != 0 { return .failure(.finder(error)) }
        guard let list = reply.paramDescriptor(forKeyword: code("----")) else { return .success([]) }
        // 只有一项时访达也可能直接回一个网址，不包成列表。
        let texts = list.descriptorType == code("list")
            ? (list.numberOfItems > 0 ? (1...list.numberOfItems).compactMap { list.atIndex($0)?.stringValue } : [])
            : [list.stringValue].compactMap { $0 }
        let entries = texts.compactMap { URL(string: $0) }.map { url in
            let values = try? url.resourceValues(forKeys: [.addedToDirectoryDateKey, .isDirectoryKey, .localizedNameKey])
            return Entry(url: url, name: values?.localizedName ?? url.lastPathComponent,
                         trashed: values?.addedToDirectoryDate ?? .distantPast, directory: values?.isDirectory ?? url.hasDirectoryPath)
        }
        return .success(entries.sorted { $0.trashed > $1.trashed })
    }

    /// 移到桌面；桌面上已有同名的就在名字后加序号，不覆盖。
    static func moveToDesktop(_ url: URL) throws -> URL {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let destination = FileManager.default.unusedURL(for: url.lastPathComponent, in: desktop)
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }
}

extension FileManager {
    /// folder 里还没被占用的名字：重名时在扩展名前加“ 2”“ 3”。
    func unusedURL(for name: String, in folder: URL) -> URL {
        let first = folder.appendingPathComponent(name)
        guard fileExists(atPath: first.path) else { return first }
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for number in 2... {
            let next = folder.appendingPathComponent(ext.isEmpty ? "\(stem) \(number)" : "\(stem) \(number).\(ext)")
            if !fileExists(atPath: next.path) { return next }
        }
        return first
    }
}
