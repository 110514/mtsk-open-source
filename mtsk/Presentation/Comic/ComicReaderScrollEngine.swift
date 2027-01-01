//
//  ComicReaderScrollEngine.swift
//  mtsk
//
//  PR-4 连续滚动引擎。对标参考 ComicRScrollContainer/Cell：
//  UITableView 可变行高、占位页码、失败重试、章节边界行、位置恢复、预加载开关。
//  图片按稳定页身份绑定，复用 cell 的异步结果核对后显示，不串页。
//

import Network
import UIKit

private final class NativeComicChapterFooter: UIControl {
    enum State { case idle, loading, finished }
    static let height: CGFloat = 44
    let label = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private(set) var phase: State = .idle

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textAlignment = .center
        label.isAccessibilityElement = false
        addSubview(label)
        spinner.hidesWhenStopped = true
        addSubview(spinner)
        setTextColor(ComicBackgroundColor.system.secondaryTextColor(
            systemIsDark: UITraitCollection.current.userInterfaceStyle == .dark
        ))
        isAccessibilityElement = true
        accessibilityIdentifier = "comic.nativeChapterFooter"
        setPhase(.idle)
    }

    required init?(coder: NSCoder) { nil }

    func setTextColor(_ color: UIColor) {
        label.textColor = color
        spinner.color = color
    }

    func setPhase(_ next: State) {
        phase = next
        switch next {
        case .idle: label.text = "点击或上拉加载更多"
        case .loading: label.text = "正在加载更多的数据..."
        case .finished: label.text = "已经全部加载完毕"
        }
        if next == .loading { spinner.startAnimating() } else { spinner.stopAnimating() }
        accessibilityLabel = label.text
        accessibilityTraits = next == .idle ? [.button] : [.staticText]
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
        let textWidth = (label.text ?? "").size(withAttributes: [.font: label.font as Any]).width
        spinner.center = CGPoint(x: bounds.midX - textWidth / 2 - 25, y: bounds.midY)
    }
}

private final class ComicFooterTableView: UITableView {
    weak var chapterFooter: UIView?

    override func layoutSubviews() {
        super.layoutSubviews()
        if let chapterFooter {
            chapterFooter.frame = CGRect(x: 0, y: contentSize.height, width: bounds.width, height: NativeComicChapterFooter.height)
        }
    }
}

private final class NativeComicPendingChapterCell: UITableViewCell {
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = ComicPageNumberStyle.nativeBackground
        let panel = UIView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.clipsToBounds = true
        panel.layer.cornerRadius = 5
        contentView.addSubview(panel)
        // 与 SwiftUI 的 AppGlass 对齐：iOS 26 原生玻璃，iOS 18–25 超薄材质，开启「降低透明度」用不透明底。
        let material: UIView
        if UIAccessibility.isReduceTransparencyEnabled {
            let solid = UIView()
            solid.backgroundColor = .secondarySystemBackground
            material = solid
        } else if #available(iOS 26.0, *) {
            material = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        } else {
            material = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
        }
        material.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        material.frame = panel.bounds
        panel.addSubview(material)

        let foreground = UIColor(white: 0, alpha: 0.7)
        let indicator = UIActivityIndicatorView(style: .large)
        indicator.color = foreground
        indicator.startAnimating()
        let caption = UILabel()
        caption.text = "章节加载中"
        caption.font = .systemFont(ofSize: 16, weight: .semibold)
        caption.textColor = foreground
        let stack = UIStackView(arrangedSubviews: [indicator, caption])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            panel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -20)
        ])
        isAccessibilityElement = true
        accessibilityLabel = caption.text
    }

    required init?(coder: NSCoder) { nil }
}

/// 滚动行模型：章节边界 or 图片页。
enum ComicScrollRow: Equatable {
    case page(chapterIndex: Int, page: ComicPage)
    case chapterStatus(chapterIndex: Int, isPrevious: Bool, state: ComicChapterLoadState)
    case bookEnd(chapterIndex: Int)

    var chapterIndex: Int {
        switch self {
        case .chapterStatus(let index, _, _), .page(let index, _), .bookEnd(let index): return index
        }
    }

    var layoutID: String {
        switch self {
        case .page(let index, let page): return "page:\(index):\(page.pageID)"
        case .chapterStatus(let index, _, _): return "status:\(index)"
        case .bookEnd(let index): return "end:\(index)"
        }
    }

    var boundaryText: String? {
        switch self {
        case .page: return nil
        case .bookEnd: return "已读完最后一章"
        case .chapterStatus(_, let isPrevious, let state):
            let chapter = isPrevious ? "上一章" : "下一章"
            switch state {
            case .notRequested: return "点击加载\(chapter)"
            case .loading: return "正在加载\(chapter)…"
            case .failed: return "\(chapter)加载失败 · 点击重试"
            case .ready: return nil
            }
        }
    }

    var canRequestChapter: Bool {
        if case .chapterStatus(_, _, let state) = self { return state == .notRequested || state == .failed }
        return false
    }
}

/// 滚动容器回调（会话进度由引擎直报 session；此处仅处理页面级事件）。
@MainActor
protocol ComicReaderScrollEngineDelegate: AnyObject {
    func scrollEngineDidTapCenter(_ engine: ComicReaderScrollEngine)
    /// 菜单显示时用户开始滑动：先收起菜单，滚动照常进行。
    func scrollEngineDidBeginSwipe(_ engine: ComicReaderScrollEngine)
    func scrollEngine(_ engine: ComicReaderScrollEngine, didRequestChapter index: Int)
    func scrollEngine(_ engine: ComicReaderScrollEngine, didUpdateSwipeHint state: ReaderSwipeGestureHintState?)
    func scrollEngine(
        _ engine: ComicReaderScrollEngine,
        didTriggerSwipeGesture direction: ReaderSwipeDirection,
        action: ReaderSwipeGestureAction
    )
}

final class ComicScrollImageCell: UITableViewCell {
    static let reuseID = "ComicScrollImageCell"

    private let pageImageView = ComicPageImageView()
    private let placeholderLabel = UILabel()
    private let errorView = UIStackView()
    private let retryButton = UIButton(type: .system)
    private let errorLabel = UILabel()
    private let dividerView = UIView()
    private var nativeDownloadIndicator: UIActivityIndicatorView?

    /// 当前绑定的稳定页身份；异步结果返回时核对，不一致直接丢弃。
    private(set) var boundPageID: String?
    var hasDisplayedImage: Bool { pageImageView.image != nil && errorView.isHidden }
    /// 当前显示的图片；增强替换时判断是否仍是同一张。
    var displayedImage: UIImage? { hasDisplayedImage ? pageImageView.image : nil }

    /// 页面图片在整行第 `fraction` 高度处的明暗；还没出图时 nil。
    func pageIsDark(atVerticalFraction fraction: CGFloat) -> Bool? {
        guard hasDisplayedImage else { return nil }
        return pageImageView.isDark(atVerticalFraction: fraction)
    }
    var onImageDisplayed: ((ComicScrollImageCell) -> Void)?
    private var boundPage: ComicPage?
    private var usesNativeRaster = false
    private var loadGeneration = UUID()
    private var loadTask: Task<Void, Never>?
    private var loadFailed = false
    private var imageIdentity: String?
    private var imageLoader: ((@escaping (UIImage?, String, String?) -> Void) -> Task<Void, Never>?)?
    private var retryHandler: (() -> Void)?

    deinit { loadTask?.cancel() }

    var showsDivider: Bool = false {
        didSet { dividerView.isHidden = !showsDivider }
    }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        setupUI()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupUI()
    }

    private func setupUI() {
        backgroundColor = .clear
        selectionStyle = .none

        pageImageView.contentMode = .scaleAspectFit
        pageImageView.clipsToBounds = true
        contentView.addSubview(pageImageView)

        placeholderLabel.textAlignment = .center
        placeholderLabel.textColor = .secondaryLabel
        placeholderLabel.font = .systemFont(ofSize: 14, weight: .medium)
        contentView.addSubview(placeholderLabel)

        errorLabel.text = "图片加载失败"
        errorLabel.textAlignment = .center
        errorLabel.textColor = .secondaryLabel
        errorLabel.font = .systemFont(ofSize: 14)
        retryButton.setTitle("点击重试", for: .normal)
        retryButton.addTarget(self, action: #selector(didTapRetry), for: .touchUpInside)
        errorView.axis = .vertical
        errorView.spacing = 8
        errorView.alignment = .center
        errorView.addArrangedSubview(errorLabel)
        errorView.addArrangedSubview(retryButton)
        errorView.isHidden = true
        contentView.addSubview(errorView)

        dividerView.backgroundColor = .separator
        dividerView.isHidden = true
        contentView.addSubview(dividerView)
    }

    @objc private func didTapRetry() {
        retryHandler?()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelLoading()
        imageLoader = nil
        loadFailed = false
        imageIdentity = nil
        boundPageID = nil
        boundPage = nil
        usesNativeRaster = false
        loadGeneration = UUID()
        retryHandler = nil
        onImageDisplayed = nil
        pageImageView.display(nil, renderAtNativeWidth: false)
        errorView.isHidden = true
        placeholderLabel.isHidden = false
        markImageLoaded(false, pageIndex: nil)
    }

    /// 出图状态对 UI 测试可见：`comic.page.image` 存在即代表图片真的渲染了。
    private func markImageLoaded(_ loaded: Bool, pageIndex: Int?) {
        pageImageView.isAccessibilityElement = loaded
        pageImageView.accessibilityIdentifier = loaded ? "comic.page.image" : nil
        pageImageView.accessibilityLabel = loaded ? "漫画图片 \((pageIndex ?? 0) + 1)" : nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        pageImageView.frame = bounds
        nativeDownloadIndicator?.frame = CGRect(x: bounds.midX - 10, y: bounds.midY - 10, width: 20, height: 20)
        placeholderLabel.frame = ComicPageNumberStyle.frame(in: bounds, nativeStyle: usesNativeRaster)
        errorView.frame = CGRect(x: 0, y: bounds.height / 2 - 40, width: bounds.width, height: 80)
        dividerView.frame = CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
    }

    /// 绑定页面并启动加载。load 返回 (image, pageID)，pageID 不符则丢弃。
    func configure(
        page: ComicPage,
        pageText: String,
        showsDivider: Bool,
        nativeSource: Bool = false,
        initialImage: UIImage? = nil,
        imageIdentity: String? = nil,
        onRetry: @escaping () -> Void,
        load: @escaping (@escaping (UIImage?, String, String?) -> Void) -> Task<Void, Never>?
    ) {
        self.showsDivider = showsDivider
        let unavailable = page.resource.isNativeUnavailablePage
        let nativeRaster = nativeSource || unavailable
        placeholderLabel.text = nativeRaster ? "\(page.pageIndex + 1)" : pageText
        retryHandler = onRetry
        // Layout/settings updates for the same page must retain the rendered image.
        let identity = imageIdentity ?? page.pageID
        if boundPage == page, self.imageIdentity == identity, usesNativeRaster == nativeRaster,
           pageImageView.image != nil || loadTask != nil { return }
        cancelLoading()
        self.imageIdentity = identity
        usesNativeRaster = nativeRaster
        imageLoader = load
        loadFailed = false
        boundPage = page
        boundPageID = page.pageID
        backgroundColor = nativeRaster ? ComicPageNumberStyle.nativeBackground : .clear
        ComicPageNumberStyle.configure(placeholderLabel, nativeStyle: nativeRaster, standardSize: 14)
        if nativeRaster {
            contentView.insertSubview(placeholderLabel, belowSubview: pageImageView)
        } else {
            contentView.insertSubview(placeholderLabel, aboveSubview: pageImageView)
        }
        placeholderLabel.isHidden = initialImage != nil && !nativeRaster
        errorView.isHidden = true
        pageImageView.display(initialImage, renderAtNativeWidth: nativeRaster)
        markImageLoaded(initialImage != nil, pageIndex: page.pageIndex)
        resumeLoading()
    }

    /// UITableView can keep a prepared cell offscreen, then display it without
    /// calling cellForRowAt again. Retain the loader so that display can resume it.
    func resumeLoading() {
        guard loadTask == nil, !loadFailed, pageImageView.image == nil, errorView.isHidden,
              let page = boundPage, let load = imageLoader else { return }
        if usesNativeRaster {
            if nativeDownloadIndicator == nil {
                // The reference uses UIKit's white-large artwork inside a 20-point indicator.
                let indicator = UIActivityIndicatorView(style: .whiteLarge)
                indicator.color = .white
                pageImageView.addSubview(indicator)
                nativeDownloadIndicator = indicator
                setNeedsLayout()
            }
            nativeDownloadIndicator?.startAnimating()
        }
        loadGeneration = UUID()
        let generation = loadGeneration
        let boundID = page.pageID
        loadTask = load { [weak self] image, loadedPageID, failureReason in
            guard let self, self.loadGeneration == generation,
                  self.boundPageID == boundID, loadedPageID == boundID else { return }
            self.loadTask = nil
            self.nativeDownloadIndicator?.stopAnimating()
            if let image {
                self.pageImageView.display(image, renderAtNativeWidth: self.usesNativeRaster)
                self.placeholderLabel.isHidden = !self.usesNativeRaster
                self.errorView.isHidden = true
                self.markImageLoaded(true, pageIndex: page.pageIndex)
                self.onImageDisplayed?(self)
            } else {
                self.showError(pageText: self.placeholderLabel.text ?? "", reason: failureReason)
            }
            self.setNeedsLayout()
        }
    }

    /// 原位替换同一页的图片（增强结果）；页身份不符或正在加载新页时丢弃。
    func show(image: UIImage, pageID: String, enhanced: Bool = false) {
        guard boundPageID == pageID, loadTask == nil, errorView.isHidden else { return }
        pageImageView.display(image, renderAtNativeWidth: usesNativeRaster, isEnhanced: enhanced)
        placeholderLabel.isHidden = !usesNativeRaster
        markImageLoaded(true, pageIndex: boundPage?.pageIndex)
        setNeedsLayout()
    }

    func cancelLoading() {
        nativeDownloadIndicator?.stopAnimating()
        loadGeneration = UUID()
        loadTask?.cancel()
        loadTask = nil
    }

    /// 加载失败态（调用方已捕获错误时直接展示，不经过 load 闭包）。
    func showError(pageText: String, reason: String? = nil) {
        nativeDownloadIndicator?.stopAnimating()
        loadFailed = true
        let unavailable = boundPage?.resource.isNativeUnavailablePage == true
        placeholderLabel.isHidden = !unavailable
        errorView.isHidden = unavailable
        errorLabel.text = reason.map { "图片加载失败：\($0)" } ?? "图片加载失败"
        markImageLoaded(false, pageIndex: nil)
    }
}

/// A slow, interrupted transfer already provides spacing between attempts.
@MainActor
final class ComicChapterRecovery {
    static let minimumStartInterval: TimeInterval = 1
    static let maximumStartWindow: TimeInterval = 15
    static let maximumRetries = 8

    private var interruption: ComicChapterInterruption
    private let isStillVisible: () -> Bool
    private let retry: () async -> ComicChapterInterruption?
    private let monitor = NWPathMonitor()
    private var timer: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var pathAvailable: Bool?
    private var pendingRestoration = false
    private var fastFailures = 0
    private var attempts = 0
    private var lastAutomaticStart: TimeInterval?
    private var stopped = false

    init(interruption: ComicChapterInterruption, isStillVisible: @escaping () -> Bool,
         retry: @escaping () async -> ComicChapterInterruption?) {
        self.interruption = interruption
        self.isStillVisible = isStillVisible
        self.retry = retry
        pathAvailable = interruption.cause == .connection(.notConnectedToInternet) ? false : nil
        record(interruption)
    }

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            Task { @MainActor in
                switch status {
                case .satisfied: self?.pathChanged(available: true)
                case .unsatisfied: self?.pathChanged(available: false)
                default: break
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "comic.chapter.reachability"))
        schedule()
    }

    private func record(_ failure: ComicChapterInterruption) {
        interruption = failure
        fastFailures = failure.requestFailed - failure.requestStarted < Self.minimumStartInterval ? fastFailures + 1 : 0
    }

    static func nextStart(after failure: ComicChapterInterruption, fastFailures: Int) -> TimeInterval {
        let interval: TimeInterval
        switch failure.cause {
        case .serverWait(let until):
            return max(until, failure.requestStarted + minimumStartInterval)
        case .connection(.networkConnectionLost), .connection(.timedOut):
            // A series of immediate disconnects eventually backs off to a four-second interval.
            interval = minimumStartInterval * pow(2, Double(min(2, max(0, fastFailures - 4))))
        case .connection:
            // DNS and a refused connection give no evidence that a transfer just completed.
            interval = min(4, 2 * max(1, Double(fastFailures)))
        }
        return max(failure.requestFailed, failure.requestStarted + interval)
    }

    func pathChanged(available: Bool) {
        guard !stopped else { return }
        let previous = pathAvailable
        pathAvailable = available
        if !available {
            pendingRestoration = false
        } else if previous == false {
            pendingRestoration = true
        } else {
            return
        }
        if request == nil { schedule() }
    }

    private func schedule() {
        guard !stopped, request == nil else { return }
        timer?.cancel()
        let now = ProcessInfo.processInfo.systemUptime
        let expiry = interruption.firstFailure + Self.maximumStartWindow
        guard attempts < Self.maximumRetries, now < expiry, isStillVisible() else { cancel(); return }
        var next = Self.nextStart(after: interruption, fastFailures: fastFailures)
        if pendingRestoration, case .connection = interruption.cause { next = now }
        if let lastAutomaticStart { next = max(next, lastAutomaticStart + Self.minimumStartInterval) }
        let wake = pathAvailable == false ? expiry : min(next, expiry)
        timer = Task { [weak self] in
            let delay = wake - ProcessInfo.processInfo.systemUptime
            if delay > 0 {
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.startAttempt()
        }
    }

    private func startAttempt() {
        let now = ProcessInfo.processInfo.systemUptime
        guard !stopped, request == nil, isStillVisible(), now < interruption.firstFailure + Self.maximumStartWindow else {
            cancel()
            return
        }
        guard pathAvailable != false else { schedule(); return }
        pendingRestoration = false
        attempts += 1
        lastAutomaticStart = now
        let retry = self.retry
        request = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let failure = await retry()
            guard !Task.isCancelled, let self else { return }
            request = nil
            guard let failure else { cancel(); return }
            record(failure)
            schedule()
        }
    }

    func cancel() {
        stopped = true
        timer?.cancel()
        request?.cancel()
        monitor.cancel()
    }

    deinit {
        timer?.cancel()
        request?.cancel()
        monitor.cancel()
    }
}

final class ComicReaderScrollEngine: UIViewController {
    weak var delegate: ComicReaderScrollEngineDelegate?
    weak var session: ComicReaderViewModel? {
        didSet {
            guard oldValue !== session else { return }
            stopNativeRecovery()
            pendingNativeChapter = nil
            finishedNativeChapter = nil
            failedNativeChapter = nil
            nativeBoundary = nil
        }
    }

    let tableView: UITableView = ComicFooterTableView(frame: .zero, style: .plain)
    private let nativeFooter = NativeComicChapterFooter(frame: .zero)
    private var nativeBoundary: ComicScrollRow?
    private var pendingNativeChapter: Int?
    private var finishedNativeChapter: Int?
    private var failedNativeChapter: Int?
    private var nativeRecoveryChapter: Int?
    private var nativeRecovery: ComicChapterRecovery?
    private var isReaderOffscreen = false
    private var triggeredFooterThisDrag = false

    /// 工具栏可见时点按正文收起（与小说容器同一交互）。
    var isChromeVisible = false
    /// 工具栏收起且无面板遮挡时启用漫画四向自定义滑动手势。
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
    /// 漫画背景：图片以外的上下留白；表格和章节间隔都透出同一底色。
    var comicBackground: ComicBackgroundColor = .system {
        didSet {
            guard oldValue != comicBackground, isViewLoaded else { return }
            applyComicBackground()
        }
    }
    /// 真实设备是否处于深色模式；仅「跟随系统」背景使用，独立于外框/状态栏的强制明暗。
    var comicBackgroundSystemIsDark = false {
        didSet {
            guard oldValue != comicBackgroundSystemIsDark, isViewLoaded else { return }
            applyComicBackground()
        }
    }

    /// 底栏状态行所在高度（自屏幕底边起算，含安全区）：浮层文字的亮暗按这一带的实际背景决定。
    var statusProbeBottomInset: CGFloat = 0 {
        didSet {
            guard oldValue != statusProbeBottomInset, isViewLoaded else { return }
            reportStatusBackdrop()
        }
    }
    var showsDividers = false
    var prefetchingEnabled = true {
        didSet { if !prefetchingEnabled { cancelPrefetches() } }
    }
    var chapterHeaderStyle = ReaderPageHeaderStyle(fontSize: 15, fontWeight: 2) {
        didSet {
            guard oldValue != chapterHeaderStyle, isViewLoaded else { return }
            // 字体变化不重建图片 cell，也不改变当前滚动位置。
            for cell in tableView.visibleCells {
                guard let path = tableView.indexPath(for: cell), rows.indices.contains(path.row) else { continue }
                if case .page = rows[path.row] { continue }
                cell.textLabel?.font = chapterHeaderStyle.font
            }
        }
    }
    var fastScrollEnabled = false

    private var rows: [ComicScrollRow] = []
    private var rowHeights: [Int: CGFloat] = [:]
    private var contentWidth: CGFloat = 300
    private var lastReportedKey = ""
    private var lastReportedProgress: CGFloat = -1
    private var isRestoringPosition = false
    private var restorePositionGeneration = 0
    private var heightUpdateScheduled = false
    private var needsHeightRefresh = false
    /// 量出新高度、还没生效的行。滚动途中先更新整行在阅读线以下的那些（见 `flushDeferredLayout`）。
    private var pendingHeightRows = IndexSet()
    /// 换过行之后 `pendingHeightRows` 已作废，之前没生效的高度只能等滑动停下整体刷新。
    private var heightRefreshNeedsRest = false
    private var deferredRows: [ComicScrollRow]?
    private var requestedNextChapter: Int?
    private var requestedPreviousChapter: Int?
    private var lastReportTime: CFTimeInterval = 0
    private let imageCells = NSHashTable<ComicScrollImageCell>.weakObjects()
    private var prefetchTasks: [IndexPath: (key: String, generation: UUID, task: Task<Void, Never>)] = [:]

    private var isScrolling: Bool {
        tableView.isTracking || tableView.isDragging || tableView.isDecelerating
    }

    private var imagePixelDimension: CGFloat {
        max(view.bounds.width * traitCollection.displayScale, 1024)
    }
    // A small presentation cache supplies reused cells synchronously. It shares
    // UIImage instances with the pipeline and is released with this reader.
    private let displayedImages: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 12
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        MemoryPressureCoordinator.shared.register(self)
        applyComicBackground()
        tableView.dataSource = self
        tableView.delegate = self
        tableView.prefetchDataSource = self
        tableView.separatorStyle = .none
        // 全屏漫画：内容铺满并可滚到状态栏/横条之下，不要系统再补一圈安全区内边距。
        tableView.contentInsetAdjustmentBehavior = .never
        // Heights are explicitly calculated; estimates must not repeatedly adjust
        // the content size/offset as cells enter the viewport during a gesture.
        tableView.estimatedRowHeight = 0
        tableView.showsVerticalScrollIndicator = false
        tableView.register(ComicScrollImageCell.self, forCellReuseIdentifier: ComicScrollImageCell.reuseID)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "ComicBoundaryCell")
        tableView.register(NativeComicPendingChapterCell.self, forCellReuseIdentifier: "ComicPendingNativeChapter")
        view.addSubview(tableView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        tableView.addGestureRecognizer(tap)
        setupCustomSwipeGesture()
        nativeFooter.addTarget(self, action: #selector(requestNativeFooter), for: .touchUpInside)
        NotificationCenter.default.addObserver(self, selector: #selector(stopNativeRecovery), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(updateNativeRecovery), name: UIApplication.didBecomeActiveNotification, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let anchor = viewportAnchor()
        let previousHeight = tableView.bounds.height
        if tableView.frame != view.bounds { tableView.frame = view.bounds }
        let width = max(view.bounds.width, 1)
        let placeholderHeightChanged = abs(view.bounds.height - previousHeight) > 0.5 && rows.contains {
            if case .page(_, let page) = $0 { return page.resource.isNativeUnavailablePage }
            return false
        }
        if abs(width - contentWidth) > 0.5 || placeholderHeightChanged {
            cancelPrefetches()
            let progress = anchor.map { value in
                let height = max(tableView.rectForRow(at: IndexPath(row: rows.firstIndex(of: value.row) ?? 0, section: 0)).height, 1)
                return value.offsetInRow / height
            }
            contentWidth = width
            rowHeights.removeAll()
            tableView.reloadData()
            tableView.layoutIfNeeded()
            if let anchor, let progress,
               let index = rows.firstIndex(of: anchor.row) {
                let height = tableView.rectForRow(at: IndexPath(row: index, section: 0)).height
                restoreAnchor((anchor.row, progress * height))
            }
        }
        reportStatusBackdrop()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isReaderOffscreen = false
        updateNativeRecovery()
        for case let cell as ComicScrollImageCell in tableView.visibleCells {
            cell.resumeLoading()
            if cell.hasDisplayedImage {
                confirmDisplayedImageIfVisible(for: cell, at: nil)
            }
        }
    }

    private func setupCustomSwipeGesture() {
        customSwipeController.isEnabled = allowsCustomSwipeGestures
        customSwipeController.supportedActions = supportedCustomSwipeActions
        customSwipeController.shouldReceiveTouch = { [weak self] touch in
            guard let self else { return false }
            if ReaderCustomSwipeGestureController.isControlTouch(touch) { return false }
            if let touchView = touch.view, touchView === self.nativeFooter || touchView.isDescendant(of: self.nativeFooter) {
                return false
            }
            return true
        }
        customSwipeController.shouldRequireFailureOfOther = { [weak self] other in
            guard let self, let gestureView = other.view else { return false }
            return gestureView === self.tableView || gestureView.isDescendant(of: self.tableView)
        }
        customSwipeController.onHintChange = { [weak self] hint in
            guard let self else { return }
            self.delegate?.scrollEngine(self, didUpdateSwipeHint: hint)
        }
        customSwipeController.onTrigger = { [weak self] direction, action in
            guard let self else { return }
            self.delegate?.scrollEngine(self, didTriggerSwipeGesture: direction, action: action)
        }
        customSwipeController.attach(to: view)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isReaderOffscreen = true
        stopNativeRecovery()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        cancelPrefetches()
        for cell in imageCells.allObjects { cell.cancelLoading() }
    }

    private func cancelPrefetches() {
        for entry in prefetchTasks.values { entry.task.cancel() }
        prefetchTasks.removeAll()
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if isChromeVisible {
            delegate?.scrollEngineDidTapCenter(self)
            return
        }
        let point = gesture.location(in: tableView)
        if let path = tableView.indexPathForRow(at: point), rows.indices.contains(path.row),
           rows[path.row].canRequestChapter {
            delegate?.scrollEngine(self, didRequestChapter: rows[path.row].chapterIndex)
            return
        }
        guard point.y > 88 else { return }
        delegate?.scrollEngineDidTapCenter(self)
    }

    private func viewportAnchor() -> (row: ComicScrollRow, offsetInRow: CGFloat)? {
        let visible = tableView.indexPathsForVisibleRows?.sorted().map(\.row).filter { rows.indices.contains($0) } ?? []
        // A loading status can disappear; anchor to an image whenever possible.
        guard let index = visible.first(where: { if case .page = rows[$0] { return true }; return false })
                ?? visible.first else { return nil }
        let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
        return (rows[index], tableView.contentOffset.y - rect.minY)
    }

    private func restoreAnchor(_ anchor: (row: ComicScrollRow, offsetInRow: CGFloat)?) {
        guard let anchor, let index = rows.firstIndex(where: { $0.layoutID == anchor.row.layoutID }) else { return }
        let rect = tableView.rectForRow(at: IndexPath(row: index, section: 0))
        let minimum = -tableView.adjustedContentInset.top
        let maximum = max(minimum, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let target = min(max(minimum, rect.minY + anchor.offsetInRow), maximum)
        if abs(tableView.contentOffset.y - target) > 0.5 {
            tableView.setContentOffset(CGPoint(x: tableView.contentOffset.x, y: target), animated: false)
        }
    }

    enum ComicRowsUpdateMode: Equatable {
        case explicitNavigation
        case appendWhileScrolling
        case preserveViewport
    }

    /// 更新章节窗口，仅插入/删除变化的行，已显示的图片 cell 原样保留。
    func reload(rows: [ComicScrollRow], forNavigation: Bool = false) {
        if isScrolling, !forNavigation, !self.rows.isEmpty {
            // Keep the existing coordinate system for the entire gesture. Only
            // append later chapters now; prepends/removals wait for deceleration.
            deferredRows = rows
            applyRows(Self.appendingRowsWhileScrolling(rows, to: self.rows), mode: .appendWhileScrolling)
            return
        }
        deferredRows = nil
        applyRows(rows, mode: forNavigation ? .explicitNavigation : .preserveViewport)
    }

    private func resolvedNativeBoundary(for incoming: [ComicScrollRow]) -> ComicScrollRow? {
        guard session?.usesNativeXBS == true else { return nil }
        return incoming.last.flatMap { row -> ComicScrollRow? in
            switch row {
            case .bookEnd, .chapterStatus(_, false, _): return row
            default: return nil
            }
        }
    }

    @discardableResult
    private func updateNativeFooter(for incoming: [ComicScrollRow]) -> Bool {
        let previous = nativeBoundary
        nativeBoundary = resolvedNativeBoundary(for: incoming)
        var invalidatedHeights = false
        if previous != nativeBoundary {
            if let previous, let index = rows.firstIndex(of: previous) {
                rowHeights[index] = nil
                invalidatedHeights = true
            }
            if let nativeBoundary, let index = rows.firstIndex(of: nativeBoundary) {
                rowHeights[index] = nil
                invalidatedHeights = true
            }
        }
        guard let nativeBoundary else {
            if nativeFooter.superview != nil {
                nativeFooter.removeFromSuperview()
                (tableView as? ComicFooterTableView)?.chapterFooter = nil
                tableView.contentInset.bottom -= NativeComicChapterFooter.height
                rowHeights.removeAll()
                invalidatedHeights = true
            }
            return invalidatedHeights
        }
        if nativeFooter.superview == nil {
            tableView.addSubview(nativeFooter)
            (tableView as? ComicFooterTableView)?.chapterFooter = nativeFooter
            tableView.contentInset.bottom += NativeComicChapterFooter.height
            rowHeights.removeAll()
            invalidatedHeights = true
        }
        switch nativeBoundary {
        case .bookEnd(let chapter):
            failedNativeChapter = nil
            if pendingNativeChapter != nil || previous.map({ $0 != nativeBoundary }) == true {
                finishedNativeChapter = chapter
            }
            pendingNativeChapter = nil
            nativeFooter.setPhase(finishedNativeChapter == chapter ? .finished : .idle)
        case .chapterStatus(let chapter, false, let state):
            let previousFailed = failedNativeChapter
            if failedNativeChapter != chapter { failedNativeChapter = nil }
            if let requested = pendingNativeChapter, requested != chapter {
                pendingNativeChapter = nil
                // The reference reader prepares the successor when the chapter just
                // appended is already visible, including a tall page starting onscreen.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.nativeBoundary == nativeBoundary, self.nativeFooter.phase == .idle,
                          self.tableView.indexPathsForVisibleRows?.contains(where: { path in
                              guard self.rows.indices.contains(path.row) else { return false }
                              if case .page(let index, _) = self.rows[path.row] { return index == requested }
                              return false
                          }) == true else { return }
                    self.requestNativeFooter()
                }
            }
            if state == .failed {
                pendingNativeChapter = nil
                failedNativeChapter = chapter
                finishedNativeChapter = session?.isLastChapter(chapter) == true ? chapter : nil
            }
            if previousFailed != failedNativeChapter, let index = rows.firstIndex(of: nativeBoundary) {
                rowHeights[index] = nil
                invalidatedHeights = true
            }
            if finishedNativeChapter == chapter {
                nativeFooter.setPhase(.finished)
            } else if pendingNativeChapter == chapter {
                nativeFooter.setPhase(.loading)
            } else {
                nativeFooter.setPhase(.idle)
            }
        default: break
        }
        tableView.setNeedsLayout()
        return invalidatedHeights
    }

    @objc private func requestNativeFooter() {
        guard let boundary = nativeBoundary, nativeFooter.phase == .idle else { return }
        switch boundary {
        case .bookEnd(let chapter):
            finishedNativeChapter = chapter
            nativeFooter.setPhase(.finished)
        case .chapterStatus(let chapter, false, _):
            pendingNativeChapter = chapter
            nativeFooter.setPhase(.loading)
            delegate?.scrollEngine(self, didRequestChapter: chapter)
        default: break
        }
    }

    private var visibleInterruptedChapter: Int? {
        guard let chapter = failedNativeChapter, !isReaderOffscreen, viewIfLoaded?.window != nil,
              UIApplication.shared.applicationState != .background, session?.canRecoverInterruptedChapter(chapter) == true,
              let row = rows.lastIndex(of: .chapterStatus(chapterIndex: chapter, isPrevious: false, state: .failed)),
              tableView.rectForRow(at: IndexPath(row: row, section: 0)).intersects(tableView.bounds) else { return nil }
        return chapter
    }

    @objc private func stopNativeRecovery() {
        nativeRecovery?.cancel()
        nativeRecovery = nil
        nativeRecoveryChapter = nil
    }

    @objc private func updateNativeRecovery() {
        let chapter = visibleInterruptedChapter
        guard chapter != nativeRecoveryChapter else { return }
        stopNativeRecovery()
        guard let chapter, let session, let interruption = session.interruption(at: chapter) else { return }
        nativeRecoveryChapter = chapter
        let recovery = ComicChapterRecovery(interruption: interruption, isStillVisible: { [weak self] in
            self?.visibleInterruptedChapter == chapter
        },
        retry: { [weak session] in
            await session?.recoverInterruptedChapter(chapter)
            return session?.interruption(at: chapter)
        })
        nativeRecovery = recovery
        recovery.start()
    }

    static func appendingRowsWhileScrolling(_ incoming: [ComicScrollRow], to current: [ComicScrollRow]) -> [ComicScrollRow] {
        guard let lastPage = current.lastIndex(where: { if case .page = $0 { return true }; return false }) else { return current }
        let lastChapter = current[lastPage].chapterIndex
        var tail = incoming.filter { $0.chapterIndex > lastChapter }
        if tail.isEmpty, incoming.contains(.bookEnd(chapterIndex: lastChapter)) {
            tail = [.bookEnd(chapterIndex: lastChapter)]
        }
        // Replace only the trailing loading row. Everything above it keeps its
        // coordinates, so a ready chapter can join during deceleration.
        return tail.isEmpty ? current : Array(current[...lastPage]) + tail
    }

    private func applyRows(_ rows: [ComicScrollRow], mode: ComicRowsUpdateMode) {
        defer { updateNativeRecovery() }
        guard rows != self.rows else {
            let hadFooter = nativeFooter.superview != nil
            let invalidatedHeights = updateNativeFooter(for: self.rows)
            if invalidatedHeights, !self.rows.isEmpty {
                let footerChanged = (nativeFooter.superview != nil) != hadFooter
                UIView.performWithoutAnimation {
                    if footerChanged || tableView.window == nil || tableView.numberOfRows(inSection: 0) != self.rows.count {
                        tableView.reloadData()
                    } else {
                        tableView.beginUpdates()
                        tableView.endUpdates()
                    }
                }
            }
            return
        }
        // UIKit's cancellation callbacks use the old index paths. Invalidate them
        // before changing the chapter window; visible callers remain independent.
        cancelPrefetches()
        let preservingPosition = (mode == .preserveViewport)
        let wasRestoringPosition = isRestoringPosition
        isRestoringPosition = true
        defer { isRestoringPosition = wasRestoringPosition }
        let anchor = preservingPosition ? viewportAnchor() : nil
        let oldRows = self.rows
        let difference = rows.difference(from: oldRows)
        let removals = difference.removals.map { change -> IndexPath in
            if case .remove(let offset, _, _) = change { return IndexPath(row: offset, section: 0) }
            preconditionFailure("Expected removal")
        }
        let insertions = difference.insertions.map { change -> IndexPath in
            if case .insert(let offset, _, _) = change { return IndexPath(row: offset, section: 0) }
            preconditionFailure("Expected insertion")
        }
        let incomingNativeBoundary = resolvedNativeBoundary(for: rows)
        let footerAttachmentChanged = (incomingNativeBoundary != nil) != (nativeFooter.superview != nil)
        let canBatchUpdate = !oldRows.isEmpty
            && mode != .explicitNavigation
            && !footerAttachmentChanged
            && tableView.window != nil
            && tableView.numberOfRows(inSection: 0) == oldRows.count

        let commitModel = {
            // Exclude rows with pending measured height changes (or all rows if a full
            // height refresh was queued) so stale estimated heights are never carried over.
            let invalidatedOldRows = self.heightRefreshNeedsRest ? IndexSet(oldRows.indices) : self.pendingHeightRows
            let knownHeights: [String: CGFloat] = mode == .explicitNavigation
                ? [:]
                : Dictionary(uniqueKeysWithValues: oldRows.enumerated().compactMap { index, row in
                    guard !invalidatedOldRows.contains(index) else { return nil }
                    return self.rowHeights[index].map { (row.layoutID, $0) }
                })
            self.rows = rows
            self.rowHeights = Dictionary(uniqueKeysWithValues: rows.enumerated().compactMap { index, row in
                knownHeights[row.layoutID].map { (index, $0) }
            })
            switch mode {
            case .explicitNavigation:
                self.needsHeightRefresh = false
                self.heightRefreshNeedsRest = false
                self.pendingHeightRows.removeAll()
            case .appendWhileScrolling, .preserveViewport:
                // 行号换了，记下的待生效行号作废；needsHeightRefresh 保留，等滑动停下整体刷新。
                if self.needsHeightRefresh { self.heightRefreshNeedsRest = true }
                self.pendingHeightRows.removeAll()
            }
            self.updateNativeFooter(for: rows)
        }

        UIView.performWithoutAnimation {
            if canBatchUpdate {
                // UIKit 在执行 performBatchUpdates 闭包前可能先 layoutBelowIfNeeded，
                // 必须把数据源与行高/页脚边界切换放在闭包内部，确保预更新布局只读 oldRows。
                tableView.performBatchUpdates {
                    commitModel()
                    tableView.deleteRows(at: removals, with: .none)
                    tableView.insertRows(at: insertions, with: .none)
                }
            } else {
                commitModel()
                tableView.reloadData()
            }
            session?.retainScrollChapters(Set(rows.map(\.chapterIndex)))
            tableView.layoutIfNeeded()
            restoreAnchor(anchor)
        }
    }

    /// 滚动到指定章节页（位置恢复用，支持长图页内 progressInPage）。
    func scrollToRow(chapterIndex: Int, pageIndex: Int, progressInPage: Float = 0, animated: Bool) {
        guard let row = rows.firstIndex(where: {
            if case .page(let c, let p) = $0 { return c == chapterIndex && p.pageIndex == pageIndex }
            return false
        }) else { return }
        isRestoringPosition = true
        restorePositionGeneration += 1
        let generation = restorePositionGeneration
        tableView.layoutIfNeeded()
        let rect = tableView.rectForRow(at: IndexPath(row: row, section: 0))
        let targetY = Self.targetContentOffsetY(
            progressInPage: CGFloat(progressInPage),
            contentInsetTop: tableView.adjustedContentInset.top,
            cellMinY: rect.origin.y,
            cellHeight: rect.height
        )
        let minOffset = -tableView.adjustedContentInset.top
        let maxOffset = max(minOffset, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        let clampedY = min(max(minOffset, targetY), maxOffset)
        tableView.setContentOffset(CGPoint(x: 0, y: clampedY), animated: animated)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.restorePositionGeneration == generation else { return }
            self.isRestoringPosition = false
            self.reportVisiblePosition()
        }
    }

    /// 将 contentOffset 换算为当前页内的阅读进度（以视口顶部为基准）。
    static func progressInPage(
        contentOffsetY: CGFloat,
        contentInsetTop: CGFloat,
        cellMinY: CGFloat,
        cellHeight: CGFloat
    ) -> CGFloat {
        guard cellHeight > 0 else { return 0 }
        let viewportTopY = contentOffsetY + contentInsetTop
        let rawProgress = (viewportTopY - cellMinY) / cellHeight
        return min(max(rawProgress, 0), 1)
    }

    /// 将页内进度反算为 contentOffset.y（以视口顶部为基准）。
    static func targetContentOffsetY(
        progressInPage: CGFloat,
        contentInsetTop: CGFloat,
        cellMinY: CGFloat,
        cellHeight: CGFloat
    ) -> CGFloat {
        let clampedProgress = min(max(progressInPage, 0), 1)
        return cellMinY + clampedProgress * cellHeight - contentInsetTop
    }

    private func heightForRow(at index: Int) -> CGFloat {
        if let cached = rowHeights[index] { return cached }
        let height: CGFloat
        switch rows[index] {
        case .chapterStatus(let chapter, false, _) where chapter == failedNativeChapter && rows[index] == nativeBoundary:
            height = max(tableView.bounds.height, 1)
        case let row where row == nativeBoundary:
            height = 0
        case .chapterStatus, .bookEnd:
            height = 56
        case .page(let chapterIndex, let page):
            if let session {
                height = session.rowHeight(for: page, chapterIndex: chapterIndex, contentWidth: contentWidth,
                                           viewportHeight: tableView.bounds.height)
            } else {
                height = max(contentWidth * 1.4, 44)
            }
        }
        rowHeights[index] = height
        return height
    }

    /// 图片加载完成后合并行高刷新；不重建 cell，不清空图片。
    private func updateHeightIfNeeded(chapterIndex: Int, page: ComicPage, image: UIImage) {
        guard let session, let row = rows.firstIndex(where: {
            if case .page(let c, let p) = $0 { return c == chapterIndex && p.pageID == page.pageID }
            return false
        }) else { return }
        let native = session.sourceBundle(chapterIndex: chapterIndex)?.usesNativeXBS == true || page.resource.isNativeUnavailablePage
        let imageSize = native ? ComicImageDecoder.sourceSize(of: image) : image.size
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        let oldHeight = rowHeights[row] ?? heightForRow(at: row)
        session.noteMeasuredSize(imageSize, forPageID: page.pageID)
        let newHeight = session.rowHeight(for: page, chapterIndex: chapterIndex, contentWidth: contentWidth,
                                          viewportHeight: tableView.bounds.height)
        guard abs(newHeight - oldHeight) > (native ? 0 : 1) else { return }
        needsHeightRefresh = true
        pendingHeightRows.insert(row)
        // 尽快生效：往下翻时，前面预取的图片多半在可见区下方加载完，不必等这次滑动停下。
        guard !heightUpdateScheduled else { return }
        heightUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heightUpdateScheduled = false
            self.flushDeferredLayout()
        }
    }

    private func flushDeferredLayout() {
        // 换章节窗口要等滚动停下。
        if !isScrolling, let pending = deferredRows {
            deferredRows = nil
            applyRows(pending, mode: .preserveViewport)
        }
        if needsHeightRefresh, isScrolling {
            // 拖动或惯性滑动中不能设 contentOffset：设了惯性会立刻停下，手指拖着时画面会跳。
            // 阅读线（视口顶边）以上不能动。已量出新高度的行只要整行在阅读线以下，
            // 改高度只会推移阅读线下方的内容，可立即生效，页与页不必等滚动停止才拼合；
            // 阅读线上方或压着阅读线的行仍等滚动停止，按锚点整体刷新（下面的分支）。
            guard !heightRefreshNeedsRest else { return }
            let viewportTopY = tableView.contentOffset.y + tableView.adjustedContentInset.top
            let applicable = pendingHeightRows.filter { row in
                rows.indices.contains(row)
                    && tableView.rectForRow(at: IndexPath(row: row, section: 0)).minY >= viewportTopY + 0.5
            }
            guard !applicable.isEmpty else { return }
            for row in applicable { rowHeights[row] = nil }
            pendingHeightRows.subtract(IndexSet(applicable))
            if pendingHeightRows.isEmpty { needsHeightRefresh = false }
            UIView.performWithoutAnimation {
                tableView.beginUpdates()
                tableView.endUpdates()
            }
        } else if needsHeightRefresh {
            needsHeightRefresh = false
            let changedRows = pendingHeightRows
            let refreshAll = heightRefreshNeedsRest
            heightRefreshNeedsRest = false
            pendingHeightRows.removeAll()
            let anchor = viewportAnchor()
            let wasRestoring = isRestoringPosition
            isRestoringPosition = true
            UIView.performWithoutAnimation {
                if refreshAll { rowHeights.removeAll() }
                else { for row in changedRows { rowHeights[row] = nil } }
                tableView.beginUpdates()
                tableView.endUpdates()
                tableView.layoutIfNeeded()
                restoreAnchor(anchor)
            }
            isRestoringPosition = wasRestoring
        }
        reportVisiblePosition(force: true)
    }

    private func imageKey(chapterIndex: Int, page: ComicPage) -> NSString {
        let manifest = session?.manifest(chapterIndex: chapterIndex)
        let scope = session?.sourceBundle(chapterIndex: chapterIndex)?.authScope ?? ""
        let refreshGen = session?.refreshGeneration(for: chapterIndex) ?? 0
        return "\(page.pageID)|\(manifest?.revision ?? "")|\(scope)|\(refreshGen)|\(Int(imagePixelDimension))" as NSString
    }

    /// 底栏状态行背后是否偏暗：那一带正好是页面图片就按纸页，留白或章节边界则按漫画底色。
    /// 状态行没有底色，文字只能在亮字和暗字里挑对比度更高的那个。
    private func reportStatusBackdrop() {
        guard let session, statusProbeBottomInset > 0 else { return }
        let point = CGPoint(x: tableView.bounds.midX, y: tableView.bounds.height - statusProbeBottomInset)
        var pageDark: Bool?
        if point.y > 0,
           let path = tableView.indexPathForRow(at: point),
           rows.indices.contains(path.row),
           case .page = rows[path.row],
           let cell = tableView.cellForRow(at: path) as? ComicScrollImageCell {
            let rect = tableView.rectForRow(at: path)
            let fraction = (tableView.contentOffset.y + point.y - rect.minY) / max(rect.height, 1)
            pageDark = cell.pageIsDark(atVerticalFraction: fraction)
        }
        session.reportStatusBackdrop(
            isDark: pageDark ?? ComicImageTone.isDark(
                color: comicBackground.resolvedColor(systemIsDark: comicBackgroundSystemIsDark)
            )
        )
    }

    private func reportVisiblePosition(force: Bool = false) {
        guard !isRestoringPosition,
              let visible = tableView.indexPathsForVisibleRows, !visible.isEmpty else { return }
        // Select the image with the greatest visible extent. At the document end,
        // UIKit clamps jumps, leaving a small tail of the preceding image at the
        // top; that tail must not overwrite the chapter the user selected.
        let sorted = visible.map(\.row).sorted()
        let viewportTopY = tableView.contentOffset.y + tableView.adjustedContentInset.top
        let viewportBottomY = tableView.contentOffset.y + tableView.bounds.height - tableView.adjustedContentInset.bottom
        let completedRow = rows.indices.last.flatMap { row -> Int? in
            guard row > 0, case .bookEnd(let chapter) = rows[row],
                  case .page(let previousChapter, _) = rows[row - 1], chapter == previousChapter else { return nil }
            let markerCenter: CGFloat
            let markerViewportBottom: CGFloat
            if rows[row] == nativeBoundary {
                // The native end row has zero height. Its footer occupies the
                // bottom inset, outside the viewport used for page positions.
                markerCenter = tableView.contentSize.height + NativeComicChapterFooter.height / 2
                markerViewportBottom = viewportBottomY + NativeComicChapterFooter.height
            } else {
                guard sorted.last == row else { return nil }
                markerCenter = tableView.rectForRow(at: IndexPath(row: row, section: 0)).midY
                markerViewportBottom = viewportBottomY
            }
            // The centered label must come into view before the end row counts.
            return markerCenter <= markerViewportBottom && markerCenter > viewportTopY ? row - 1 : nil
        }
        let selectedRow = completedRow ?? sorted.filter { row in
            guard rows.indices.contains(row) else { return false }
            if case .page = rows[row] { return true }
            return false
        }.max { lhs, rhs in
            func visibleHeight(_ row: Int) -> CGFloat {
                let rect = tableView.rectForRow(at: IndexPath(row: row, section: 0))
                return max(0, min(rect.maxY, viewportBottomY) - max(rect.minY, viewportTopY))
            }
            return visibleHeight(lhs) < visibleHeight(rhs)
        }
        guard let row = selectedRow, case .page(let chapterIndex, let page) = rows[row] else { return }
        let cellRect = tableView.rectForRow(at: IndexPath(row: row, section: 0))
        let finished = completedRow != nil
        guard finished || cellRect.maxY > viewportTopY else { return }
        let key = "\(chapterIndex)#\(page.pageID)"
        let progress = finished ? 1 : Self.progressInPage(
            contentOffsetY: tableView.contentOffset.y,
            contentInsetTop: tableView.adjustedContentInset.top,
            cellMinY: cellRect.minY,
            cellHeight: cellRect.height
        )
        let progressChanged = abs(progress - lastReportedProgress) > 0.05
        let now = CACurrentMediaTime()
        guard force || key != lastReportedKey || (finished && lastReportedProgress < 1)
                || (progressChanged && now - lastReportTime >= 0.12) else { return }
        lastReportTime = now
        lastReportedKey = key
        lastReportedProgress = progress
        session?.reportVisiblePosition(chapterIndex: chapterIndex, pageIndex: page.pageIndex, progressInPage: Float(progress))
    }

    deinit {
        for entry in prefetchTasks.values { entry.task.cancel() }
        MemoryPressureCoordinator.shared.unregister(self)
    }
}

// MARK: - UITableViewDataSource / Delegate / Prefetch

extension ComicReaderScrollEngine: UITableViewDataSource {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch rows[indexPath.row] {
        case .chapterStatus(let chapter, false, _) where rows[indexPath.row] == nativeBoundary && chapter == failedNativeChapter:
            return tableView.dequeueReusableCell(withIdentifier: "ComicPendingNativeChapter", for: indexPath)
        case .chapterStatus, .bookEnd:
            let cell = tableView.dequeueReusableCell(withIdentifier: "ComicBoundaryCell", for: indexPath)
            cell.backgroundColor = .clear
            cell.selectionStyle = .none
            let row = rows[indexPath.row]
            cell.textLabel?.text = row.boundaryText
            cell.textLabel?.textAlignment = .center
            cell.textLabel?.textColor = .secondaryLabel
            cell.textLabel?.font = chapterHeaderStyle.font
            cell.textLabel?.adjustsFontSizeToFitWidth = true
            cell.textLabel?.minimumScaleFactor = 0.75
            cell.isAccessibilityElement = row != nativeBoundary
            cell.accessibilityLabel = row.boundaryText
            cell.accessibilityIdentifier = "comic.boundary.\(row.layoutID)"
            cell.accessibilityTraits = row.canRequestChapter ? [.button] : [.staticText]
            return cell
        case .page(let chapterIndex, let page):
            let cell = tableView.dequeueReusableCell(
                withIdentifier: ComicScrollImageCell.reuseID, for: indexPath
            ) as! ComicScrollImageCell
            configure(cell, chapterIndex: chapterIndex, page: page)
            return cell
        }
    }
}

extension ComicReaderScrollEngine: UITableViewDelegate {
    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard rows.indices.contains(indexPath.row), rows[indexPath.row].canRequestChapter else { return }
        delegate?.scrollEngine(self, didRequestChapter: rows[indexPath.row].chapterIndex)
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard let imageCell = cell as? ComicScrollImageCell else { return }
        imageCell.resumeLoading()
        if imageCell.hasDisplayedImage {
            confirmDisplayedImageIfVisible(for: imageCell, at: indexPath)
        }
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? ComicScrollImageCell)?.cancelLoading()
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        heightForRow(at: indexPath.row)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        if isChromeVisible {
            delegate?.scrollEngineDidBeginSwipe(self)
        }
        requestedNextChapter = nil
        requestedPreviousChapter = nil
        triggeredFooterThisDrag = false
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                  targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        guard fastScrollEnabled, abs(velocity.y) > 0.2 else { return }
        let start = scrollView.contentOffset.y
        let target = targetContentOffset.pointee.y
        let distance = target - start
        guard distance * velocity.y > 0 else { return }
        let minimum = -scrollView.adjustedContentInset.top
        let maximum = max(minimum, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        // 保留边缘回弹。只增强快速划动的系统落点，最多额外一屏；慢拖仍精确跟手。
        guard target >= minimum, target <= maximum else { return }
        let extra = min(abs(distance) * 0.75, scrollView.bounds.height)
        targetContentOffset.pointee.y = min(maximum, max(minimum, target + (distance > 0 ? extra : -extra)))
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if nativeBoundary != nil, !triggeredFooterThisDrag,
           scrollView.panGestureRecognizer.translation(in: scrollView).y < 0 {
            let short = scrollView.contentSize.height + scrollView.adjustedContentInset.top <= scrollView.bounds.height
            let bottom = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height
            if short ? scrollView.contentOffset.y >= -scrollView.adjustedContentInset.top : scrollView.contentOffset.y >= bottom {
                requestNativeFooter()
            }
        }
        if !decelerate { flushDeferredLayout() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        flushDeferredLayout()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Rebuilding/positioning the chapter window is not a user scroll. Reporting
        // the old visible row here can overwrite a directory/next-chapter target.
        guard !isRestoringPosition else { return }
        updateNativeRecovery()
        reportVisiblePosition()
        reportStatusBackdrop()
        guard !rows.isEmpty else { return }
        // 边缘仅补相邻章清单；滚动本身不产生 programmaticNavigationTarget。
        let distance = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - (scrollView.contentOffset.y + scrollView.bounds.height)
        if nativeBoundary != nil, scrollView.isDragging, !triggeredFooterThisDrag,
           scrollView.contentSize.height + scrollView.adjustedContentInset.top > scrollView.bounds.height,
           distance <= 0, scrollView.panGestureRecognizer.translation(in: scrollView).y < 0 {
            triggeredFooterThisDrag = true
            requestNativeFooter()
        } else if nativeBoundary == nil, distance < 240, let last = rows.last,
           case .chapterStatus(let chapter, false, .notRequested) = last,
           requestedNextChapter != chapter {
            requestedNextChapter = chapter
            delegate?.scrollEngine(self, didRequestChapter: chapter)
        } else if distance >= 240 {
            requestedNextChapter = nil
        }
        let nearStart = scrollView.contentOffset.y + scrollView.adjustedContentInset.top < 240
        if nearStart, let first = rows.first,
           case .chapterStatus(let chapter, true, .notRequested) = first,
           requestedPreviousChapter != chapter {
            requestedPreviousChapter = chapter
            delegate?.scrollEngine(self, didRequestChapter: chapter)
        } else if !nearStart {
            requestedPreviousChapter = nil
        }
    }
}

extension ComicReaderScrollEngine: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard nativeBoundary != nil, let view = touch.view else { return true }
        return view !== nativeFooter && !view.isDescendant(of: nativeFooter)
    }
}

extension ComicReaderScrollEngine: UITableViewDataSourcePrefetching {
    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        guard prefetchingEnabled, let session else { return }
        let maxDimension = imagePixelDimension
        for indexPath in indexPaths {
            guard rows.indices.contains(indexPath.row),
                  case .page(let chapterIndex, let page) = rows[indexPath.row] else { continue }
            let key = imageKey(chapterIndex: chapterIndex, page: page)
            if prefetchTasks[indexPath]?.key == key as String { continue }
            prefetchTasks.removeValue(forKey: indexPath)?.task.cancel()
            guard displayedImages.object(forKey: key) == nil else { continue }
            let generation = UUID()
            let task = Task { [weak self, weak session] in
                defer {
                    if self?.prefetchTasks[indexPath]?.generation == generation {
                        self?.prefetchTasks.removeValue(forKey: indexPath)
                    }
                }
                guard let session else { return }
                guard let (image, _) = try? await session.loadImage(
                    chapterIndex: chapterIndex, page: page,
                    maxPixelDimension: maxDimension, priority: .utility
                ), !Task.isCancelled, let self,
                   self.prefetchTasks[indexPath]?.generation == generation,
                   self.isCurrentImage(key, chapterIndex: chapterIndex, page: page, session: session) else { return }
                self.displayedImages.setObject(image, forKey: key, cost: ComicImageDecoder.memoryCost(of: image))
                self.updateHeightIfNeeded(chapterIndex: chapterIndex, page: page, image: image)
            }
            prefetchTasks[indexPath] = (key as String, generation, task)
        }
    }

    func tableView(_ tableView: UITableView, cancelPrefetchingForRowsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            // Cancel only this caller. ComicImagePipeline keeps a shared download
            // alive while another caller (such as a visible cell) still needs it.
            prefetchTasks.removeValue(forKey: indexPath)?.task.cancel()
        }
    }
}

private extension ComicReaderScrollEngine {
    func applyComicBackground() {
        comicBackground.apply(to: view, systemIsDark: comicBackgroundSystemIsDark)
        comicBackground.apply(to: tableView, systemIsDark: comicBackgroundSystemIsDark)
        nativeFooter.setTextColor(comicBackground.secondaryTextColor(systemIsDark: comicBackgroundSystemIsDark))
        reportStatusBackdrop()
    }

    func isCurrentImage(_ key: NSString, chapterIndex: Int, page: ComicPage, session: ComicReaderViewModel) -> Bool {
        self.session === session && key == imageKey(chapterIndex: chapterIndex, page: page)
            && rows.contains(.page(chapterIndex: chapterIndex, page: page))
    }

    func confirmDisplayedImageIfVisible(for cell: ComicScrollImageCell, at indexPath: IndexPath?) {
        guard let session,
              let boundID = cell.boundPageID,
              cell.hasDisplayedImage,
              indexPath != nil || tableView.visibleCells.contains(cell),
              let resolvedIndexPath = indexPath ?? tableView.indexPath(for: cell),
              rows.indices.contains(resolvedIndexPath.row),
              case .page(let chapterIndex, let page) = rows[resolvedIndexPath.row],
              page.pageID == boundID else { return }
        session.confirmDisplayedImage(chapterIndex: chapterIndex, pageIndex: page.pageIndex)
    }

    /// 普通图已上屏；增强图就绪后只替换仍在窗口内、页身份未变的 cell。
    /// 原生 XBS 行有自己的栅格显示规则，不参与增强。
    private func enhanceInPlace(_ cell: ComicScrollImageCell, chapterIndex: Int, page: ComicPage) {
        guard let session, let tier = session.upscalingMode.tier,
              let model = session.upscalingModel,
              ComicUpscaleCoordinator.shared.isAvailable,
              cell.window != nil,
              let image = cell.displayedImage,
              session.sourceBundle(chapterIndex: chapterIndex)?.usesNativeXBS != true,
              ComicUpscalePolicy.shouldEnhance(source: ComicImageDecoder.sourceSize(of: image),
                                               demand: imagePixelDimension,
                                               isNativeUnavailable: page.resource.isNativeUnavailablePage,
                                               tier: tier)
        else { return }
        let pageID = page.pageID
        if let cached = ComicUpscaleCoordinator.shared.cachedImage(forPageID: pageID, image: image,
                                                                   tier: tier, spec: model) {
            cell.show(image: cached, pageID: pageID, enhanced: true)
            return
        }
        ComicUpscaleCoordinator.shared.enhance(image: image, pageID: pageID, tier: tier,
                                               spec: model) { [weak self, weak cell] enhanced in
            guard let cell, cell.window != nil,
                  // 中途关掉超分、换档或换模型：晚到的上一轮结果不再上屏。
                  self?.session?.upscalingMode.tier == tier,
                  self?.session?.upscalingModel == model else { return }
            cell.show(image: enhanced, pageID: pageID, enhanced: true)
        }
    }

    func configure(_ cell: ComicScrollImageCell, chapterIndex: Int, page: ComicPage, retry: Bool = false) {
        imageCells.add(cell)
        cell.onImageDisplayed = { [weak self] displayedCell in
            self?.confirmDisplayedImageIfVisible(for: displayedCell, at: nil)
            // 新页出图会改变状态行背后的明暗，原地刷新一次（不动行、不重排）。
            self?.reportStatusBackdrop()
            self?.enhanceInPlace(displayedCell, chapterIndex: chapterIndex, page: page)
        }
        let total = session?.pageCount(chapterIndex: chapterIndex) ?? 0
        let pageText = total > 0 ? "\(page.pageIndex + 1) / \(total)" : "\(page.pageIndex + 1)"
        let key = imageKey(chapterIndex: chapterIndex, page: page)
        let maxDimension = imagePixelDimension
        cell.configure(
            page: page, pageText: pageText, showsDivider: showsDividers,
            nativeSource: session?.sourceBundle(chapterIndex: chapterIndex)?.usesNativeXBS == true,
            initialImage: retry ? nil : displayedImages.object(forKey: key),
            imageIdentity: key as String,
            onRetry: { [weak self, weak cell] in
                guard let self, let cell, cell.boundPageID == page.pageID else { return }
                self.configure(cell, chapterIndex: chapterIndex, page: page, retry: true)
            },
            load: { [weak self] completion in
                guard let self, let session = self.session else { return nil }
                return Task { [weak self] in
                    do {
                        let result = try await (retry
                            ? session.retryPage(chapterIndex: chapterIndex, page: page, maxPixelDimension: maxDimension)
                            : session.loadImage(chapterIndex: chapterIndex, page: page, maxPixelDimension: maxDimension, priority: .userInitiated))
                        try Task.checkCancellation()
                        guard let self, self.isCurrentImage(key, chapterIndex: chapterIndex, page: page, session: session) else { return }
                        self.displayedImages.setObject(result.image, forKey: key, cost: ComicImageDecoder.memoryCost(of: result.image))
                        completion(result.image, result.pageID, nil)
                        self.updateHeightIfNeeded(chapterIndex: chapterIndex, page: page, image: result.image)
                    } catch {
                        guard !Task.isCancelled, !(error is CancellationError), let self,
                              self.isCurrentImage(key, chapterIndex: chapterIndex, page: page, session: session) else { return }
                        session.reportImageLoadFailure(chapterIndex: chapterIndex, page: page, error: error)
                        completion(nil, page.pageID, (error as? ComicImageError)?.shortDescription ?? error.localizedDescription)
                    }
                }
            }
        )
    }
}

extension ComicReaderScrollEngine: MemoryPressureReleasable {
    public func releaseCachesUnderPressure() {
        displayedImages.removeAllObjects()
    }
}
