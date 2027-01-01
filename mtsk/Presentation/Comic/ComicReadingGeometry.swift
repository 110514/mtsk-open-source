import Foundation

/// The preference does not change the turn mode or the persisted source-page number.
///
/// 界面上已经是「双页阅读」开关（`ComicReaderSettings.isSpreadEnabled`），取值保持兼容：
/// `single` = 关，`auto` = 开；`dual` 是旧版「尽量并排」的取值，仍可解码，只是门槛更宽松。
enum ComicSpreadMode: String, CaseIterable, Identifiable {
    case single, auto, dual
    var id: String { rawValue }

    /// 横屏窗口按宽度门槛决定是否并页；设备形态不再是门槛，iPhone 横屏同样可用。
    /// 竖屏无论多宽都单页：并排两页后每页太窄，反而比单页小。
    func usesSpreads(viewport: CGSize) -> Bool {
        guard self != .single, viewport.width > viewport.height else { return false }
        return viewport.width >= (self == .auto ? 760 : 640)
    }
}

/// Maps source order to screens. A wide or explicitly solo page breaks the current pair.
struct ComicSpreadIndex {
    let groups: [Range<Int>]
    let screensBySource: [Int]

    init<Chapter: Equatable>(chapters: [Chapter], solo: (Int) -> Bool, enabled: Bool) {
        var groups: [Range<Int>] = []
        var screens: [Int] = []
        var index = 0
        while index < chapters.count {
            let next = index + 1
            let paired = enabled && next < chapters.count && chapters[index] == chapters[next]
                && !solo(index) && !solo(next)
            let end = paired ? next + 1 : next
            screens += Array(repeating: groups.count, count: end - index)
            groups.append(index..<end)
            index = end
        }
        self.groups = groups
        screensBySource = screens
    }
}

/// Viewport and source sizes are kept separate so the same geometry serves display and enhancement.
enum ComicReadingGeometry {
    static func aspectFit(_ source: CGSize, in viewport: CGSize) -> CGSize? {
        guard source.width.isFinite, source.height.isFinite, source.width > 0, source.height > 0,
              viewport.width.isFinite, viewport.height.isFinite, viewport.width > 0, viewport.height > 0 else { return nil }
        let ratio = source.width / source.height
        guard ratio.isFinite, ratio > 0 else { return nil }
        let width = min(viewport.width, viewport.height * ratio)
        return CGSize(width: width, height: width / ratio)
    }

    static func decodeDimension(viewport: CGSize, scale: CGFloat, source: CGSize?) -> CGFloat? {
        guard viewport.width > 0, viewport.height > 0, scale > 0 else { return nil }
        let fitted = source.flatMap { aspectFit($0, in: viewport) } ?? viewport
        let width = fitted.width * scale, height = fitted.height * scale
        guard width.isFinite, height.isFinite else { return nil }
        // The image decoder interprets its input as a width for long strips.
        let strip = source.map { $0.height / $0.width > 2.5 } ?? false
        let limit: CGFloat = strip ? 4096 / max(1, height / width) : 4096
        let requested = strip ? width : max(width, height)
        return max(1, min(ceil(requested / 64) * 64, floor(limit)))
    }
}

/// 双页合成：两页按同一高度并排成一块，整块才是缩放单元。
///
/// 合成之前，两页各自在等宽的半格里 `aspectFit`：高度不一定相同，中缝是一条固定宽度的
/// 背景缝。缩放到 2.5x 时这条缝跟着放大到十几点，看上去就是两页各自放大、中间裂开一条底色。
/// 合成之后两页共用一个高度、边缘相接，画布本身就是这一整块，缩放、平移与双击都只作用于它。
enum ComicSpreadLayout {
    struct Layout: Equatable {
        /// 每页的可见框，顺序即视觉顺序（左 → 右），坐标相对屏。
        let pageFrames: [CGRect]
        /// 两页合起来的外框：画布与缩放都以它为准。
        let groupFrame: CGRect
        /// 实际生效的页间间隔。
        let seam: CGFloat
    }

    /// - Parameters:
    ///   - pageSizes: 每页图片的尺寸，顺序即视觉顺序；任一页尺寸无效就返回 nil，调用方退回占位布局。
    ///   - box: 可用区域。
    ///   - seam: 页与页之间的间隔；0 表示两张图直接相接，作为一整页。
    ///   - scale: 大于 0 时把页框的左右边缘对齐到设备像素——相邻两页的边缘来自同一个数，
    ///     一起取整后仍然相等，缩放后不会露出半像素宽的底色。
    static func layout(pageSizes: [CGSize], in box: CGSize, seam: CGFloat = 0, scale: CGFloat = 0) -> Layout? {
        guard !pageSizes.isEmpty,
              box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return nil }
        var ratios: [CGFloat] = []
        ratios.reserveCapacity(pageSizes.count)
        for size in pageSizes {
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
            let ratio = size.width / size.height
            guard ratio.isFinite, ratio > 0 else { return nil }
            ratios.append(ratio)
        }
        let requestedSeam = seam.isFinite ? max(0, seam) : 0
        let gaps = requestedSeam * CGFloat(pageSizes.count - 1)
        let available = box.width - gaps
        guard available > 0 else { return nil }
        let height = min(box.height, available / ratios.reduce(0, +))
        guard height.isFinite, height > 0 else { return nil }

        let widths = ratios.map { $0 * height }
        let total = widths.reduce(0, +) + gaps
        guard total.isFinite, total > 0 else { return nil }
        let top = (box.height - height) / 2
        var left = (box.width - total) / 2
        var frames: [CGRect] = []
        frames.reserveCapacity(widths.count)
        for width in widths {
            frames.append(CGRect(x: left, y: top, width: width, height: height))
            left += width + requestedSeam
        }
        let pageFrames = scale > 0 ? frames.map { pixelAligned($0, scale: scale) } : frames
        var group = pageFrames[0]
        for frame in pageFrames.dropFirst() { group = group.union(frame) }
        return Layout(pageFrames: pageFrames, groupFrame: group, seam: requestedSeam)
    }

    private static func pixelAligned(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let minX = (rect.minX * scale).rounded() / scale
        let maxX = (rect.maxX * scale).rounded() / scale
        return CGRect(x: minX, y: rect.minY, width: max(0, maxX - minX), height: rect.height)
    }
}
