//
//  ComicReaderPageEngine.swift
//  mtsk
//
//  PR-4 单页引擎。对标参考 ComicRPageContainer/Page：
//  每页独立 UIScrollView（双击缩放 + 手势缩放），占位页码，
//  失败页错误视图 + 重试代理。页身份绑定规则与滚动引擎一致。
//

import UIKit

enum ComicPageNumberStyle {
    static let nativeBackground = UIColor(white: 0.109816, alpha: 1)

    static func configure(_ label: UILabel, nativeStyle: Bool, standardSize: CGFloat) {
        label.font = nativeStyle ? .systemFont(ofSize: 100) : .systemFont(ofSize: standardSize, weight: .medium)
        label.textColor = nativeStyle ? .white : .secondaryLabel
    }

    static func frame(in bounds: CGRect, nativeStyle: Bool) -> CGRect {
        nativeStyle ? bounds : CGRect(x: 0, y: bounds.midY - 30, width: bounds.width, height: 60)
    }
}

/// The XBS reader prepares a two-times raster when it needs to resize a downloaded image.
final class ComicPageImageView: UIImageView {
    private var nativeSourceImage: UIImage?
    private var renderedWidth: CGFloat = 0
    /// 横带明暗采样缓存（档位 → 是否偏暗）：滚动时同一页会被反复问，重算要重新裁切。
    private var toneBuckets: [Int: Bool] = [:]
    /// 纵向切成这么多条横带采样：跟得上页面明暗变化，又不至于每行现算。
    private static let toneBucketCount = 20

    /// 增强替换前的那一版位图，供长按对比；None 表示当前显示的就是原图。
    private var comparisonOriginal: UIImage?
    /// 增强结果本身，松开长按后换回来。
    private var comparisonEnhanced: UIImage?
    private var isComparingOriginal = false
    private var didInstallComparison = false
    private let compareBadge = UILabel()

    /// 增强结果走 `isEnhanced: true`，普通图与原图走默认值：
    /// 前者留下替换前的位图，后者清掉对比状态，换页或重载时不会拿上一页的原图对比。
    func display(_ decoded: UIImage?, renderAtNativeWidth: Bool, isEnhanced: Bool = false) {
        if isEnhanced, let current = image, current !== decoded {
            comparisonOriginal = current
        } else if !isEnhanced {
            comparisonOriginal = nil
        }
        comparisonEnhanced = isEnhanced ? decoded : nil
        isComparingOriginal = false
        compareBadge.isHidden = true
        nativeSourceImage = renderAtNativeWidth ? decoded : nil
        renderedWidth = 0
        toneBuckets.removeAll()
        image = decoded
        if nativeSourceImage != nil { setNeedsLayout() }
    }

    /// 长按对比：按住看增强前的原图，松开回到增强图。没有可对比的两份时什么也不做。
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !didInstallComparison else { return }
        didInstallComparison = true
        // UIImageView 默认不接收触摸；长按识别器挂在自己身上，必须先打开交互。
        isUserInteractionEnabled = true
        let press = UILongPressGestureRecognizer(target: self, action: #selector(handleComparisonPress(_:)))
        press.minimumPressDuration = 0.35
        // 与双击缩放、翻页手势并存：长按本身不吞掉其它识别器的触摸。
        press.cancelsTouchesInView = false
        press.delegate = self
        addGestureRecognizer(press)

        compareBadge.text = "原图"
        compareBadge.font = .systemFont(ofSize: 12, weight: .semibold)
        compareBadge.textColor = .white
        compareBadge.textAlignment = .center
        compareBadge.backgroundColor = UIColor.black.withAlphaComponent(0.62)
        compareBadge.layer.cornerRadius = 9
        compareBadge.layer.masksToBounds = true
        compareBadge.isHidden = true
        compareBadge.isUserInteractionEnabled = false
        addSubview(compareBadge)
    }

    @objc private func handleComparisonPress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard !isComparingOriginal, let original = comparisonOriginal else { return }
            isComparingOriginal = true
            image = original
            compareBadge.isHidden = false
        case .ended, .cancelled, .failed:
            guard isComparingOriginal else { return }
            isComparingOriginal = false
            image = comparisonEnhanced
            compareBadge.isHidden = true
        default:
            break
        }
    }

    /// 图片第 `fraction` 条横带是否偏暗（0 顶边、1 底边）；取不到像素时 nil。
    func isDark(atVerticalFraction fraction: CGFloat) -> Bool? {
        guard let image else { return nil }
        let count = Self.toneBucketCount
        let bucket = min(count - 1, max(0, Int(fraction * CGFloat(count))))
        if let cached = toneBuckets[bucket] { return cached }
        let mid = (CGFloat(bucket) + 0.5) / CGFloat(count)
        guard let value = ComicImageTone.bandIsDark(of: image, verticalFraction: mid) else { return nil }
        toneBuckets[bucket] = value
        return value
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let badgeSize = CGSize(width: 44, height: 22)
        compareBadge.frame = CGRect(x: (bounds.width - badgeSize.width) / 2, y: 12,
                                    width: badgeSize.width, height: badgeSize.height)
        guard let source = nativeSourceImage else { return }
        let originalSize = ComicImageDecoder.sourceSize(of: source)
        guard originalSize.width > 0 else { return }
        let screenSize = window?.windowScene?.screen.bounds.size
        let screenWidth = screenSize.map { min($0.width, $0.height) } ?? bounds.width
        let width = floor(min(bounds.width, screenWidth))
        guard width > 0, renderedWidth != width else { return }
        renderedWidth = width
        let height = floor(width * originalSize.height / originalSize.width)
        guard height > 0, width * height <= 4_000_000 else { image = source; return }
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.preferredRange = .standard
        var displaySource = source
        if source.cgImage?.colorSpace?.model == .monochrome {
            // The reference downloader prepares grayscale artwork in RGB before resizing it.
            format.scale = source.scale
            displaySource = UIGraphicsImageRenderer(size: source.size, format: format).image { _ in
                source.draw(in: CGRect(origin: .zero, size: source.size))
            }
        }
        guard originalSize != size else { image = displaySource; return }
        format.scale = 2
        image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            displaySource.draw(in: CGRect(origin: .zero, size: size))
        }
    }
}

extension ComicPageImageView: UIGestureRecognizerDelegate {
    /// 长按对比与双击缩放、滚动平移同时存在：谁先识别都不用让另一个失败。
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

protocol ComicZoomPageViewDelegate: AnyObject {
    /// - Parameter point: 双击位置（被点的页视图坐标）。双页合成后用它决定放大到哪一侧。
    func zoomPageViewDidDoubleTap(_ view: ComicZoomPageView, at point: CGPoint)
    func zoomPageViewDidRequestRetry(_ view: ComicZoomPageView)
}

/// 可缩放单页（UIScrollView + UIImageView + 占位/错误）。
final class ComicZoomPageView: UIView {
    weak var delegate: ComicZoomPageViewDelegate?

    let scrollView = UIScrollView()
    private let imageView = ComicPageImageView()
    private let placeholderLabel = UILabel()
    private let errorView = UIStackView()
    private let retryButton = UIButton(type: .system)
    private var nativeUnavailable = false
    private var lastFitSize = CGSize.zero
    private var lastViewportSize = CGSize.zero
    var horizontalAlignment: CGFloat = 0.5
    /// 双页把两页合成一块，整块才是缩放单元：子页不再自己缩放，避免两页各自放大、中缝错开。
    var allowsStandaloneZoom = true

    /// 当前绑定的稳定页身份；异步结果核对后显示。
    private(set) var boundPageID: String?
    var displayedImage: UIImage? { errorView.isHidden ? imageView.image : nil }
    var hasDisplayedImage: Bool { displayedImage != nil }
    /// 底栏状态行所在高度（自页面底边起算）：由引擎按外壳布局写入。
    var statusProbeBottomInset: CGFloat = 0

    /// 状态行背后是否偏暗：图片铺到那一带就按纸页明暗，留白（或缩放平移中）返回 nil 交给底色判断。
    var statusBackdropIsDark: Bool? {
        guard !nativeUnavailable, imageView.image != nil, imageView.bounds.height > 0,
              bounds.height > 0, scrollView.zoomScale <= 1.001 else { return nil }
        let probeY = bounds.height - statusProbeBottomInset
        guard imageView.frame.minY < probeY, probeY < imageView.frame.maxY,
              imageView.frame.width >= bounds.width - 1 else { return nil }
        return imageView.isDark(atVerticalFraction: (probeY - imageView.frame.minY) / imageView.frame.height)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupUI()
    }

    private func setupUI() {
        backgroundColor = .clear
        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.showsVerticalScrollIndicator = false
        scrollView.showsHorizontalScrollIndicator = false
        addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.clipsToBounds = true
        scrollView.addSubview(imageView)

        placeholderLabel.textAlignment = .center
        placeholderLabel.textColor = .secondaryLabel
        placeholderLabel.font = .systemFont(ofSize: 16, weight: .medium)
        addSubview(placeholderLabel)

        let errorLabel = UILabel()
        errorLabel.text = "图片加载失败"
        errorLabel.textAlignment = .center
        errorLabel.textColor = .secondaryLabel
        errorLabel.font = .systemFont(ofSize: 15)
        retryButton.setTitle("点击重试", for: .normal)
        retryButton.addTarget(self, action: #selector(didTapRetry), for: .touchUpInside)
        errorView.axis = .vertical
        errorView.spacing = 10
        errorView.alignment = .center
        errorView.addArrangedSubview(errorLabel)
        errorView.addArrangedSubview(retryButton)
        errorView.isHidden = true
        addSubview(errorView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    @objc private func didTapRetry() {
        delegate?.zoomPageViewDidRequestRetry(self)
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        delegate?.zoomPageViewDidDoubleTap(self, at: gesture.location(in: self))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        scrollView.frame = bounds
        placeholderLabel.frame = ComicPageNumberStyle.frame(in: bounds, nativeStyle: nativeUnavailable)
        errorView.frame = CGRect(x: 0, y: bounds.height / 2 - 40, width: bounds.width, height: 90)
        layoutImage()
    }

    private func layoutImage() {
        guard let image = imageView.image, !nativeUnavailable else {
            imageView.frame = scrollView.bounds
            scrollView.contentSize = imageView.frame.size
            return
        }
        let boundsSize = scrollView.bounds.size
        guard let size = ComicReadingGeometry.aspectFit(image.size, in: boundsSize) else { return }
        if abs(lastFitSize.width - size.width) < 0.5, abs(lastFitSize.height - size.height) < 0.5,
           lastViewportSize == boundsSize { return }
        lastFitSize = size
        lastViewportSize = boundsSize
        if scrollView.zoomScale > 1 { scrollView.setZoomScale(1, animated: false) }
        imageView.frame = CGRect(
            x: max((boundsSize.width - size.width) * horizontalAlignment, 0),
            y: max((boundsSize.height - size.height) / 2, 0),
            width: size.width,
            height: size.height
        )
        scrollView.contentSize = imageView.frame.size
    }

    func bind(pageID: String, pageText: String, nativeUnavailable: Bool = false) {
        // 同页重复绑定（翻页落定后 didFinishAnimating 会再 bind 一次）：
        // 已出图就原样保留，不清图、不重置缩放，否则每次翻页落地都闪一下。
        if boundPageID == pageID, self.nativeUnavailable == nativeUnavailable, imageView.image != nil {
            return
        }
        boundPageID = pageID
        self.nativeUnavailable = nativeUnavailable
        backgroundColor = nativeUnavailable ? ComicPageNumberStyle.nativeBackground : .clear
        ComicPageNumberStyle.configure(placeholderLabel, nativeStyle: nativeUnavailable, standardSize: 16)
        if nativeUnavailable {
            insertSubview(placeholderLabel, belowSubview: scrollView)
        } else {
            insertSubview(placeholderLabel, aboveSubview: scrollView)
        }
        placeholderLabel.text = pageText
        placeholderLabel.isHidden = false
        errorView.isHidden = true
        imageView.display(nil, renderAtNativeWidth: false)
        lastFitSize = .zero
        lastViewportSize = .zero
        scrollView.zoomScale = 1.0
        markImageLoaded(false, pageText: pageText)
        setNeedsLayout()
    }

    func show(image: UIImage, pageID: String, enhanced: Bool = false) {
        guard boundPageID == pageID else { return }
        imageView.display(image, renderAtNativeWidth: nativeUnavailable, isEnhanced: enhanced)
        placeholderLabel.isHidden = !nativeUnavailable
        errorView.isHidden = true
        markImageLoaded(true, pageText: placeholderLabel.text)
        setNeedsLayout()
    }

    /// 出图状态对 UI 测试可见（与滚动容器同名标识）：存在即代表图片真的渲染了。
    private func markImageLoaded(_ loaded: Bool, pageText: String?) {
        imageView.isAccessibilityElement = loaded
        imageView.accessibilityIdentifier = loaded ? "comic.page.image" : nil
        imageView.accessibilityLabel = loaded ? "漫画图片 \(pageText ?? "") " : nil
    }

    func showError(pageID: String) {
        guard boundPageID == pageID else { return }
        placeholderLabel.isHidden = !nativeUnavailable
        errorView.isHidden = nativeUnavailable
    }

    func toggleZoom() {
        guard allowsStandaloneZoom else { return }
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            scrollView.setZoomScale(2.5, animated: true)
        }
    }
}

extension ComicZoomPageView: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView.image == nil ? nil : imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        // 缩放后居中（小图居中，大图可滚）。
        let boundsSize = scrollView.bounds.size
        var frame = imageView.frame
        frame.origin.x = max((boundsSize.width - frame.width) / 2, 0)
        frame.origin.y = max((boundsSize.height - frame.height) / 2, 0)
        imageView.frame = frame
    }
}

/// 卡片翻页中单页的图层状态；位置相对 UIPageViewController 的滚动视口。
struct ComicCardPageLayerState: Equatable {
    var translationX: CGFloat = 0
    var cornerRadius: CGFloat = 0
    var shadeOpacity: CGFloat = 0
    var zPosition: CGFloat = 0
}

/// 卡片翻页几何：上层页跟随手指，底层页以 30% 位移跟随；
/// 底层页暗度与它被上层页遮住的比例一致，露出后恢复为正常亮度。
enum ComicCardPageGeometry {
    static let depthRatio: CGFloat = 0.30
    static let shadeStrength: CGFloat = 0.70
    static let cornerRadiusRatio: CGFloat = 0.17
    static let settledEpsilon: CGFloat = 0.0005

    /// 页面在分页视口中的归一化位置（页左缘相对视口左缘）；以真实视图坐标换算，兼容反转方向。
    static func normalizedPosition(
        centerX: CGFloat,
        pageWidth: CGFloat,
        viewportWidth: CGFloat
    ) -> CGFloat? {
        guard viewportWidth > 0 else { return nil }
        return (centerX - pageWidth / 2) / viewportWidth
    }

    /// 上层页保持随手指 1:1 移动；底页向同方向只移动 30%，暗度与露出比例一致。
    /// 底页角色由页面顺序决定（前进的下一页 / 回翻的当前页），不再依赖左右侧假设。
    static func layerState(
        forPosition position: CGFloat,
        width: CGFloat,
        screenCornerRadius: CGFloat? = nil,
        isBottomPage: Bool
    ) -> ComicCardPageLayerState {
        guard width > 0, position.isFinite else { return ComicCardPageLayerState() }
        let isActive = abs(position) > settledEpsilon && abs(position) < 1 - settledEpsilon
        guard isActive else { return ComicCardPageLayerState() }
        let radius: CGFloat
        if let screenCornerRadius, screenCornerRadius > 0 {
            radius = min(screenCornerRadius, width / 2)
        } else {
            radius = width * cornerRadiusRatio
        }
        guard isBottomPage else {
            return ComicCardPageLayerState(
                translationX: 0,
                cornerRadius: radius,
                shadeOpacity: 0,
                zPosition: 2
            )
        }
        return ComicCardPageLayerState(
            translationX: -(1 - depthRatio) * position * width,
            cornerRadius: radius,
            shadeOpacity: shadeStrength * abs(position),
            zPosition: 1
        )
    }
}

/// 漫画页表面：正文由 contentView 承载，卡片翻页期间在最上方叠加可调暗度的底页阴影。
final class ComicPageSurfaceView: UIView {
    let contentView = UIView()
    private let cardShadeView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.frame = bounds
        contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(contentView)
        cardShadeView.frame = bounds
        cardShadeView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cardShadeView.backgroundColor = .black
        cardShadeView.isUserInteractionEnabled = false
        cardShadeView.isHidden = true
        addSubview(cardShadeView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        contentView.frame = bounds
        cardShadeView.frame = bounds
    }

    private var appliedCardLayerState: ComicCardPageLayerState?

    func applyCardLayerState(_ state: ComicCardPageLayerState) {
        guard state != appliedCardLayerState else { return }
        appliedCardLayerState = state
        transform = state.translationX == 0
            ? .identity
            : CGAffineTransform(translationX: state.translationX, y: 0)
        layer.zPosition = state.zPosition
        layer.cornerRadius = state.cornerRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = state.cornerRadius > 0
        cardShadeView.alpha = state.shadeOpacity
        cardShadeView.isHidden = state.shadeOpacity <= 0
    }
}

@MainActor final class ComicPageSlot {
    let page: ComicPage
    let view = ComicZoomPageView()
    var imageRequest: Task<Void, Never>?
    var requestedDimension: CGFloat?
    var requestID = UUID()

    init(_ page: ComicPage) { self.page = page }
    deinit { imageRequest?.cancel() }
}

/// One controller represents one screen. Its anchor can be either source page in that screen.
final class ComicReaderPageContentViewController: UIViewController, UIScrollViewDelegate {
    let chapterIndex: Int
    let refreshGeneration: Int
    let slots: [ComicPageSlot]
    private(set) var anchor: ComicPageSlot
    private let orderedSlots: [ComicPageSlot]
    private let spreadScroll: UIScrollView?
    private let spreadCanvas = UIView()
    private var comicBackgroundColor: UIColor = .systemBackground
    /// 合成后页与页之间的间隔。0 表示两张图直接相接，整块作为一页；只有双页用到。
    private static let spineSeam: CGFloat = 0

    var page: ComicPage { anchor.page }
    var zoomView: ComicZoomPageView { anchor.view }
    var zoomScroll: UIScrollView { spreadScroll ?? zoomView.scrollView }

    init(chapterIndex: Int, refreshGeneration: Int, pages: [ComicPage], anchorIndex: Int, isRightToLeft: Bool) {
        self.chapterIndex = chapterIndex
        self.refreshGeneration = refreshGeneration
        let slots = pages.map(ComicPageSlot.init)
        self.slots = slots
        anchor = slots[anchorIndex]
        orderedSlots = isRightToLeft ? Array(slots.reversed()) : slots
        spreadScroll = slots.count == 2 ? UIScrollView() : nil
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func selectAnchor(at index: Int) {
        anchor = slots[index]
    }

    func applyComicBackgroundColor(_ color: UIColor) {
        comicBackgroundColor = color
        viewIfLoaded?.backgroundColor = color
    }

    override func loadView() {
        let container = ComicPageSurfaceView(frame: .zero)
        container.backgroundColor = comicBackgroundColor
        if let scroll = spreadScroll {
            scroll.delegate = self
            scroll.contentInsetAdjustmentBehavior = .never
            scroll.minimumZoomScale = 1
            scroll.maximumZoomScale = 4
            scroll.showsVerticalScrollIndicator = false
            scroll.showsHorizontalScrollIndicator = false
            container.contentView.addSubview(scroll)
            scroll.addSubview(spreadCanvas)
            // 占位、失败重试与图片标识留在各自的子页；缩放只给合成后的整块。
            for (index, slot) in orderedSlots.enumerated() {
                slot.view.horizontalAlignment = index == 0 ? 1 : 0
                slot.view.scrollView.isScrollEnabled = false
                slot.view.scrollView.pinchGestureRecognizer?.isEnabled = false
                slot.view.allowsStandaloneZoom = false
                spreadCanvas.addSubview(slot.view)
            }
        } else {
            container.contentView.addSubview(zoomView)
        }
        view = container
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let scroll = spreadScroll else { zoomView.frame = view.bounds; return }
        // 旋转或分屏改变视口：先回到原比例，再按新视口重排，免得缩放态下的旧画布被拉变形。
        if scroll.frame.size != view.bounds.size, scroll.zoomScale > 1.001 {
            scroll.setZoomScale(1, animated: false)
        }
        scroll.frame = view.bounds
        layoutSpread(in: view.bounds)
    }

    /// 两页同高、边缘相接，画布就是这一整块：缩放、平移与双击都以它为单位，不再各页各放大。
    /// 任一侧还没出图时退回等宽半格，占位与图片标识先落在各自那一侧，出图后再合成。
    private func layoutSpread(in bounds: CGRect) {
        guard let scroll = spreadScroll, bounds.width > 0, bounds.height > 0 else { return }
        // 缩放中改画布会打断手势：松手回到原比例后由下一轮布局补上。
        guard !scroll.isZooming, scroll.zoomScale <= 1.001 else { return }
        let scale = view.window?.windowScene?.screen.scale ?? traitCollection.displayScale
        let sizes = orderedSlots.map { $0.view.displayedImage?.size ?? .zero }
        if let layout = ComicSpreadLayout.layout(pageSizes: sizes, in: bounds.size,
                                                 seam: Self.spineSeam, scale: scale) {
            spreadCanvas.frame = CGRect(origin: .zero, size: layout.groupFrame.size)
            for (slot, frame) in zip(orderedSlots, layout.pageFrames) {
                slot.view.frame = frame.offsetBy(dx: -layout.groupFrame.minX, dy: -layout.groupFrame.minY)
            }
        } else {
            let half = Self.slotViewport(bounds.size, paired: true)
            spreadCanvas.frame = CGRect(origin: .zero, size: bounds.size)
            for (index, slot) in orderedSlots.enumerated() {
                slot.view.frame = CGRect(x: CGFloat(index) * half.width, y: 0, width: half.width, height: half.height)
            }
        }
        scroll.contentSize = spreadCanvas.bounds.size
        centerSpreadCanvas(in: scroll)
    }

    /// 画布小于视口时手动居中：UIScrollView 只在缩放回调里帮忙居中，静止时要自己放。
    private func centerSpreadCanvas(in scroll: UIScrollView) {
        var frame = spreadCanvas.frame
        frame.origin.x = max((scroll.bounds.width - frame.width) / 2, 0)
        frame.origin.y = max((scroll.bounds.height - frame.height) / 2, 0)
        spreadCanvas.frame = frame
    }

    static func slotViewport(_ size: CGSize, paired: Bool) -> CGSize {
        paired ? CGSize(width: max(0, (size.width - spineSeam) / 2), height: size.height) : size
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { spreadCanvas }

    /// 合成块整体缩放时把画布居中；单页由各自滚动视图处理。
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard scrollView === spreadScroll else { return }
        centerSpreadCanvas(in: scrollView)
        // 缩回原比例后补齐缩放期间跳过的那次重排。
        if scrollView.zoomScale <= 1.001 { view.setNeedsLayout() }
    }

    /// 双页只缩放合成后的整块；双击落在哪一侧就放大到那一侧附近。单页仍缩放自己。
    func toggleZoom(at pointInCanvas: CGPoint? = nil) {
        guard let scroll = spreadScroll else { zoomView.toggleZoom(); return }
        guard scroll.zoomScale <= 1.05 else { scroll.setZoomScale(1, animated: true); return }
        let target: CGFloat = 2.5
        if let point = pointInCanvas, spreadCanvas.bounds.width > 0, spreadCanvas.bounds.height > 0 {
            let size = CGSize(width: scroll.bounds.width / target, height: scroll.bounds.height / target)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                   width: size.width, height: size.height), animated: true)
            return
        }
        scroll.setZoomScale(target, animated: true)
    }

    /// 子页里的坐标换到合成块上：双击位置决定放大到哪一页。
    func canvasPoint(from point: CGPoint, in slotView: UIView) -> CGPoint? {
        guard spreadScroll != nil, slotView.isDescendant(of: spreadCanvas) else { return nil }
        return slotView.convert(point, to: spreadCanvas)
    }

    /// 出图或换图之后重排：图片尺寸决定两页的宽度与合成分界。
    func refreshSpreadLayout() {
        guard spreadScroll != nil else { return }
        viewIfLoaded?.setNeedsLayout()
    }
}

@MainActor
protocol ComicReaderPageEngineDelegate: AnyObject {
    func pageEngineDidTapCenter(_ engine: ComicReaderPageEngine)
    /// 菜单显示时用户滑动翻页：先收起菜单，翻页照常由分页容器完成。
    func pageEngineDidBeginSwipe(_ engine: ComicReaderPageEngine)
    func pageEngine(_ engine: ComicReaderPageEngine, didUpdateSwipeHint state: ReaderSwipeGestureHintState?)
    func pageEngine(
        _ engine: ComicReaderPageEngine,
        didTriggerSwipeGesture direction: ReaderSwipeDirection,
        action: ReaderSwipeGestureAction
    )
}

/// 单页容器（UIPageViewController 横向翻页，跨章节连续）。
/// 数据源按“当前缓冲章节清单”线性展开，页身份 = 章节 index + pageID。
final class ComicReaderPageEngine: UIViewController {
    weak var delegate: ComicReaderPageEngineDelegate?
    weak var session: ComicReaderViewModel?

    var isChromeVisible = false
    /// 工具栏收起且未处于缩放态时启用漫画四向自定义滑动手势。
    var allowsCustomSwipeGestures = false {
        didSet {
            guard oldValue != allowsCustomSwipeGestures else { return }
            customSwipeController.isEnabled = allowsCustomSwipeGestures
        }
    }
    var supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = ReaderSwipeGestureConfiguration.comicOnlineSupportedActions {
        didSet {
            customSwipeController.supportedActions = supportedCustomSwipeActions
        }
    }
    private let customSwipeController = ReaderCustomSwipeGestureController(scope: .comic)

    /// 漫画背景：图片以外的整页留白；卡片翻动、圆角裁切和平移都使用这层底色。
    var comicBackground: ComicBackgroundColor = .system {
        didSet {
            guard oldValue != comicBackground else { return }
            applyComicBackground()
        }
    }

    /// 真实设备是否处于深色模式；仅「跟随系统」背景使用，独立于外框/状态栏的强制明暗。
    var comicBackgroundSystemIsDark = false {
        didSet {
            guard oldValue != comicBackgroundSystemIsDark else { return }
            applyComicBackground()
        }
    }

    /// 底栏状态行所在高度（自屏幕底边起算，含安全区）：浮层文字的亮暗按这一带的实际背景决定。
    var statusProbeBottomInset: CGFloat = 0 {
        didSet {
            guard oldValue != statusProbeBottomInset else { return }
            reportStatusBackdrop()
        }
    }

    /// 反转翻页方向：下一张从左侧进入；对平移与卡片生效。变更由上层重建引擎。
    var isRightToLeft = false

    /// 卡片翻页：复用系统分页手势与回弹，仅按滚动进度调整前后两页的图层。变更由上层重建引擎。
    var isCardMode = false
    var spreadMode: ComicSpreadMode = .single {
        didSet { if oldValue != spreadMode { scheduleRegroup() } }
    }
    /// 封面对齐：每章第一页单独占屏，并页从下一对开始；第一章封面本来就单独。
    var spreadAlignsChapterFirstPage = false {
        didSet { if oldValue != spreadAlignsChapterFirstPage { scheduleRegroup() } }
    }
    var horizontalViewportInsets: UIEdgeInsets = .zero {
        didSet { if oldValue != horizontalViewportInsets { viewIfLoaded?.setNeedsLayout() } }
    }

    private var cardScrollObservation: NSKeyValueObservation?
    private weak var observedCardScrollView: UIScrollView?
    /// 跟踪已创建的页控制器，背景色变化时原地刷新而不重建分页引擎。
    private let pageControllers = NSHashTable<ComicReaderPageContentViewController>.weakObjects()
    private var neighborPrefetchTasks: [Task<Void, Never>] = []

    /// 卡片堆叠改过的分页容器及其原始 zPosition，落定后原样还回去。
    private struct CardStackingEntry {
        weak var view: UIView?
        let originalZPosition: CGFloat
    }
    private var cardStackingEntries: [CardStackingEntry] = []

    private var pagingScrollView: UIScrollView? {
        if let observedCardScrollView { return observedCardScrollView }
        return pager.view.subviews.first { $0 is UIScrollView } as? UIScrollView
    }

    private let pager = UIPageViewController(
        transitionStyle: .scroll,
        navigationOrientation: .horizontal,
        options: nil
    )
    /// 线性页表（与会话缓冲章节一致）。
    private var linearPages: [(chapterIndex: Int, page: ComicPage)] = []
    private var grouping = ComicSpreadIndex(chapters: [Int](), solo: { _ in false }, enabled: false)
    private var groupsArePaired = false
    private var regroupScheduled = false
    private var pendingPages: [(chapterIndex: Int, page: ComicPage)]?
    private struct PageRequest {
        let chapterIndex: Int
        let pageIndex: Int
        let animated: Bool
    }
    private var pendingPage: PageRequest?
    private var isGestureTransitioning = false
    private var programmaticTransitionID: UInt64?
    private var transitionID: UInt64 = 0
    private var drainScheduled = false
    private var isTransitionBusy: Bool {
        isGestureTransitioning || programmaticTransitionID != nil || drainScheduled
    }
    /// 过渡兜底期限，与 `MTSKReadPageContainer.transitionWatchdogInterval` 同理：
    /// UIKit 丢了 didFinish / 完成回调时，不让之后的翻页永远排队。
    var transitionWatchdogInterval: TimeInterval = 2.5
    private var transitionWatchdog: DispatchWorkItem?

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(pager)
        view.addSubview(pager.view)
        pager.didMove(toParent: self)
        pager.delegate = self
        pager.dataSource = self

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        pager.view.addGestureRecognizer(tap)
        setupCustomSwipeGesture()
        applyPageDirection()
        refreshCardEffect()
        applyComicBackground()
    }

    private var isCurrentPageZoomed: Bool {
        guard let current = pager.viewControllers?.first as? ComicReaderPageContentViewController else {
            return false
        }
        return current.zoomScroll.zoomScale > 1.01
    }

    private func setupCustomSwipeGesture() {
        customSwipeController.isEnabled = allowsCustomSwipeGestures
        customSwipeController.supportedActions = supportedCustomSwipeActions
        customSwipeController.shouldReceiveTouch = { [weak self] touch in
            guard let self else { return false }
            guard !ReaderCustomSwipeGestureController.isControlTouch(touch),
                  !self.isGestureTransitioning,
                  !self.isCurrentPageZoomed else {
                return false
            }
            return true
        }
        customSwipeController.canBegin = { [weak self] in
            guard let self else { return false }
            return !self.isGestureTransitioning && !self.isCurrentPageZoomed
        }
        customSwipeController.shouldRequireFailureOfOther = { [weak self] other in
            guard let self, let gestureView = other.view else { return false }
            return gestureView === self.pager.view || gestureView.isDescendant(of: self.pager.view)
        }
        customSwipeController.onHintChange = { [weak self] hint in
            guard let self else { return }
            self.delegate?.pageEngine(self, didUpdateSwipeHint: hint)
        }
        customSwipeController.onTrigger = { [weak self] direction, action in
            guard let self else { return }
            self.delegate?.pageEngine(self, didTriggerSwipeGesture: direction, action: action)
        }
        customSwipeController.attach(to: view)
    }

    /// UIPageViewController 的翻页方向由内部滚动视图的书写方向决定：
    /// forceRightToLeft 后 `.forward` 即表现为「右左」翻页。
    private func applyPageDirection() {
        pager.view.semanticContentAttribute = isRightToLeft ? .forceRightToLeft : .forceLeftToRight
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let frame = view.bounds.inset(by: horizontalViewportInsets)
        if pager.view.frame != frame, !frame.isEmpty {
            pager.view.frame = frame
            if let current = pager.viewControllers?.first as? ComicReaderPageContentViewController {
                loadPageContent(current)
            }
        }
        if groupsArePaired != spreadMode.usesSpreads(viewport: pager.view.bounds.size) {
            scheduleRegroup()
        }
        if isCardMode || observedCardScrollView != nil {
            refreshCardEffect()
        }
        reportStatusBackdrop()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard parent == nil else { return }
        cancelNeighborPrefetches()
        // 离开阅读器后不再需要增强结果；回看同一页时按缓存重建。
        ComicUpscaleCoordinator.shared.cancelAll()
        cardScrollObservation = nil
        observedCardScrollView = nil
        if isCardMode { resetCardEffect() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let current = pager.viewControllers?.first as? ComicReaderPageContentViewController {
            confirmVisibleImageIfCurrent(current)
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if isChromeVisible {
            delegate?.pageEngineDidTapCenter(self)
            return
        }
        let point = gesture.location(in: view)
        guard point.y > 88 else { return }
        delegate?.pageEngineDidTapCenter(self)
    }

    /// 装配线性页表（章节切换/清单就绪时调用）。
    func reload(pages: [(chapterIndex: Int, page: ComicPage)]) {
        if isTransitionBusy {
            pendingPages = pages
            return
        }
        let previousGroups = grouping.groups
        let samePages = linearPages.elementsEqual(pages) { $0.chapterIndex == $1.chapterIndex && $0.page == $1.page }
        linearPages = pages
        groupsArePaired = spreadMode.usesSpreads(viewport: pager.view.bounds.size)
        let alignsChapterFirstPage = spreadAlignsChapterFirstPage
        grouping = ComicSpreadIndex(chapters: pages.map(\.chapterIndex), solo: { position in
            let entry = pages[position]
            return entry.page.resource.isNativeUnavailablePage
                || (entry.page.pageIndex == 0 && (entry.chapterIndex == 0 || alignsChapterFirstPage))
                || isWide(session?.measuredSize(forPageID: entry.page.pageID))
        }, enabled: groupsArePaired)
        if !samePages || previousGroups != grouping.groups {
            // UIKit may still hold neighbors from the old grouping.
            pager.dataSource = nil
            pager.dataSource = self
        }
        guard pendingPage == nil, session?.programmaticNavigationTarget == nil,
              let first = pages.first else { return }
        if let current = pager.viewControllers?.first as? ComicReaderPageContentViewController,
           pagePosition(of: current) != nil {
            showPage(chapterIndex: current.chapterIndex, pageIndex: current.page.pageIndex, animated: false)
        } else {
            showPage(chapterIndex: session?.currentChapterIndex ?? first.chapterIndex,
                     pageIndex: session?.currentPageIndex ?? first.page.pageIndex, animated: false)
        }
    }

    private func isWide(_ size: CGSize?) -> Bool {
        guard let size, size.height > 0 else { return false }
        return size.width / size.height >= 1.2
    }

    private func scheduleRegroup() {
        guard !regroupScheduled else { return }
        regroupScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.regroupScheduled = false
            if self.pendingPages == nil { self.reload(pages: self.linearPages) }
        }
    }

    /// 定位到指定页（位置恢复用）。
    func showPage(chapterIndex: Int, pageIndex: Int, animated: Bool) {
        if isTransitionBusy {
            pendingPage = PageRequest(chapterIndex: chapterIndex, pageIndex: pageIndex, animated: animated)
            return
        }
        guard let position = linearPages.firstIndex(where: {
            $0.chapterIndex == chapterIndex && $0.page.pageIndex == pageIndex
        }) else { return }
        let screen = grouping.screensBySource[position]
        let group = grouping.groups[screen]
        let current = pager.viewControllers?.first as? ComicReaderPageContentViewController
        if let current, current.chapterIndex == chapterIndex,
           current.refreshGeneration == session?.refreshGeneration(for: chapterIndex),
           current.slots.map(\.page) == group.map({ linearPages[$0].page }) {
            current.selectAnchor(at: position - group.lowerBound)
            loadPageContent(current)
            confirmVisibleImageIfCurrent(current)
            return
        }
        transitionID &+= 1
        let id = transitionID
        programmaticTransitionID = id
        armTransitionWatchdog()
        if isCardMode { resetCardEffect() }
        let vc = contentViewController(at: screen, anchorPosition: position, reusingImagesFrom: current)
        pager.setViewControllers([vc], direction: .forward, animated: animated) { [weak self] _ in
            guard let self, self.programmaticTransitionID == id else { return }
            self.finishTransition()
        }
    }

    private func armTransitionWatchdog() {
        transitionWatchdog?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.transitionWatchdogFired() }
        transitionWatchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + transitionWatchdogInterval, execute: item)
    }

    private func disarmTransitionWatchdog() {
        transitionWatchdog?.cancel()
        transitionWatchdog = nil
    }

    private func transitionWatchdogFired() {
        transitionWatchdog = nil
        guard isGestureTransitioning || programmaticTransitionID != nil else { return }
        let scrollViews = pager.view.subviews.compactMap { $0 as? UIScrollView }
        if scrollViews.contains(where: { $0.isTracking || $0.isDragging || $0.isDecelerating }) {
            armTransitionWatchdog()
            return
        }
        finishTransition()
    }

    private func finishTransition() {
        programmaticTransitionID = nil
        isGestureTransitioning = false
        disarmTransitionWatchdog()
        if let current = pager.viewControllers?.first as? ComicReaderPageContentViewController {
            loadPageContent(current)
            confirmVisibleImageIfCurrent(current)
        }
        scheduleCardEffectRefresh()
        schedulePendingPresentation()
    }

    private func schedulePendingPresentation() {
        guard !isTransitionBusy, pendingPages != nil || pendingPage != nil else { return }
        drainScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.drainScheduled = false
            guard !self.isTransitionBusy else { return }
            if let pages = self.pendingPages {
                self.pendingPages = nil
                self.reload(pages: pages)
                if self.isTransitionBusy { return }
            }
            if let page = self.pendingPage {
                self.pendingPage = nil
                self.showPage(chapterIndex: page.chapterIndex, pageIndex: page.pageIndex, animated: page.animated)
            }
        }
    }

    private func contentViewController(
        at screen: Int,
        anchorPosition: Int? = nil,
        reusingImagesFrom previous: ComicReaderPageContentViewController? = nil
    ) -> ComicReaderPageContentViewController {
        let group = grouping.groups[screen]
        let entry = linearPages[group.lowerBound]
        let generation = session?.refreshGeneration(for: entry.chapterIndex) ?? 0
        let vc = ComicReaderPageContentViewController(chapterIndex: entry.chapterIndex, refreshGeneration: generation,
            pages: group.map { linearPages[$0].page },
            anchorIndex: (anchorPosition ?? group.lowerBound) - group.lowerBound, isRightToLeft: isRightToLeft)
        pageControllers.add(vc)
        vc.applyComicBackgroundColor(comicBackground.resolvedColor(systemIsDark: comicBackgroundSystemIsDark))
        for slot in vc.slots { slot.view.delegate = self }
        let previousSlots = previous?.chapterIndex == vc.chapterIndex && previous?.refreshGeneration == generation
            ? previous?.slots ?? [] : []
        loadPageContent(vc, reusing: previousSlots)
        return vc
    }

    private func loadPageContent(_ vc: ComicReaderPageContentViewController, reusing previousSlots: [ComicPageSlot] = []) {
        guard let session else { return }
        let total = session.pageCount(chapterIndex: vc.chapterIndex) ?? 0
        let ordered = [vc.anchor] + vc.slots.filter { $0 !== vc.anchor }
        for slot in ordered {
            let page = slot.page
            let unavailable = page.resource.isNativeUnavailablePage
            let separator = unavailable ? "/" : " / "
            let text = total > 0 ? "\(page.pageIndex + 1)\(separator)\(total)" : "\(page.pageIndex + 1)"
            if slot.view.boundPageID != page.pageID {
                slot.view.bind(pageID: page.pageID, pageText: text, nativeUnavailable: unavailable)
                if let previous = previousSlots.first(where: { $0.page == page }),
                   let image = previous.view.displayedImage {
                    slot.view.show(image: image, pageID: page.pageID)
                }
            }
            loadImage(for: vc, slot: slot, retry: false)
        }
        // 复用上一屏的位图或重新绑定时图片尺寸可能刚确定，双页按新尺寸重新合成。
        vc.refreshSpreadLayout()
        if pager.viewControllers?.first === vc { prefetchNeighbors(of: vc) }
    }

    private func pagePosition(of vc: ComicReaderPageContentViewController) -> Int? {
        guard let index = linearPages.firstIndex(where: { $0.chapterIndex == vc.chapterIndex && $0.page.pageID == vc.page.pageID })
        else { return nil }
        return grouping.screensBySource[index]
    }

    /// 加载（或失败重试）单页图片并回填缩放页视图。
    private func loadImage(for vc: ComicReaderPageContentViewController, slot: ComicPageSlot, retry: Bool) {
        let chapter = vc.chapterIndex, page = slot.page
        guard let session, let dimension = imagePixelDimension(for: page, paired: vc.slots.count == 2),
              retry || dimension != slot.requestedDimension else { return }
        slot.imageRequest?.cancel()
        let token = UUID()
        slot.requestID = token
        slot.requestedDimension = dimension
        slot.imageRequest = Task { [weak self, weak vc, weak slot] in
            do {
                let result: (image: UIImage, pageID: String)
                if retry {
                    result = try await session.retryPage(chapterIndex: chapter, page: page, maxPixelDimension: dimension)
                } else {
                    result = try await session.loadImage(chapterIndex: chapter, page: page,
                                                         maxPixelDimension: dimension, priority: .userInitiated)
                }
                guard !Task.isCancelled, let self, let vc, let slot, slot.requestID == token else { return }
                let size = ComicImageDecoder.sourceSize(of: result.image)
                let changedWidthClass = self.isWide(session.measuredSize(forPageID: page.pageID)) != self.isWide(size)
                session.noteMeasuredSize(size, forPageID: page.pageID)
                slot.view.show(image: result.image, pageID: result.pageID)
                vc.refreshSpreadLayout()
                if changedWidthClass, self.groupsArePaired { self.scheduleRegroup() }
                if let tier = session.upscalingMode.tier,
                   let model = session.upscalingModel,
                   ComicUpscalePolicy.shouldEnhance(source: size, demand: dimension,
                                                    isNativeUnavailable: page.resource.isNativeUnavailablePage,
                                                    tier: tier) {
                    self.enhanceInPlace(vc: vc, slot: slot, token: token, image: result.image,
                                        tier: tier, model: model)
                }
                self.confirmVisibleImageIfCurrent(vc)
            } catch {
                guard !Task.isCancelled, let slot, slot.requestID == token, !slot.view.hasDisplayedImage else { return }
                slot.view.showError(pageID: page.pageID)
            }
        }
    }

    /// 普通图先上屏；增强图就绪后，只有同一页仍是当前绑定、开关未关时才原位替换。
    /// 缓存命中时直接换图，不再等一轮推理。失败与取消都保持普通图。
    private func enhanceInPlace(vc: ComicReaderPageContentViewController, slot: ComicPageSlot,
                                token: UUID, image: UIImage, tier: ComicUpscaleTier,
                                model: ComicUpscaleModelSpec) {
        // 只增强已经在窗口里的页；预加载的邻页不触发，避免把预读变成后台增强。
        guard session != nil, vc.viewIfLoaded?.window != nil,
              ComicUpscaleCoordinator.shared.isAvailable else { return }
        let page = slot.page
        if let cached = ComicUpscaleCoordinator.shared.cachedImage(forPageID: page.pageID, image: image,
                                                                   tier: tier, spec: model) {
            slot.view.show(image: cached, pageID: page.pageID, enhanced: true)
            vc.refreshSpreadLayout()
            return
        }
        ComicUpscaleCoordinator.shared.enhance(image: image, pageID: page.pageID, tier: tier,
                                               spec: model) { [weak self, weak slot] enhanced in
            guard let self, let slot, slot.requestID == token,
                  // 中途关掉超分、换档或换模型：晚到的上一轮结果不再上屏。
                  self.session?.upscalingMode.tier == tier,
                  self.session?.upscalingModel == model,
                  slot.view.boundPageID == page.pageID else { return }
            slot.view.show(image: enhanced, pageID: page.pageID, enhanced: true)
            vc.refreshSpreadLayout()
        }
    }

    /// 锚点源页真正出图后才提交阅读位置并确认实际阅读：双页同屏保存的是锚点，
    /// 图片加载失败或尚未落地时不会先占住下一页的位置。
    private func confirmVisibleImageIfCurrent(_ vc: ComicReaderPageContentViewController) {
        guard !isGestureTransitioning, programmaticTransitionID == nil, pendingPage == nil,
              let session, session.programmaticNavigationTarget == nil,
              vc.refreshGeneration == session.refreshGeneration(for: vc.chapterIndex),
              pager.viewControllers?.first === vc, vc.viewIfLoaded?.window != nil,
              vc.zoomView.boundPageID == vc.page.pageID, vc.zoomView.hasDisplayedImage else { return }
        if session.currentChapterIndex != vc.chapterIndex || session.currentPageIndex != vc.page.pageIndex {
            session.reportVisiblePosition(chapterIndex: vc.chapterIndex, pageIndex: vc.page.pageIndex, progressInPage: 0)
        }
        session.confirmDisplayedImage(chapterIndex: vc.chapterIndex, pageIndex: vc.page.pageIndex)
        reportStatusBackdrop()
    }

    private func imagePixelDimension(for page: ComicPage, paired: Bool) -> CGFloat? {
        let size = ComicReaderPageContentViewController.slotViewport(pager.view.bounds.size, paired: paired)
        let scale = view.window?.windowScene?.screen.scale ?? traitCollection.displayScale
        if page.resource.isNativeUnavailablePage { return max(size.width * scale, 1024) }
        return ComicReadingGeometry.decodeDimension(viewport: size, scale: scale,
                                                   source: session?.measuredSize(forPageID: page.pageID))
    }

    private func cancelNeighborPrefetches() {
        neighborPrefetchTasks.forEach { $0.cancel() }
        neighborPrefetchTasks.removeAll()
    }

    private func prefetchNeighbors(of vc: ComicReaderPageContentViewController) {
        cancelNeighborPrefetches()
        guard let session, session.isPrefetchingEnabled, let position = pagePosition(of: vc) else { return }
        for neighbor in [position - 1, position + 1] {
            guard grouping.groups.indices.contains(neighbor) else { continue }
            // 整屏预取：双页屏两页都按对半视口取图，进屏时同档命中。
            let group = grouping.groups[neighbor]
            let paired = group.count == 2
            for source in group {
                let entry = linearPages[source]
                guard let dimension = imagePixelDimension(for: entry.page, paired: paired) else { continue }
                let task = Task { [weak session] in
                    guard !Task.isCancelled else { return }
                    // 与可见页同尺寸档：内存键才一致，进页时直接命中，
                    // 不再在翻页动画里异步解码（1024 档喂不了 1284 档的请求）。
                    _ = try? await session?.loadImage(
                        chapterIndex: entry.chapterIndex,
                        page: entry.page,
                        maxPixelDimension: dimension,
                        priority: .utility
                    )
                }
                neighborPrefetchTasks.append(task)
            }
        }
    }

    // MARK: - 漫画背景

    /// 同一底色覆盖根视图、分页容器和每张页面；固定颜色同时固定引擎内的系统文字明暗。
    private func applyComicBackground() {
        guard isViewLoaded else { return }
        comicBackground.apply(to: view, systemIsDark: comicBackgroundSystemIsDark)
        comicBackground.apply(to: pager.view, systemIsDark: comicBackgroundSystemIsDark)
        let color = comicBackground.resolvedColor(systemIsDark: comicBackgroundSystemIsDark)
        for case let page as ComicReaderPageContentViewController in pageControllers.allObjects {
            page.applyComicBackgroundColor(color)
        }
        reportStatusBackdrop()
    }

    // MARK: - 底栏状态行的可读性

    /// 底栏状态行背后是否偏暗：当前页铺到那一带就按纸页明暗，页图留白时按漫画底色。
    /// 状态行没有底色，文字只能用亮字或暗字里对比度更高的那个。
    private func reportStatusBackdrop() {
        guard let session else { return }
        let current = pager.viewControllers?.first as? ComicReaderPageContentViewController
        current?.zoomView.statusProbeBottomInset = statusProbeBottomInset
        let pageDark = current?.zoomView.statusBackdropIsDark
        session.reportStatusBackdrop(
            isDark: pageDark ?? ComicImageTone.isDark(
                color: comicBackground.resolvedColor(systemIsDark: comicBackgroundSystemIsDark)
            )
        )
    }

    // MARK: - 卡片翻页

    /// 装配卡片效果：只观察横向分页滚动视图的偏移，不接管手势与页码提交。
    private func refreshCardEffect() {
        guard isViewLoaded, isCardMode, let scrollView = pagingScrollView else {
            cardScrollObservation = nil
            observedCardScrollView = nil
            return
        }
        if observedCardScrollView !== scrollView || cardScrollObservation == nil {
            observedCardScrollView = scrollView
            cardScrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.updateCardLayers(cardEffect: true)
                }
            }
        }
        updateCardLayers(cardEffect: true)
    }

    /// 翻页落定后等分页容器完成布局，再清掉最后一帧的位移、圆角和阴影。
    private func scheduleCardEffectRefresh() {
        guard isCardMode else { return }
        DispatchQueue.main.async { [weak self] in
            self?.refreshCardEffect()
        }
    }

    /// 用真实视图坐标定位每张页卡；底页身份按页面顺序判断：
    /// 前进时下一页是底页（从阴影恢复亮度），回翻时当前页是底页（随覆盖变暗）。
    private func updateCardLayers(cardEffect: Bool) {
        let viewport = pager.view!
        let viewportWidth = viewport.bounds.width
        let screenCornerRadius = actualScreenCornerRadius
        var active: [(surface: ComicPageSurfaceView, linearPosition: Int, position: CGFloat)] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        // 每帧先还原本帧之前的堆叠，再按本帧角色重写：UIKit 会复用、替换分页容器，
        // 只在新容器上叠加会残留上一帧的上下层。
        releaseAllCardStacking()
        for case let page as ComicReaderPageContentViewController in pageControllers.allObjects {
            guard let surface = page.viewIfLoaded as? ComicPageSurfaceView else { continue }
            guard cardEffect, viewportWidth > 1, surface.isDescendant(of: viewport),
                  let superview = surface.superview else {
                surface.applyCardLayerState(ComicCardPageLayerState())
                continue
            }
            let visualCenter = superview.convert(surface.center, to: viewport)
            guard let position = ComicCardPageGeometry.normalizedPosition(
                centerX: visualCenter.x,
                pageWidth: surface.bounds.width,
                viewportWidth: viewportWidth
            ), abs(position) > ComicCardPageGeometry.settledEpsilon,
               abs(position) < 1 - ComicCardPageGeometry.settledEpsilon,
               let linearPosition = pagePosition(of: page) else {
                surface.applyCardLayerState(ComicCardPageLayerState())
                continue
            }
            active.append((surface, linearPosition, position))
        }
        guard let current = (pager.viewControllers?.first as? ComicReaderPageContentViewController)
            .flatMap(pagePosition(of:)) else {
            active.forEach { $0.surface.applyCardLayerState(ComicCardPageLayerState()) }
            return
        }
        // 当前页只在「上一页盖入」时才是底页：前进时它是随身带走的那张卡，始终在上层。
        let hasPrevious = active.contains { $0.linearPosition < current }
        let hasNext = active.contains { $0.linearPosition > current }
        for item in active {
            let isBottomPage: Bool
            if item.linearPosition > current {
                isBottomPage = true
            } else if item.linearPosition < current {
                isBottomPage = false
            } else {
                isBottomPage = hasPrevious && !hasNext
            }
            let state = ComicCardPageGeometry.layerState(
                forPosition: item.position,
                width: viewportWidth,
                screenCornerRadius: screenCornerRadius,
                isBottomPage: isBottomPage
            )
            item.surface.applyCardLayerState(state)
            // 页面视图自身的 zPosition 只在自己容器内生效，跨页顺序得写到容器上。
            applyCardStacking(state.zPosition, for: item.surface)
        }
    }

    /// 卡片之间谁盖住谁只能写在分页滚动视图的子视图上：页面视图被 UIKit 放进自己的分页容器后，
    /// 改它自己的 zPosition 仅在该容器内部生效，跨页仍按容器顺序渲染；而容器顺序在书写方向反转时
    /// 会镜像，正是未反转时上下层角色颠倒的来源。逐层向上写，不假设容器的嵌套层数。
    private func applyCardStacking(_ zPosition: CGFloat, for surface: ComicPageSurfaceView) {
        guard let scrollView = pagingScrollView, surface.isDescendant(of: scrollView) else { return }
        var node = surface.superview
        while let view = node, view !== scrollView {
            if !cardStackingEntries.contains(where: { $0.view === view }) {
                cardStackingEntries.append(CardStackingEntry(view: view, originalZPosition: view.layer.zPosition))
            }
            view.layer.zPosition = zPosition
            node = view.superview
        }
    }

    /// 堆叠回到装配前的顺序；顺带丢掉已释放的容器记录。
    private func releaseAllCardStacking() {
        var kept: [CardStackingEntry] = []
        for entry in cardStackingEntries {
            guard let view = entry.view else { continue }
            view.layer.zPosition = entry.originalZPosition
            kept.append(entry)
        }
        cardStackingEntries = kept
    }

    /// 读取当前设备的真实屏幕圆角（UIKit 未公开公开属性）；读取不到时使用几何比例回退。
    private var actualScreenCornerRadius: CGFloat? {
        let screen = view.window?.windowScene?.screen ?? UIScreen.main
        guard let number = screen.value(forKey: "_displayCornerRadius") as? NSNumber else { return nil }
        let radius = CGFloat(truncating: number)
        return radius > 0 ? radius : nil
    }

    private func resetCardEffect() {
        guard pagingScrollView != nil else { return }
        updateCardLayers(cardEffect: false)
    }
}

// MARK: - UIPageViewControllerDataSource / Delegate

extension ComicReaderPageEngine: UIPageViewControllerDataSource {
    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        guard let current = viewController as? ComicReaderPageContentViewController,
              let position = pagePosition(of: current),
              position > 0 else {
            return nil
        }
        return contentViewController(at: position - 1)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        guard let current = viewController as? ComicReaderPageContentViewController,
              let position = pagePosition(of: current),
              position + 1 < grouping.groups.count else {
            return nil
        }
        return contentViewController(at: position + 1)
    }
}

extension ComicReaderPageEngine: UIPageViewControllerDelegate {
    func pageViewController(
        _ pageViewController: UIPageViewController,
        willTransitionTo pendingViewControllers: [UIViewController]
    ) {
        guard programmaticTransitionID == nil else { return }
        if isChromeVisible {
            delegate?.pageEngineDidBeginSwipe(self)
        }
        isGestureTransitioning = true
        armTransitionWatchdog()
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        guard programmaticTransitionID == nil else { return }
        defer {
            isGestureTransitioning = false
            disarmTransitionWatchdog()
            schedulePendingPresentation()
            scheduleCardEffectRefresh()
        }
        guard finished, completed,
              let current = pageViewController.viewControllers?.first as? ComicReaderPageContentViewController else {
            return
        }
        isGestureTransitioning = false
        loadPageContent(current)
        // 手势落定后同样等锚点图真正显示再提交位置。
        confirmVisibleImageIfCurrent(current)
    }
}

extension ComicReaderPageEngine: ComicZoomPageViewDelegate {
    func zoomPageViewDidDoubleTap(_ view: ComicZoomPageView, at point: CGPoint) {
        guard let current = pager.viewControllers?.first as? ComicReaderPageContentViewController,
              current.slots.contains(where: { $0.view === view }) else { return }
        // 双页把两页合成一块，缩放只作用于整块；双击在哪一侧就放大到哪一侧。
        current.toggleZoom(at: current.canvasPoint(from: point, in: view))
    }

    func zoomPageViewDidRequestRetry(_ view: ComicZoomPageView) {
        guard let current = pager.viewControllers?.first as? ComicReaderPageContentViewController,
              let slot = current.slots.first(where: { $0.view === view }) else {
            return
        }
        loadImage(for: current, slot: slot, retry: true)
    }
}
