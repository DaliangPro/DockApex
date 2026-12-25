import AppKit
import QuickLookThumbnailing

/// 收纳栏里文件的内容缩略图：由系统“快速查看”在后台生成，只存内存。没有内容可看的（App、文件夹、压缩包）返回 nil，用文件图标。
@MainActor
final class FileThumbnailCache {
    static let shared = FileThumbnailCache()
    private var images: [String: NSImage?] = [:]
    private var waiters: [String: [@MainActor () -> Void]] = [:]

    /// 生成好的缩略图；还没好时返回 nil，好了回调一次。
    func thumbnail(forFile path: String, then: @escaping @MainActor () -> Void) -> NSImage? {
        if let known = images[path] { return known }
        if waiters[path] != nil { waiters[path]?.append(then); return nil }
        waiters[path] = [then]
        let request = QLThumbnailGenerator.Request(fileAt: URL(fileURLWithPath: path), size: CGSize(width: 128, height: 128), scale: 2,
                                                   representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { result, _ in
            let image = result?.cgImage
            Task { @MainActor in FileThumbnailCache.shared.finish(path, image) }
        }
        return nil
    }

    private func finish(_ path: String, _ image: CGImage?) {
        if images.count > 200 { images.removeAll() }
        images[path] = .some(image.map { NSImage(cgImage: $0, size: NSSize(width: CGFloat($0.width) / 2, height: CGFloat($0.height) / 2)) })
        for waiter in waiters.removeValue(forKey: path) ?? [] { waiter() }
    }

    /// 只留还在收纳栏里的；文件重新放进来时会重新生成。
    func keep(_ paths: Set<String>) { images = images.filter { paths.contains($0.key) } }
}

/// 对收纳栏里的文件做的事：压缩、移到别的文件夹。都不覆盖已有文件。
enum FileShelfActions {
    /// 压成一个 zip，放在第一个文件旁边。多个文件可能来自不同文件夹，先集中到临时文件夹（同一磁盘上只是引用，不占空间）。
    static func compress(_ urls: [URL]) throws -> URL {
        let manager = FileManager.default
        guard let first = urls.first else { throw CocoaError(.fileNoSuchFile) }
        let folder = first.deletingLastPathComponent()
        let stage = try manager.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: folder, create: true)
        defer { try? manager.removeItem(at: stage) }
        let content = stage.appendingPathComponent("内容", isDirectory: true)
        try manager.createDirectory(at: content, withIntermediateDirectories: false)
        for url in urls { try manager.copyItem(at: url, to: manager.unusedURL(for: url.lastPathComponent, in: content)) }
        let archive = stage.appendingPathComponent("归档.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", "--sequesterRsrc", content.path, archive.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        let name = urls.count == 1 ? first.deletingPathExtension().lastPathComponent : "归档"
        let destination = manager.unusedURL(for: name + ".zip", in: folder)
        try manager.moveItem(at: archive, to: destination)
        return destination
    }

    /// 返回移成功的和没移成的说明；目标里已有同名文件时不移、不覆盖。
    static func move(_ urls: [URL], to folder: URL) -> (moved: [URL], failures: [String]) {
        var moved: [URL] = [], failures: [String] = []
        for url in urls {
            let destination = folder.appendingPathComponent(url.lastPathComponent)
            guard destination.standardizedFileURL != url.standardizedFileURL else { moved.append(url); continue }
            do { try FileManager.default.moveItem(at: url, to: destination); moved.append(url) }
            catch { failures.append("\(url.lastPathComponent)：\(error.localizedDescription)") }
        }
        return (moved, failures)
    }
}
