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

    func display(_ decoded: UIImage?, renderAtNativeWidth: Bool) {
        nativeSourceImage = renderAtNativeWidth ? decoded : nil
        renderedWidth = 0
        image = decoded
        if nativeSourceImage != nil { setNeedsLayout() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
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

protocol ComicZoomPageViewDelegate: AnyObject {
    func zoomPageViewDidDoubleTap(_ view: ComicZoomPageView)
    func zoomPageViewDidRequestRetry(_ view: ComicZoomPageView)
}

/// 可缩放单页（UIScrollView + UIImageView + 占位/错误）。
final class ComicZoomPageView: UIView {
    weak var delegate: ComicZoomPageViewDelegate?

    private let scrollView = UIScrollView()
    private let imageView = ComicPageImageView()
    private let placeholderLabel = UILabel()
    private let errorView = UIStackView()
    private let retryButton = UIButton(type: .system)
    private var nativeUnavailable = false

    /// 当前绑定的稳定页身份；异步结果核对后显示。
    private(set) var boundPageID: String?
    var hasDisplayedImage: Bool { imageView.image != nil && errorView.isHidden }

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
        delegate?.zoomPageViewDidDoubleTap(self)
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
        guard boundsSize.width > 0, image.size.width > 0 else { return }
        // aspectFit 尺寸：完整显示整图。
        let scale = min(boundsSize.width / image.size.width, boundsSize.height / image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        imageView.frame = CGRect(
            x: max((boundsSize.width - size.width) / 2, 0),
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
        scrollView.zoomScale = 1.0
        markImageLoaded(false, pageText: pageText)
        setNeedsLayout()
    }

    func show(image: UIImage, pageID: String) {
        guard boundPageID == pageID else { return }
        imageView.display(image, renderAtNativeWidth: nativeUnavailable)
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

/// 单页容器页（UIPageViewController 的 page）。
final class ComicReaderPageContentViewController: UIViewController {
    let chapterIndex: Int
    let page: ComicPage
    let zoomView = ComicZoomPageView()
    private var comicBackgroundColor: UIColor = .systemBackground

    init(chapterIndex: Int, page: ComicPage) {
        self.chapterIndex = chapterIndex
        self.page = page
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 应用漫画背景；圆角裁切和卡片阴影都覆盖在这层颜色之上。
    func applyComicBackgroundColor(_ color: UIColor) {
        comicBackgroundColor = color
        if let surface = viewIfLoaded as? ComicPageSurfaceView {
            surface.backgroundColor = color
        }
    }

    override func loadView() {
        // 外层容器承载漫画背景与卡片翻页阴影；zoomView 始终铺满页面。
        let container = ComicPageSurfaceView(frame: .zero)
        container.backgroundColor = comicBackgroundColor
        container.contentView.addSubview(zoomView)
        view = container
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard let surface = view as? ComicPageSurfaceView else { return }
        zoomView.frame = surface.bounds
    }
}

@MainActor
protocol ComicReaderPageEngineDelegate: AnyObject {
    func pageEngineDidTapCenter(_ engine: ComicReaderPageEngine)
    /// 菜单显示时用户滑动翻页：先收起菜单，翻页照常由分页容器完成。
    func pageEngineDidBeginSwipe(_ engine: ComicReaderPageEngine)
}

/// 单页容器（UIPageViewController 横向翻页，跨章节连续）。
/// 数据源按“当前缓冲章节清单”线性展开，页身份 = 章节 index + pageID。
final class ComicReaderPageEngine: UIViewController {
    weak var delegate: ComicReaderPageEngineDelegate?
    weak var session: ComicReaderViewModel?

    var isChromeVisible = false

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

    /// 反转翻页方向：下一张从左侧进入；对平移与卡片生效。变更由上层重建引擎。
    var isRightToLeft = false

    /// 卡片翻页：复用系统分页手势与回弹，仅按滚动进度调整前后两页的图层。变更由上层重建引擎。
    var isCardMode = false

    private var cardScrollObservation: NSKeyValueObservation?
    private weak var observedCardScrollView: UIScrollView?
    /// 跟踪已创建的页控制器，背景色变化时原地刷新而不重建分页引擎。
    private let pageControllers = NSHashTable<ComicReaderPageContentViewController>.weakObjects()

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
        applyPageDirection()
        refreshCardEffect()
        applyComicBackground()
    }

    /// UIPageViewController 的翻页方向由内部滚动视图的书写方向决定：
    /// forceRightToLeft 后 `.forward` 即表现为「右左」翻页。
    private func applyPageDirection() {
        pager.view.semanticContentAttribute = isRightToLeft ? .forceRightToLeft : .forceLeftToRight
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        pager.view.frame = view.bounds
        if isCardMode || observedCardScrollView != nil {
            refreshCardEffect()
        }
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        guard parent == nil else { return }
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
        linearPages = pages
        if (pager.viewControllers?.isEmpty ?? true) && !linearPages.isEmpty {
            if let session {
                showPage(chapterIndex: session.currentChapterIndex, pageIndex: session.currentPageIndex, animated: false)
            } else {
                let first = linearPages[0]
                showPage(chapterIndex: first.chapterIndex, pageIndex: first.page.pageIndex, animated: false)
            }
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
        transitionID &+= 1
        let id = transitionID
        programmaticTransitionID = id
        armTransitionWatchdog()
        if isCardMode { resetCardEffect() }
        let vc = contentViewController(at: position)
        pager.setViewControllers([vc], direction: .forward, animated: animated) { [weak self] _ in
            guard let self, self.programmaticTransitionID == id else { return }
            self.programmaticTransitionID = nil
            self.disarmTransitionWatchdog()
            self.scheduleCardEffectRefresh()
            self.confirmVisibleImageIfCurrent(vc)
            self.schedulePendingPresentation()
        }
        loadPageContent(vc)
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
        // 置空后迟到的完成回调按 id 对不上，直接忽略。
        programmaticTransitionID = nil
        isGestureTransitioning = false
        if let current = pager.viewControllers?.first as? ComicReaderPageContentViewController, pendingPage == nil {
            session?.reportVisiblePosition(chapterIndex: current.chapterIndex, pageIndex: current.page.pageIndex, progressInPage: 0)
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

    private func contentViewController(at position: Int) -> ComicReaderPageContentViewController {
        let entry = linearPages[position]
        let vc = ComicReaderPageContentViewController(chapterIndex: entry.chapterIndex, page: entry.page)
        pageControllers.add(vc)
        vc.applyComicBackgroundColor(comicBackground.resolvedColor(systemIsDark: comicBackgroundSystemIsDark))
        vc.zoomView.delegate = self
        // 创建即加载：滑动到位时首屏已就绪（管线按稳定身份去重，不重复下载）。
        loadPageContent(vc)
        return vc
    }

    private func loadPageContent(_ vc: ComicReaderPageContentViewController) {
        guard let session else { return }
        let total = session.pageCount(chapterIndex: vc.chapterIndex) ?? 0
        let unavailable = vc.page.resource.isNativeUnavailablePage
        let separator = unavailable ? "/" : " / "
        let text = total > 0 ? "\(vc.page.pageIndex + 1)\(separator)\(total)" : "\(vc.page.pageIndex + 1)"
        vc.zoomView.bind(pageID: vc.page.pageID, pageText: text, nativeUnavailable: unavailable)
        loadImage(for: vc, retry: false)
        // 预取相邻页（低优先级）。
        prefetchNeighbors(of: vc)
    }

    /// 页面控制器在入口处的页表下标（按章节 + 稳定页身份定位）。
    private func pagePosition(of vc: ComicReaderPageContentViewController) -> Int? {
        linearPages.firstIndex { $0.chapterIndex == vc.chapterIndex && $0.page.pageID == vc.page.pageID }
    }

    /// 加载（或失败重试）单页图片并回填缩放页视图。
    private func loadImage(for vc: ComicReaderPageContentViewController, retry: Bool) {
        Task { [weak self, weak vc] in
            guard let vc, let session = self?.session else { return }
            let dimension = self?.imagePixelDimension ?? 1024
            do {
                let result: (image: UIImage, pageID: String)
                if retry {
                    result = try await session.retryPage(
                        chapterIndex: vc.chapterIndex, page: vc.page, maxPixelDimension: dimension
                    )
                } else {
                    result = try await session.loadImage(
                        chapterIndex: vc.chapterIndex, page: vc.page, maxPixelDimension: dimension, priority: .userInitiated
                    )
                }
                await MainActor.run {
                    vc.zoomView.show(image: result.image, pageID: result.pageID)
                    self?.confirmVisibleImageIfCurrent(vc)
                }
            } catch {
                await MainActor.run {
                    vc.zoomView.showError(pageID: vc.page.pageID)
                }
            }
        }
    }

    private func confirmVisibleImageIfCurrent(_ vc: ComicReaderPageContentViewController) {
        guard !isGestureTransitioning,
              pager.viewControllers?.first === vc,
              vc.zoomView.boundPageID == vc.page.pageID,
              vc.zoomView.hasDisplayedImage else { return }
        session?.confirmDisplayedImage(chapterIndex: vc.chapterIndex, pageIndex: vc.page.pageIndex)
    }

    private var imagePixelDimension: CGFloat { max(view.bounds.width * traitCollection.displayScale, 1024) }

    private func prefetchNeighbors(of vc: ComicReaderPageContentViewController) {
        guard let session, let position = pagePosition(of: vc) else { return }
        for neighbor in [position - 1, position + 1] {
            guard linearPages.indices.contains(neighbor) else { continue }
            let entry = linearPages[neighbor]
            Task { [weak session] in
                // 与可见页同尺寸档：内存键才一致，进页时直接命中，
                // 不再在翻页动画里异步解码（1024 档喂不了 1284 档的请求）。
                _ = try? await session?.loadImage(
                    chapterIndex: entry.chapterIndex,
                    page: entry.page,
                    maxPixelDimension: self.imagePixelDimension,
                    priority: .utility
                )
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
        let neighbor = active.first { $0.linearPosition != current }?.linearPosition
        let goingForward = neighbor.map { $0 > current } ?? false
        let goingBackward = neighbor.map { $0 < current } ?? false
        for item in active {
            let isBottomPage: Bool
            if item.linearPosition > current {
                isBottomPage = true
            } else if item.linearPosition < current {
                isBottomPage = false
            } else {
                isBottomPage = goingBackward && !goingForward
            }
            item.surface.applyCardLayerState(
                ComicCardPageGeometry.layerState(
                    forPosition: item.position,
                    width: viewportWidth,
                    screenCornerRadius: screenCornerRadius,
                    isBottomPage: isBottomPage
                )
            )
        }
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
              position + 1 < linearPages.count else {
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
        // 进度直报会话（单页模式页内进度恒 0）。
        if pendingPage == nil {
            session?.reportVisiblePosition(chapterIndex: current.chapterIndex, pageIndex: current.page.pageIndex, progressInPage: 0)
        }
        confirmVisibleImageIfCurrent(current)
    }
}

extension ComicReaderPageEngine: ComicZoomPageViewDelegate {
    func zoomPageViewDidDoubleTap(_ view: ComicZoomPageView) {
        view.toggleZoom()
    }

    func zoomPageViewDidRequestRetry(_ view: ComicZoomPageView) {
        guard let current = pager.viewControllers?.first as? ComicReaderPageContentViewController,
              view === current.zoomView else {
            return
        }
        loadImage(for: current, retry: true)
    }
}
