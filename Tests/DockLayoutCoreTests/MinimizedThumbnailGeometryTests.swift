import CoreGraphics
import Testing
@testable import DockLayoutCore

@Suite("最小化窗口缩略图的位置")
struct MinimizedThumbnailGeometryTests {
    private let canvas = CGRect(x: 0, y: 0, width: 128, height: 128)

    @Test("保持窗口比例，长边一致，居中")
    func keepsAspect() {
        for size in [CGSize(width: 1440, height: 900), CGSize(width: 400, height: 1200), CGSize(width: 700, height: 700)] {
            let rect = MinimizedThumbnailGeometry.imageRect(for: size)
            #expect(abs(rect.width / rect.height - size.width / size.height) < 0.001)
            #expect(abs(max(rect.width, rect.height) - 116) < 0.001)
            #expect(abs(rect.midX - 64) < 0.001 && abs(rect.midY - 64) < 0.001)
        }
    }

    @Test("小图标在右下角，不出画布，极扁极窄的窗口也一样")
    func badgeStaysInside() {
        for size in [CGSize(width: 1440, height: 900), CGSize(width: 300, height: 1200), CGSize(width: 3000, height: 60), CGSize(width: 40, height: 2000)] {
            let image = MinimizedThumbnailGeometry.imageRect(for: size), badge = MinimizedThumbnailGeometry.badgeRect(for: image)
            #expect(canvas.contains(badge))
            #expect(badge.intersects(image))
            #expect(badge.midX >= image.midX && badge.midY <= image.midY + 0.001)
        }
    }

    @Test("没有尺寸时返回空")
    func emptySize() { #expect(MinimizedThumbnailGeometry.imageRect(for: .zero) == .zero) }
}
