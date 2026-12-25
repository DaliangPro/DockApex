import Foundation

/// 读系统 Dock 固定项里的 App 路径，首次启动导入图标时用。
public enum DockLayout {
    public static func appURL(in tile: [String: Any]) -> URL? {
        guard tile["tile-type"] as? String == "file-tile",
              let data = tile["tile-data"] as? [String: Any],
              let file = data["file-data"] as? [String: Any],
              let value = file["_CFURLString"] as? String else { return nil }
        if value.hasPrefix("file:") {
            return URL(string: value)?.standardizedFileURL.resolvingSymlinksInPath()
        }
        if value.hasPrefix("/") {
            return URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath()
        }
        return nil
    }
}
