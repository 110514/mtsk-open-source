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
        backgroundColor = .systemBackground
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
        backgroundColor = nativeUnavailable ? ComicPageNumberStyle.nativeBackground : .systemBackground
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

/// 单页容器页（UIPageViewController 的 page）。
final class ComicReaderPageContentViewController: UIViewController {
    let chapterIndex: Int
    let page: ComicPage
    let zoomView = ComicZoomPageView()
    /// 相邻页间隔（参考翻页菜单的「有间隔」）；0 即无间隔。
    var horizontalInset: CGFloat = 0

    init(chapterIndex: Int, page: ComicPage) {
        self.chapterIndex = chapterIndex
        self.page = page
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        // 外层容器承载页间隔：zoomView 自身始终铺满页面，间隔由这里让出。
        let container = UIView()
        container.backgroundColor = .systemBackground
        container.addSubview(zoomView)
        view = container
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        zoomView.frame = view.bounds.insetBy(dx: horizontalInset, dy: 0)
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

    /// 日漫模式：从右往左翻（参考「右左」）。变更由上层 `.id` 重建引擎生效。
    var isRightToLeft = false {
        didSet { applyPageDirection() }
    }

    /// 相邻页之间留间隔（参考「有间隔」）。
    var hasPageGap = false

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
        view.backgroundColor = .systemBackground
        addChild(pager)
        view.addSubview(pager.view)
        pager.didMove(toParent: self)
        pager.delegate = self
        pager.dataSource = self

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        pager.view.addGestureRecognizer(tap)
        applyPageDirection()
    }

    /// UIPageViewController 的翻页方向由内部滚动视图的书写方向决定：
    /// forceRightToLeft 后 `.forward` 即表现为「右左」翻页。
    private func applyPageDirection() {
        pager.view.semanticContentAttribute = isRightToLeft ? .forceRightToLeft : .forceLeftToRight
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        pager.view.frame = view.bounds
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
        let vc = contentViewController(at: position)
        pager.setViewControllers([vc], direction: .forward, animated: animated) { [weak self] _ in
            guard let self, self.programmaticTransitionID == id else { return }
            self.programmaticTransitionID = nil
            self.disarmTransitionWatchdog()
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
        vc.horizontalInset = hasPageGap ? ComicPageTurnMode.pageGap / 2 : 0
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
