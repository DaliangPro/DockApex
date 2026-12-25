import CoreGraphics

/// 最小化窗口缩略图在 128 见方图标画布上的位置（原点在左下）：窗口按原比例放进画布居中，右下角叠一个小 App 图标。
public enum MinimizedThumbnailGeometry {
    public static let canvas: CGFloat = 128
    /// 缩略图长边；四周留一点，与旁边 App 图标之间不挤。
    public static let longSide: CGFloat = 116
    static let badgeSide: CGFloat = 54

    public static func imageRect(for size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        let scale = longSide / max(size.width, size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: (canvas - fitted.width) / 2, y: (canvas - fitted.height) / 2, width: fitted.width, height: fitted.height)
    }

    /// 小图标压在缩略图右下角、略微探出，不出画布；极窄极扁的窗口上，小图标中心不越过窗口中心。
    public static func badgeRect(for image: CGRect) -> CGRect {
        let x = max(image.maxX - badgeSide + 8, image.midX - badgeSide / 2), y = min(image.minY - 12, image.midY - badgeSide / 2)
        return CGRect(x: min(canvas - badgeSide, x), y: max(0, y), width: badgeSide, height: badgeSide)
    }
}
