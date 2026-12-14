//
//  MTSKReaderEngineHostViewController.swift
//  mtsk
//
//  Ported from 香色闺阁 (TextReadVC1 / ReadVCBase2).
//  Master host view controller dynamically managing PageContainer vs ScrollContainer.
//

import CoreGraphics
import CoreText
import UIKit

public protocol MTSKReaderEngineHostDelegate: AnyObject {
    func readerHost(
        _ host: MTSKReaderEngineHostViewController,
        didChangePage pageIndex: Int,
        inChapter chapterIndex: Int,
        chapterID: String,
        chapterURL: String,
        chapterTitle: String,
        sourceID: String,
        totalPages: Int,
        pageText: String
    )
    func readerHost(_ host: MTSKReaderEngineHostViewController, didChangePage pageIndex: Int, inChapter chapterIndex: Int, totalPages: Int, pageText: String)
    func readerHost(_ host: MTSKReaderEngineHostViewController, didCompletePaginationWithTotalPages totalPages: Int)
    func readerHostRequestPreviousChapter(_ host: MTSKReaderEngineHostViewController)
    func readerHostRequestNextChapter(_ host: MTSKReaderEngineHostViewController)
    func readerHostDidBeginUserNavigation(_ host: MTSKReaderEngineHostViewController)
    func readerHostDidTapCenter(_ host: MTSKReaderEngineHostViewController)
    func readerHost(_ host: MTSKReaderEngineHostViewController, didSelectText text: String)
    func readerHost(_ host: MTSKReaderEngineHostViewController, configureRole selection: ReaderRoleSelection)
    func readerHost(_ host: MTSKReaderEngineHostViewController, didPerformSelectionAction context: ReaderSelectionActionContext)
    func readerHostDidRequestSwipeUpExit(_ host: MTSKReaderEngineHostViewController)
    func readerHost(
        _ host: MTSKReaderEngineHostViewController,
        didTriggerSwipeGesture direction: ReaderSwipeDirection,
        action: ReaderSwipeGestureAction
    )
}

public extension MTSKReaderEngineHostDelegate {
    func readerHost(_ host: MTSKReaderEngineHostViewController, configureRole selection: ReaderRoleSelection) {}
    func readerHost(_ host: MTSKReaderEngineHostViewController, didPerformSelectionAction context: ReaderSelectionActionContext) {}
    func readerHost(
        _ host: MTSKReaderEngineHostViewController,
        didChangePage pageIndex: Int,
        inChapter chapterIndex: Int,
        chapterID: String,
        chapterURL: String,
        chapterTitle: String,
        sourceID: String,
        totalPages: Int,
        pageText: String
    ) {
        readerHost(host, didChangePage: pageIndex, inChapter: chapterIndex, totalPages: totalPages, pageText: pageText)
    }

    func readerHost(_ host: MTSKReaderEngineHostViewController, didChangePage pageIndex: Int, inChapter chapterIndex: Int, totalPages: Int, pageText: String) {}
    func readerHostDidBeginUserNavigation(_ host: MTSKReaderEngineHostViewController) {}
    func readerHostDidRequestSwipeUpExit(_ host: MTSKReaderEngineHostViewController) {}
    func readerHost(
        _ host: MTSKReaderEngineHostViewController,
        didTriggerSwipeGesture direction: ReaderSwipeDirection,
        action: ReaderSwipeGestureAction
    ) {}
}

public final class MTSKReaderEngineHostViewController: UIViewController, MTSKReadPageContainerDelegate, MTSKReadScrollContainerDelegate {
    public weak var delegate: MTSKReaderEngineHostDelegate?

    public var turnPageType: Int = 0 {
        didSet {
            if oldValue != turnPageType {
                repaginationAnchorTextOffset = nil
                rebuildContainers()
            }
        }
    }

    public var themeBackgroundColor: UIColor = .systemBackground {
        didSet {
            guard oldValue != themeBackgroundColor else { return }
            cachedBackgroundSize = .zero
            updateBackgroundSurface()
        }
    }

    var backgroundTheme: ReaderThemeOption? {
        didSet {
            guard oldValue != backgroundTheme else { return }
            cachedBackgroundSize = .zero
            updateBackgroundSurface()
            let secondary = backgroundTheme.map { UIColor($0.subTextColor) }
            pageContainer?.themeSubTextColor = secondary
            scrollContainer?.themeSubTextColor = secondary
        }
    }
    private var cachedBackgroundSize: CGSize = .zero
    private var cachedBackgroundColor: UIColor?

    private func backgroundSurfaceColor() -> UIColor {
        guard let theme = backgroundTheme,
              let image = ReaderAppearanceLibrary.shared.image(for: theme),
              view.bounds.width > 0, view.bounds.height > 0 else { return themeBackgroundColor }
        if cachedBackgroundSize == view.bounds.size, let color = cachedBackgroundColor { return color }
        let size = view.bounds.size
        let style = theme.backgroundStyle ?? (theme.shouldTileImage ? .tile : .fill)
        let format = UIGraphicsImageRendererFormat()
        format.scale = view.window?.screen.scale ?? traitCollection.displayScale
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
            themeBackgroundColor.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            switch style {
            case .tile:
                UIColor(patternImage: image).setFill()
                context.fill(CGRect(origin: .zero, size: size))
            case .stretch:
                image.draw(in: CGRect(origin: .zero, size: size))
            case .fill:
                let scale = max(size.width / image.size.width, size.height / image.size.height)
                let width = image.size.width * scale, height = image.size.height * scale
                image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
            }
        }
        let color = UIColor(patternImage: rendered)
        cachedBackgroundSize = size
        cachedBackgroundColor = color
        return color
    }

    private func updateBackgroundSurface() {
        let color = backgroundSurfaceColor()
        if view.backgroundColor != color { view.backgroundColor = color }
        if pageContainer?.themeBackgroundColor != color { pageContainer?.themeBackgroundColor = color }
        // 连续滚动：背景图以 patternImage 画在宿主 view（不随内容滚动）上，滚动容器自身保持透明。
        // 否则 tableView 的 pattern 会跟着 contentOffset 一起滚，且每个 cell 各自从原点重铺，出现接缝。
        if scrollContainer?.themeBackgroundColor != .clear { scrollContainer?.themeBackgroundColor = .clear }
        scrollContainer?.selectionMagnifierBackgroundColor = themeBackgroundColor
    }

    // MARK: - 划线与笔记装饰缓存

    private struct AnnotationCacheKey: Hashable {
        let chapterID: String
        let chapterURL: String
        let chapterIndex: Int
        let sourceID: String
    }

    public var bookAnnotations: [BookAnnotationEntry] = [] {
        didSet {
            guard oldValue != bookAnnotations else { return }
            resolvedChapterAnnotationsCache.removeAll()
            pageContainer?.refreshAnnotations()
            scrollContainer?.refreshAnnotations()
        }
    }

    private var resolvedChapterAnnotationsCache: [AnnotationCacheKey: [ReaderTextAnnotationItem]] = [:]

    func chapterText(for selection: ReaderRoleSelection) -> String? {
        chapterText(forChapterID: selection.chapterID, sourceID: selection.sourceID, chapterIndex: selection.chapterIndex)
    }

    private func chapterText(forChapterID chapterID: String, sourceID: String, chapterIndex: Int) -> String? {
        if currentChapterID == chapterID, currentSourceID == sourceID {
            return currentText
        }
        if let candidate = adjacentCandidates.first(where: {
            ($0.nativeChapterID ?? $0.chapter.id) == chapterID && $0.sourceID == sourceID
        }) {
            return candidate.nativeDisplayText ?? candidate.displayContent
        }
        if currentChapterIndex == chapterIndex {
            return currentText
        }
        return nil
    }

    private func resolvedChapterAnnotations(
        chapterID: String,
        chapterURL: String,
        chapterIndex: Int,
        sourceID: String
    ) -> [ReaderTextAnnotationItem] {
        guard !bookAnnotations.isEmpty else { return [] }
        let key = AnnotationCacheKey(chapterID: chapterID, chapterURL: chapterURL, chapterIndex: chapterIndex, sourceID: sourceID)
        if let cached = resolvedChapterAnnotationsCache[key] {
            return cached
        }
        guard let text = chapterText(forChapterID: chapterID, sourceID: sourceID, chapterIndex: chapterIndex) else {
            return []
        }
        let resolved = BookAnnotationAnchorResolver.resolvedChapterItems(
            from: bookAnnotations,
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterIndex: chapterIndex,
            sourceID: sourceID,
            chapterText: text
        )
        if resolvedChapterAnnotationsCache.count > 24 {
            resolvedChapterAnnotationsCache.removeAll()
        }
        resolvedChapterAnnotationsCache[key] = resolved
        return resolved
    }

    private func slicedAnnotations(
        chapterID: String,
        chapterURL: String,
        chapterIndex: Int,
        sourceID: String,
        in sliceRange: NSRange
    ) -> [ReaderTextAnnotationItem] {
        guard sliceRange.length > 0 else { return [] }
        let items = resolvedChapterAnnotations(
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterIndex: chapterIndex,
            sourceID: sourceID
        )
        guard !items.isEmpty else { return [] }
        return items.compactMap { item in
            let overlap = NSIntersectionRange(item.range, sliceRange)
            guard overlap.length > 0 else { return nil }
            let localRange = NSRange(location: overlap.location - sliceRange.location, length: overlap.length)
            return ReaderTextAnnotationItem(
                id: item.id,
                chapterID: item.chapterID,
                chapterIndex: item.chapterIndex,
                range: localRange,
                style: item.style,
                color: item.color,
                hasNote: item.hasNote
            )
        }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // SwiftUI proposes a new viewport independently of UIKit's rotation.
        // Keep the child controller's viewport in sync before it draws pages.
        for child in children where child.view.frame != view.bounds {
            child.view.frame = view.bounds
            child.view.setNeedsLayout()
        }
        updateBackgroundSurface()
        let layout = viewportLayout(for: view.bounds.size)
        let layoutChanged = lastViewportLayout.map { !layout.isApproximatelyEqual(to: $0) } ?? true
        if !isTransitioningViewport, canPaginateViewport, !currentText.isEmpty {
            if layoutChanged || paginationWasDeferred || hasUnpaginatedContent {
                let anchor = hasUnpaginatedContent ? pendingInitialTextOffset
                    : (pendingInitialTextOffset ?? currentVisibleSourceUTF16Range?.location)
                repaginateAndReload(for: view.bounds.size, anchorTextOffset: anchor)
            } else if adjacentPaginationWasDeferred {
                sliceAdjacentChapters(for: view.bounds.size)
            }
        }
    }

    public override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
    }

    /// Injectable geometry for standalone hosts. Attached full-bleed SwiftUI
    /// hosts resolve their physical insets from their own window instead.
    var viewportInsets: UIEdgeInsets? { didSet { if oldValue != viewportInsets { view.setNeedsLayout() } } }
    // SwiftUI creation can propose a screen-sized view before attaching it or
    // measuring safe areas. Cache content then; publish pages only when ready.
    var isViewportReady = true {
        didSet { if oldValue != isViewportReady { view.setNeedsLayout() } }
    }
    var requiresAttachedWindow = false
    private var hasCompletedInitialAppearance = false
    private var paginationWasDeferred = false
    private var hasUnpaginatedContent = false
    private var canPaginateViewport: Bool {
        isViewportReady && (!requiresAttachedWindow || (view.window != nil && hasCompletedInitialAppearance))
            && view.window?.windowScene?.activationState != .foregroundInactive
            && view.window?.windowScene?.activationState != .background
    }
    public var alignment: NSTextAlignment = .left
    private var lastViewportLayout: ReaderViewportLayout?
    private var isTransitioningViewport = false
    private(set) var layoutRevision: UInt64 = 0
    #if DEBUG
    private(set) var debugViewportHistory: [CGRect] = []
    #endif

    private var resolvedViewportInsets: UIEdgeInsets {
        if requiresAttachedWindow, view.window != nil {
            return ReaderViewportLayout.windowSafeAreaInsets(in: view)
        }
        return viewportInsets ?? ReaderViewportLayout.safeAreaInsets(in: view)
    }

    func viewportLayout(for size: CGSize) -> ReaderViewportLayout {
        ReaderViewportLayout(bounds: CGRect(origin: .zero, size: size),
            safeAreaInsets: resolvedViewportInsets,
            horizontalPadding: horizontalPadding, topMargin: topMargin, bottomMargin: bottomMargin,
            widgetInsets: widgetInsets, visibility: pageInfoVisibility,
            allowsDoubleColumn: isDoubleColumnOnPad, fontSize: fontSize, isScroll: turnPageType == 3)
    }

    public override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        autoReadNavigation?.session.pause()
        let anchor = currentVisibleSourceUTF16Range?.location
        isTransitioningViewport = true
        // Replacing UIPageViewController's pages inside the system rotation
        // animation can leave the new page with the old transform/frame.
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.isTransitioningViewport = false
            self.repaginateAndReload(for: self.view.bounds.size, anchorTextOffset: anchor)
            self.view.setNeedsLayout()
        }
    }

    public var themeTextColor: UIColor = .label {
        didSet {
            guard oldValue != themeTextColor else { return }
            pageContainer?.themeTextColor = themeTextColor
            scrollContainer?.themeTextColor = themeTextColor
        }
    }

    public var speakingColor: UIColor = UIColor.systemOrange.withAlphaComponent(0.18) {
        didSet {
            guard oldValue != speakingColor else { return }
            pageContainer?.speakingColor = speakingColor
            scrollContainer?.speakingColor = speakingColor
        }
    }

    var defersAdjacentPagination = false
    private var adjacentPaginationWasDeferred = false
    /// Preserves the original reading text offset across consecutive typography/theme
    /// toggles (e.g. day/night switches with different paragraphSpacing) so repeated
    /// repaginations do not monotonically drift backwards to earlier page boundaries.
    private var repaginationAnchorTextOffset: Int?

    public var fontSize: CGFloat = 20
    public var lineSpacing: CGFloat = 10
    public var paragraphSpacing: CGFloat = 14
    public var wordSpacing: CGFloat = 0
    public var fontName: String = ""
    public var fontWeight: Double = 0
    public var titleStyle: MTSKChapterTitleStyle = .standard
    public var headIndentCharacters: CGFloat = 2
    public var typesetStyle: ReaderTypesetStyle = .classic
    var dialogueHighlight = ReaderDialogueHighlightSettings()
    public var pageTurnAnimationEnabled: Bool = true {
        didSet {
            guard oldValue != pageTurnAnimationEnabled else { return }
            pageContainer?.pageTurnAnimationEnabled = pageTurnAnimationEnabled
        }
    }
    public var isDoubleColumnOnPad: Bool = false { didSet { if oldValue != isDoubleColumnOnPad { view.setNeedsLayout() } } }
    public var topMargin: CGFloat = 40
    public var bottomMargin: CGFloat = 40
    public var horizontalPadding: CGFloat = 20
    public var verticalPadding: CGFloat = 20

    public var isChromeVisible: Bool = false {
        didSet {
            guard oldValue != isChromeVisible else { return }
            pageContainer?.isChromeVisible = isChromeVisible
            scrollContainer?.isChromeVisible = isChromeVisible
        }
    }

    /// 页内信息可见性。阅读内核的标题/页脚完全按这份配置渲染，不再无条件显示。
    public var pageInfoVisibility = ReaderPageInfoVisibility() {
        didSet {
            guard oldValue != pageInfoVisibility else { return }
            if oldValue != pageInfoVisibility { view.setNeedsLayout() }
            pageContainer?.pageInfoVisibility = pageInfoVisibility
            scrollContainer?.pageInfoVisibility = pageInfoVisibility
        }
    }

    /// 页内挂件位置契约（相对页面边缘的绝对距离）。
    public var widgetInsets = ReaderPageWidgetInsets() {
        didSet {
            guard oldValue != widgetInsets else { return }
            if oldValue != widgetInsets { view.setNeedsLayout() }
            pageContainer?.widgetInsets = widgetInsets
        }
    }

    /// 时钟与电量。SwiftUI 表层是唯一来源，阅读内核不再自起 timer 读 UIDevice。
    public var pageInfoSnapshot = ReaderPageInfoSnapshot(clockText: "", batteryLevel: nil) {
        didSet {
            guard oldValue != pageInfoSnapshot else { return }
            pageContainer?.pageInfoSnapshot = pageInfoSnapshot }
    }

    /// 全书章节数。**纯显示元数据**：只决定页脚百分比的分母，不参与正文排版。
    ///
    /// 目录变化（例如拉全目录、10 章变 12 章）时只把它分发到页脚并刷新，
    /// 不重新分页、不重建滚动内容——否则连续滚动模式会被 `setChapters()` 的
    /// `scrollToRow(.top)` 拽回章节开头，相邻章节的排版缓存也会带着旧分母复活。
    public var totalChapterCount: Int = 1 {
        didSet {
            guard oldValue != totalChapterCount else { return }
            pageContainer?.totalChapterCount = totalChapterCount
        }
    }

    // 当前章节数据
    var onInlineAction: ((String, String, String, String) -> Void)?
    private(set) var currentMediaHTML = ""
    private(set) var currentContentTitle = ""
    public private(set) var currentText: String = ""
    public private(set) var currentContentRevision: String = ""
    public private(set) var currentChapterTitle: String = ""
    public private(set) var currentChapterIndex: Int = 0
    public private(set) var currentChapterID: String = ""
    public private(set) var currentChapterURL: String = ""
    public private(set) var currentSourceID: String = ""
    public private(set) var currentPageIndex: Int = 0
    public private(set) var totalPagesCount: Int = 1

    // 书签使用落版后的正文范围。双栏的左右两栏对应一个翻页位置。
    var bookmarkPageRanges: [ReaderPageRange] {
        if let scrollContainer {
            guard let chapter = scrollContainer.chapters.first(where: { $0.chapterIndex == currentChapterIndex }) else { return [] }
            return chapter.slices.map { ReaderPageRange(location: $0.sourceUTF16Range.location, length: $0.sourceUTF16Range.length) }
        }
        return (pageContainer?.currentChapterPageModels ?? []).map { model in
            let left = model.sourceUTF16Range
            let range = model.secondarySourceUTF16Range.map { NSUnionRange(left, $0) } ?? left
            return ReaderPageRange(location: range.location, length: range.length)
        }
    }

    public var currentVisibleSourceUTF16Range: NSRange? {
        if let offset = scrollContainer?.visibleTextOffset { return NSRange(location: offset, length: 0) }
        return pageContainer?.currentVisiblePageVC?.pageModel?.sourceUTF16Range
    }

    // 相邻章节候选数据与切片缓存
    var adjacentCandidates: [ReaderAdjacentChapterPageCandidate] = []
    private var adjacentChapterPageModels: [Int: [MTSKPageViewModel]] = [:]
    private var adjacentChapterSlices: [Int: MTSKReadScrollContainer.ChapterSlice] = [:]
    private var adjacentChapterRevisions: [Int: String] = [:]
    /// 手势翻进相邻章时刚读完的那一章。它这时还不在候选里（候选是围绕旧章给的），
    /// 重排相邻章时要保住它，否则在 store 推送新候选之前往回翻不能卷页。
    private var retainedLeftChapterIndex: Int?
    private struct PageLayoutKey: Equatable {
        let size: CGSize
        let doubleColumn: Bool
        let fontName: String
        let fontSize: CGFloat
        let fontWeight: Double
        let wordSpacing: CGFloat
        let lineSpacing: CGFloat
        let paragraphSpacing: CGFloat
        let headIndent: CGFloat
        let textColor: UIColor
        let turnPageType: Int
        let alignment: NSTextAlignment
        let typesetStyle: ReaderTypesetStyle
        let dialogueHighlight: ReaderDialogueHighlightSettings
    }
    private var adjacentLayoutKey: PageLayoutKey?

    private func pageLayoutKey(for size: CGSize) -> PageLayoutKey {
        let layout = viewportLayout(for: size)
        return PageLayoutKey(size: layout.columnSize,
                             doubleColumn: layout.isDoubleColumn, fontName: fontName, fontSize: fontSize,
                             fontWeight: fontWeight, wordSpacing: wordSpacing,
                             lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing, headIndent: headIndentCharacters,
                             textColor: themeTextColor, turnPageType: turnPageType, alignment: alignment,
                             typesetStyle: typesetStyle, dialogueHighlight: dialogueHighlight)
    }

    var isUserScrolling: Bool {
        scrollContainer?.isActivelyScrolling ?? false
    }

    private var pendingAdjacentCandidates: [ReaderAdjacentChapterPageCandidate]?

    var shouldDeferAdjacentPagination: Bool {
        guard turnPageType == 3, isUserScrolling else { return false }
        // 只有当滚动容器中已存在下一章切片时，才推迟更远章节的排版；
        // 如果当前章后面还没有下一章，则不推迟，确保滑动不会遇到空白断流。
        guard let chapters = scrollContainer?.chapters else { return false }
        return chapters.contains(where: { $0.chapterIndex > currentChapterIndex })
    }

    func hasChapter(_ chapterIndex: Int) -> Bool {
        if currentChapterIndex == chapterIndex { return true }
        if turnPageType == 3 {
            return adjacentChapterSlices[chapterIndex] != nil ||
                (scrollContainer?.chapters.contains(where: { $0.chapterIndex == chapterIndex }) ?? false)
        }
        return adjacentChapterPageModels[chapterIndex] != nil
    }

    /// 相邻章节已排版页面的模型（跨章回归断言正文与分页范围用）。
    func adjacentPages(chapterIndex: Int) -> [MTSKPageViewModel] {
        adjacentChapterPageModels[chapterIndex] ?? []
    }

    // 容器实例
    private var pageContainer: MTSKReadPageContainer?
    private var scrollContainer: MTSKReadScrollContainer?
    var autoReadNavigation: ReaderAutoReadNavigation?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = backgroundSurfaceColor()
        rebuildContainers()
        setupSwipeUpExitGesture()
        setupCustomSwipeGesture()
        NotificationCenter.default.addObserver(self, selector: #selector(viewportSceneDidActivate(_:)),
            name: UIScene.didActivateNotification, object: nil)
    }

    @objc private func viewportSceneDidActivate(_ notification: Notification) {
        guard let scene = notification.object as? UIScene,
              viewIfLoaded?.window?.windowScene === scene else { return }
        view.setNeedsLayout()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Attachment can precede the navigation transition's final frame and
        // safe area. Publish the first page only after that initial appearance.
        hasCompletedInitialAppearance = true
        view.setNeedsLayout()
        // 与正文翻页手势一致：系统左缘返回优先（navigationController 此时才可达）。
        // customSwipeGesture 的优先级由 UIGestureRecognizerDelegate.shouldRequireFailureOf 动态决定，
        // 避免用户把「右拉」改成其他功能后仍被系统右滑返回抢占。
        if let popGesture = navigationController?.interactivePopGestureRecognizer {
            swipeUpExitGesture?.require(toFail: popGesture)
        }
    }

    // MARK: - 底部上滑退出

    /// SwiftUI 闸门（工具栏收起、无面板、左右平移/仿真模式等）。关闭时进行中的手势被取消。
    public var allowsSwipeUpExit = false {
        didSet {
            guard oldValue != allowsSwipeUpExit else { return }
            swipeUpExitGesture?.isEnabled = allowsSwipeUpExit
            swipeUpExitTouchInBand = false
        }
    }
    private var swipeUpExitGesture: UIPanGestureRecognizer?
    /// 当前这次触摸是否起于底部带。每次按下都由 shouldReceive 重新写入。
    private var swipeUpExitTouchInBand = false

    private func setupSwipeUpExitGesture() {
        // 挂在宿主 view 上：翻页/滚动容器重建时不受影响。不延后系统手势，
        // 系统认领回主屏幕时本手势收到 cancelled，不会退出。
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSwipeUpExit(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.isEnabled = allowsSwipeUpExit
        view.addGestureRecognizer(pan)
        swipeUpExitGesture = pan
    }

    public var allowsCustomSwipeGestures = false {
        didSet {
            guard oldValue != allowsCustomSwipeGestures else { return }
            customSwipeGesture?.isEnabled = allowsCustomSwipeGestures
        }
    }
    /// 当前阅读器支持执行的四向自定义动作集合（本地书籍可排除换源/书签等在线专属动作）。
    public var supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = Set(ReaderSwipeGestureAction.allCases)
    private var customSwipeGesture: UIPanGestureRecognizer?

    private func activeCustomSwipeConfiguration() -> ReaderSwipeGestureConfiguration {
        ReaderSwipeGestureConfiguration.current().filtering(supportedActions: supportedCustomSwipeActions)
    }

    private func setupCustomSwipeGesture() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleCustomSwipe(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        pan.isEnabled = allowsCustomSwipeGestures
        view.addGestureRecognizer(pan)
        customSwipeGesture = pan
    }

    @objc private func handleCustomSwipe(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended, allowsCustomSwipeGestures else { return }
        let config = activeCustomSwipeConfiguration()
        guard let (direction, action) = ReaderSwipeGesturePolicy.resolvedAction(
            translation: gesture.translation(in: view),
            velocity: gesture.velocity(in: view),
            configuration: config
        ) else { return }
        delegate?.readerHost(self, didTriggerSwipeGesture: direction, action: action)
    }

    @objc private func handleSwipeUpExit(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended, allowsSwipeUpExit,
              ReaderSwipeUpExitPolicy.shouldExit(
                translation: gesture.translation(in: view),
                velocity: gesture.velocity(in: view)
              ) else { return }
        delegate?.readerHostDidRequestSwipeUpExit(self)
    }

    /// 选词/拖光标期间，竖向拖动属于选区。
    private var hasActiveTextSelection: Bool {
        pageContainer?.currentVisiblePageVC?.hasTextSelection == true
            || scrollContainer?.hasTextSelection == true
    }

    public func gotoPage(at index: Int, animated: Bool = false) {
        repaginationAnchorTextOffset = nil
        self.currentPageIndex = index
        pageContainer?.gotoPage(at: index, animated: animated)
        scrollContainer?.scrollToPage(index, animated: animated)
    }

    private var latestSpeechPosition: (chapterIndex: Int, range: NSRange?, autoFollow: Bool)?

    public func updateSpeechPosition(chapterIndex: Int, range: NSRange?, autoFollow: Bool) {
        if autoFollow, let range, range.length > 0 {
            repaginationAnchorTextOffset = nil
        }
        latestSpeechPosition = (chapterIndex, range, autoFollow)
        applySpeechPosition(chapterIndex: chapterIndex, range: range, autoFollow: autoFollow)
    }

    private func refreshSpeechPositionAfterPagination() {
        // The new native page must be installed before applying its highlight.
        // Use the latest callback, not a snapshot from before repagination.
        DispatchQueue.main.async { [weak self] in
            guard let self, let position = self.latestSpeechPosition else { return }
            self.applySpeechPosition(chapterIndex: position.chapterIndex, range: position.range, autoFollow: position.autoFollow)
        }
    }

    private func applySpeechPosition(chapterIndex: Int, range: NSRange?, autoFollow: Bool) {
        guard chapterIndex == currentChapterIndex else {
            pageContainer?.currentVisiblePageVC?.updateSpeakingRanges(left: nil, right: nil)
            scrollContainer?.updateSpeechPosition(chapterIndex: chapterIndex, range: nil, autoFollow: false)
            return
        }

        guard let range, range.length > 0 else {
            pageContainer?.currentVisiblePageVC?.updateSpeakingRanges(left: nil, right: nil)
            scrollContainer?.updateSpeechPosition(chapterIndex: chapterIndex, range: nil, autoFollow: false)
            return
        }

        if turnPageType == 3 {
            scrollContainer?.updateSpeechPosition(chapterIndex: chapterIndex, range: range, autoFollow: autoFollow)
            return
        }

        guard let pageModels = pageContainer?.currentChapterPageModels,
              let hit = pageModels.enumerated().first(where: { _, model in
                  NSIntersectionRange(range, model.sourceUTF16Range).length > 0 ||
                  (model.secondarySourceUTF16Range.map { NSIntersectionRange(range, $0).length > 0 } ?? false)
              }) else {
            pageContainer?.currentVisiblePageVC?.updateSpeakingRanges(left: nil, right: nil)
            return
        }

        let model = hit.element
        let leftRange = Self.localSpeechRange(range, in: model.sourceUTF16Range)
        let rightRange = model.secondarySourceUTF16Range.flatMap { Self.localSpeechRange(range, in: $0) }
        pageContainer?.updateSpeakingRanges(
            forPage: hit.offset,
            left: leftRange,
            right: rightRange,
            autoFollow: autoFollow,
            animated: pageTurnAnimationEnabled && turnPageType != 1
        )
    }

    private func rebuildContainers() {
        let anchor = currentVisibleSourceUTF16Range?.location
        // 移除现存子容器
        if let page = pageContainer {
            page.willMove(toParent: nil)
            page.view.removeFromSuperview()
            page.removeFromParent()
            pageContainer = nil
        }
        if let scroll = scrollContainer {
            scroll.stopAutoRead()
            scroll.willMove(toParent: nil)
            scroll.view.removeFromSuperview()
            scroll.removeFromParent()
            scrollContainer = nil
        }

        if turnPageType == 3 {
            // 上下滑动连续滚动模式
            let scroll = MTSKReadScrollContainer()
            scroll.scrollDelegate = self
            scroll.onAutoReadBoundary = { [weak self] chapterIndex in
                self?.autoReadNavigation?.session.reachedBoundary(after: chapterIndex)
            }
            scroll.onAutoReadSelection = { [weak self] in self?.autoReadNavigation?.session.pause() }
            scroll.onAutoReadProgress = { [weak self] in self?.reportAutoReadScrollProgress() }
            scroll.onInlineAction = { [weak self] action, sourceID, chapterURL, chapterTitle in self?.onInlineAction?(action, sourceID, chapterURL, chapterTitle) }
            scroll.themeBackgroundColor = .clear
            scroll.selectionMagnifierBackgroundColor = themeBackgroundColor
            scroll.themeTextColor = themeTextColor
            scroll.themeSubTextColor = backgroundTheme.map { UIColor($0.subTextColor) }
            scroll.speakingColor = speakingColor
            scroll.fontSize = fontSize
            scroll.fontName = fontName
            scroll.fontWeight = fontWeight
            scroll.titleStyle = titleStyle
            scroll.isChromeVisible = isChromeVisible
            scroll.pageInfoVisibility = pageInfoVisibility
            scroll.annotationProvider = { [weak self] chapter, slice in
                self?.slicedAnnotations(
                    chapterID: chapter.chapterID,
                    chapterURL: chapter.chapterURL,
                    chapterIndex: chapter.chapterIndex,
                    sourceID: chapter.sourceID,
                    in: slice.sourceUTF16Range
                ) ?? []
            }
            addChild(scroll)
            scroll.view.frame = view.bounds
            scroll.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(scroll.view)
            scroll.didMove(toParent: self)
            self.scrollContainer = scroll
        } else {
            // 分页模式 (0: 左右平移, 1: 仿真翻页, 2: 上下平移, 4: 纸页, 5: 微光)
            let page = MTSKReadPageContainer.create(turnPageType: turnPageType)
            page.pageTurnAnimationEnabled = pageTurnAnimationEnabled
            page.pageDelegate = self
            page.onInlineAction = { [weak self] action, sourceID, chapterURL, chapterTitle in self?.onInlineAction?(action, sourceID, chapterURL, chapterTitle) }
            page.themeBackgroundColor = backgroundSurfaceColor()
            page.themeSubTextColor = backgroundTheme.map { UIColor($0.subTextColor) }
            page.themeTextColor = themeTextColor
            page.speakingColor = speakingColor
            page.topMargin = topMargin
            page.bottomMargin = bottomMargin
            page.leftMargin = horizontalPadding
            page.rightMargin = horizontalPadding
            page.isChromeVisible = isChromeVisible
            page.pageInfoVisibility = pageInfoVisibility
            page.widgetInsets = widgetInsets
            page.pageInfoSnapshot = pageInfoSnapshot
            page.totalChapterCount = totalChapterCount
            page.annotationProvider = { [weak self] model in
                guard let self else { return ([], []) }
                let left = self.slicedAnnotations(
                    chapterID: model.chapterID,
                    chapterURL: model.chapterURL,
                    chapterIndex: model.chapterIndex,
                    sourceID: model.sourceID,
                    in: model.sourceUTF16Range
                )
                let right = model.secondarySourceUTF16Range.map {
                    self.slicedAnnotations(
                        chapterID: model.chapterID,
                        chapterURL: model.chapterURL,
                        chapterIndex: model.chapterIndex,
                        sourceID: model.sourceID,
                        in: $0
                    )
                } ?? []
                return (left, right)
            }
            addChild(page)
            page.view.frame = view.bounds
            page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(page.view)
            page.didMove(toParent: self)
            self.pageContainer = page
        }

        if !currentText.isEmpty {
            repaginateAndReload(for: view.bounds.size, anchorTextOffset: anchor)
        }
    }

    // MARK: - 章节内容更新与 CoreText 排版切片

    private var pendingInitialTextOffset: Int?

    func updateContent(
        text: String,
        contentRevision: String = "",
        mediaHTML: String = "",
        contentTitle: String = "",
        chapterTitle: String,
        chapterIndex: Int,
        chapterID: String = "",
        chapterURL: String = "",
        sourceID: String = "",
        initialPageIndex: Int = 0,
        initialTextOffset: Int? = nil,
        totalChapterCount: Int = 1,
        adjacentCandidates: [ReaderAdjacentChapterPageCandidate] = []
    ) {
        let layout = pageLayoutKey(for: view.bounds.size)
        let cachedTargetPages: [MTSKPageViewModel]?
        if canPaginateViewport, turnPageType != 3, adjacentLayoutKey == layout, !contentRevision.isEmpty,
           adjacentChapterRevisions[chapterIndex] == contentRevision,
           let cached = adjacentChapterPageModels[chapterIndex],
           let first = cached.first, first.chapterID == chapterID, first.sourceID == sourceID,
           first.chapterTitle == ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle),
           first.titleMediaSource == contentTitle {
            cachedTargetPages = cached
        } else {
            cachedTargetPages = nil
        }
        // Preserve the old chapter's pages/slices for an immediate reverse turn.
        if !hasUnpaginatedContent, adjacentLayoutKey == layout, !currentContentRevision.isEmpty {
            if turnPageType == 3 {
                if let currentSlice = scrollContainer?.chapters.first(where: { $0.chapterIndex == currentChapterIndex }) {
                    adjacentChapterSlices[currentChapterIndex] = currentSlice
                    adjacentChapterRevisions[currentChapterIndex] = currentContentRevision
                }
            } else if let currentPages = pageContainer?.currentChapterPageModels, !currentPages.isEmpty {
                adjacentChapterPageModels[currentChapterIndex] = currentPages
                adjacentChapterRevisions[currentChapterIndex] = currentContentRevision
            }
        }
        self.currentText = text
        self.currentContentRevision = contentRevision
        self.resolvedChapterAnnotationsCache.removeAll()
        self.currentMediaHTML = mediaHTML
        self.currentContentTitle = contentTitle
        self.currentChapterTitle = ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle)
        self.currentChapterIndex = chapterIndex
        self.currentChapterID = chapterID
        self.currentChapterURL = chapterURL
        self.currentSourceID = sourceID
        self.currentPageIndex = initialPageIndex
        self.pendingInitialTextOffset = initialTextOffset
        self.repaginationAnchorTextOffset = nil
        self.totalChapterCount = totalChapterCount
        self.adjacentCandidates = adjacentCandidates
        hasUnpaginatedContent = true
        // store 推来了围绕新章的候选，以它为准。
        retainedLeftChapterIndex = nil

        if let pages = cachedTargetPages {
            hasUnpaginatedContent = false
            paginationWasDeferred = false
            currentPageIndex = initialTextOffset.flatMap { offset in
                pages.firstIndex { NSLocationInRange(offset, $0.sourceUTF16Range) || $0.secondarySourceUTF16Range.map { NSLocationInRange(offset, $0) } == true }
            } ?? max(0, min(initialPageIndex, pages.count - 1))
            pendingInitialTextOffset = nil
            totalPagesCount = pages.count
            pageContainer?.setChapterPages(models: pages, chapterIndex: chapterIndex,
                                          initialPageIndex: currentPageIndex, animated: false)
            sliceAdjacentChapters(for: view.bounds.size)
            delegate?.readerHost(self, didCompletePaginationWithTotalPages: pages.count)
            refreshSpeechPositionAfterPagination()
        } else {
            repaginateAndReload(for: view.bounds.size)
        }
    }

    func seekToTextOffset(_ offset: Int) {
        repaginationAnchorTextOffset = nil
        pendingInitialTextOffset = max(0, offset)
        repaginateAndReload(for: view.bounds.size, anchorTextOffset: max(0, offset))
    }

    func updateAdjacentCandidates(_ candidates: [ReaderAdjacentChapterPageCandidate]) {
        // 推迟期间被跳过的分页必须在同一批候选再次到达时补做，否则排版编辑结束后相邻章永远没有页面。
        guard self.adjacentCandidates != candidates || adjacentPaginationWasDeferred else { return }
        self.adjacentCandidates = candidates
        guard view.bounds.width > 80, view.bounds.height > 120 else { return }
        if shouldDeferAdjacentPagination {
            pendingAdjacentCandidates = candidates
            return
        }
        pendingAdjacentCandidates = nil
        sliceAdjacentChapters(for: view.bounds.size)
    }

    public func updateTypography(
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat = 14,
        wordSpacing: CGFloat = 0,
        fontName: String,
        headIndentCharacters: CGFloat,
        horizontalPadding: CGFloat,
        topMargin: CGFloat,
        bottomMargin: CGFloat,
        textColor: UIColor,
        backgroundColor: UIColor,
        alignment: NSTextAlignment = .left,
        fontWeight: Double = 0,
        titleStyle: MTSKChapterTitleStyle = .standard,
        typesetStyle: ReaderTypesetStyle = .classic,
        dialogueHighlight: ReaderDialogueHighlightSettings = .init()
    ) {
        let changed = self.alignment != alignment || self.fontSize != fontSize ||
                      self.titleStyle != titleStyle ||
                      self.typesetStyle != typesetStyle ||
                      self.dialogueHighlight != dialogueHighlight ||
                      self.lineSpacing != lineSpacing ||
                      self.paragraphSpacing != paragraphSpacing ||
                      self.wordSpacing != wordSpacing ||
                      self.fontName != fontName ||
                      self.headIndentCharacters != headIndentCharacters ||
                      self.horizontalPadding != horizontalPadding ||
                      self.topMargin != topMargin ||
                      self.bottomMargin != bottomMargin ||
                      self.themeTextColor != textColor ||
                      self.themeBackgroundColor != backgroundColor ||
                      self.fontWeight != fontWeight

        guard changed else { return }

        // Capture the old layout before changing title metrics or reloading cells.
        // A character offset alone cannot distinguish the heading from body line 1.
        // During active auto-read scroll, the viewport keeps advancing within the same
        // slice without user touch callbacks; refresh the anchor from live scroll position.
        if scrollContainer?.isAutoReading == true {
            repaginationAnchorTextOffset = nil
        }
        let scrollHeaderOffset = scrollContainer?.visibleChapterHeaderOffset
        let scrollTextOffset = repaginationAnchorTextOffset ?? currentVisibleSourceUTF16Range?.location
        repaginationAnchorTextOffset = scrollTextOffset
        let previousRatio = totalPagesCount > 1 ? Double(currentPageIndex) / Double(totalPagesCount - 1) : 0.0
        let firstSnippet = pageContainer?.currentVisiblePageVC?.pageModel?.attributedString.string.prefix(25)

        self.alignment = alignment
        self.typesetStyle = typesetStyle
        self.dialogueHighlight = dialogueHighlight
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.paragraphSpacing = paragraphSpacing
        self.wordSpacing = wordSpacing
        self.fontName = fontName
        self.headIndentCharacters = headIndentCharacters
        self.horizontalPadding = horizontalPadding
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
        self.themeTextColor = textColor
        self.themeBackgroundColor = backgroundColor
        self.fontWeight = fontWeight
        self.titleStyle = titleStyle
        updateBackgroundSurface()
        self.pageContainer?.topMargin = topMargin
        self.pageContainer?.bottomMargin = bottomMargin
        self.pageContainer?.leftMargin = horizontalPadding
        self.pageContainer?.rightMargin = horizontalPadding

        // 字体排版变更，清空相邻切片缓存
        adjacentChapterRevisions.removeAll()
        adjacentChapterPageModels.removeAll()
        adjacentChapterSlices.removeAll()

        // 按重排前的标题或正文锚点恢复阅读位置。
        repaginateAndReload(
            for: view.bounds.size,
            anchorSnippet: firstSnippet.map(String.init),
            anchorTextOffset: scrollTextOffset,
            anchorHeaderOffset: scrollHeaderOffset,
            previousRatio: previousRatio
        )
    }

    public func repaginateAndReload(
        for containerSize: CGSize,
        anchorSnippet: String? = nil,
        anchorTextOffset: Int? = nil,
        anchorHeaderOffset: CGFloat? = nil,
        previousRatio: Double? = nil
    ) {
        guard canPaginateViewport, containerSize.width > 80, containerSize.height > 120 else {
            paginationWasDeferred = !currentText.isEmpty
            return
        }
        guard !currentText.isEmpty else { return }
        let signpost = ReaderPerformance.begin("Pagination")
        defer { ReaderPerformance.end("Pagination", id: signpost) }

        let anchorTextOffset = anchorTextOffset ?? pendingInitialTextOffset

        // 1. 构建 CoreText 段落样式与富文本
        // Inline media metrics are resolved after the actual column size.

        let layout = viewportLayout(for: containerSize)
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-ui-test-status-bar-state"),
           lastViewportLayout.map({ !layout.isApproximatelyEqual(to: $0) }) ?? true {
            debugViewportHistory.append(layout.body)
        }
        #endif
        let doubleCol = layout.isDoubleColumn
        let tvSize = layout.columnSize
        guard tvSize.width >= 1, tvSize.height >= 1 else { return }
        layoutRevision &+= 1
        lastViewportLayout = layout
        pageContainer?.viewportLayout = layout
        // The bridge can create the scroll container before assigning typography.
        // Sync here so initial content, chapter changes and settings edits all use
        // the same heading metrics before laying out or restoring the scroll anchor.
        scrollContainer?.fontSize = fontSize
        scrollContainer?.fontName = fontName
        scrollContainer?.fontWeight = fontWeight
        scrollContainer?.titleStyle = titleStyle
        scrollContainer?.viewportLayout = layout

        let attrString = makeAttributedString(from: currentText, html: currentMediaHTML, size: tvSize)

        // 4. 香色闺阁 CoreText 切片算法
        let titleBlock = turnPageType == 3 ? nil : chapterTitleBlock(
            chapterTitle: currentChapterTitle, contentTitle: currentContentTitle, width: tvSize.width)?
            .fitting(body: attrString, columnSize: tvSize, columnCount: doubleCol ? 2 : 1)
        let (slices, heights) = sliceAttributedStringWithHeights(
            attrString,
            in: tvSize,
            firstPageReserved: titleBlock?.height ?? 0,
            firstPageColumnCount: doubleCol ? 2 : 1
        )
        guard !slices.isEmpty else { return }
        paginationWasDeferred = false
        hasUnpaginatedContent = false
        pendingInitialTextOffset = nil

        if turnPageType == 3 {
            self.totalPagesCount = slices.count
            let chapterSlice = MTSKReadScrollContainer.ChapterSlice(
                chapterIndex: currentChapterIndex,
                chapterID: currentChapterID,
                chapterTitle: currentChapterTitle,
                slices: slices,
                heights: heights,
                sourceID: currentSourceID,
                chapterURL: currentChapterURL,
                titleMediaSource: currentContentTitle,
                contentRevision: currentContentRevision
            )
            let targetPage: Int
            if let offset = anchorTextOffset,
               let page = slices.firstIndex(where: { NSLocationInRange(offset, $0.sourceUTF16Range) }) {
                targetPage = page
            } else if let previousRatio {
                targetPage = min(max(0, Int(round(previousRatio * Double(slices.count - 1)))), slices.count - 1)
            } else {
                targetPage = min(max(currentPageIndex, 0), slices.count - 1)
            }
            currentPageIndex = targetPage
            scrollContainer?.setChapters(
                [chapterSlice],
                scrollToChapter: currentChapterIndex,
                initialPage: targetPage,
                initialTextOffset: anchorTextOffset,
                initialHeaderOffset: anchorHeaderOffset
            )
            sliceAdjacentChapters(for: containerSize)
            if let scrollContainer {
                reportScrollProgress(
                    from: scrollContainer,
                    chapterIndex: currentChapterIndex,
                    pageIndex: targetPage,
                    force: true
                )
            }
            delegate?.readerHost(self, didCompletePaginationWithTotalPages: slices.count)
            refreshSpeechPositionAfterPagination()
        } else {
            // 分页模型聚合（支持双栏配对）
            let pageModels = makePageModels(
                text: currentText,
                mediaHTML: currentMediaHTML,
                contentTitle: currentContentTitle,
                chapterTitle: currentChapterTitle,
                chapterIndex: currentChapterIndex,
                chapterID: currentChapterID,
                chapterURL: currentChapterURL,
                sourceID: currentSourceID,
                tvSize: tvSize,
                doubleCol: doubleCol,
                precomputedSlices: slices,
                precomputedTitleBlock: titleBlock
            )

            if let offset = anchorTextOffset,
               let matchIndex = pageModels.firstIndex(where: {
                   NSLocationInRange(offset, $0.sourceUTF16Range) || $0.secondarySourceUTF16Range.map { NSLocationInRange(offset, $0) } == true
               }) {
                self.currentPageIndex = matchIndex
            } else if let snippet = anchorSnippet, !snippet.isEmpty,
               let matchIndex = pageModels.firstIndex(where: { $0.attributedString.string.contains(snippet) }) {
                self.currentPageIndex = matchIndex
            } else if let previousRatio {
                let newTarget = min(max(0, Int(round(previousRatio * Double(pageModels.count - 1)))), max(0, pageModels.count - 1))
                self.currentPageIndex = newTarget
            } else if currentPageIndex >= pageModels.count {
                // Int.max 哨兵（jumpToLast）或过期大序号：钳到末页，保证 host 侧
                // 恒为有效下标，否则桥的进度同步会把 host 误判为过期。
                self.currentPageIndex = max(0, pageModels.count - 1)
            }

            self.totalPagesCount = pageModels.count
            pageContainer?.setChapterPages(
                models: pageModels,
                chapterIndex: currentChapterIndex,
                initialPageIndex: currentPageIndex,
                animated: false,
                reason: .repagination
            )
            sliceAdjacentChapters(for: containerSize)
            delegate?.readerHost(self, didCompletePaginationWithTotalPages: pageModels.count)
            refreshSpeechPositionAfterPagination()
        }
    }

    private func makePageModels(
        text: String,
        mediaHTML: String = "",
        contentTitle: String = "",
        chapterTitle: String,
        chapterIndex: Int,
        chapterID: String = "",
        chapterURL: String = "",
        sourceID: String = "",
        tvSize: CGSize,
        doubleCol: Bool,
        precomputedSlices: [MTSKTextSlice]? = nil,
        precomputedTitleBlock: MTSKChapterTitleBlock? = nil
    ) -> [MTSKPageViewModel] {
        let titleBlockForPaging: MTSKChapterTitleBlock?
        let slices: [MTSKTextSlice]
        if let precomputedSlices {
            slices = precomputedSlices
            titleBlockForPaging = precomputedTitleBlock
        } else {
            let attrString = makeAttributedString(from: text, html: mediaHTML, size: tvSize)
            titleBlockForPaging = turnPageType == 3 ? nil : chapterTitleBlock(
                chapterTitle: chapterTitle, contentTitle: contentTitle, width: tvSize.width)?
                .fitting(body: attrString, columnSize: tvSize, columnCount: doubleCol ? 2 : 1)
            slices = sliceAttributedString(
                attrString, in: tvSize,
                firstPageReserved: titleBlockForPaging?.height ?? 0,
                firstPageColumnCount: doubleCol ? 2 : 1)
        }
        guard !slices.isEmpty else { return [] }

        var pageModels: [MTSKPageViewModel] = []
        if doubleCol {
            var idx = 0
            while idx < slices.count {
                let leftText = slices[idx]
                let rightText = (idx + 1 < slices.count) ? slices[idx + 1] : nil
                let pageIdx = pageModels.count
                let totalP = Int(ceil(Double(slices.count) / 2.0))
                pageModels.append(
                    MTSKPageViewModel(
                        chapterIndex: chapterIndex,
                        chapterTitle: ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle),
                        titleMediaSource: contentTitle,
                        chapterID: chapterID,
                        chapterURL: chapterURL,
                        sourceID: sourceID,
                        pageIndex: pageIdx,
                        totalPages: totalP,
                        attributedString: leftText.attributedString,
                        secondaryAttributedString: rightText?.attributedString,
                        sourceUTF16Range: leftText.sourceUTF16Range,
                        secondarySourceUTF16Range: rightText?.sourceUTF16Range,
                        isDoubleColumnSpread: true,
                        titleBlock: pageIdx == 0 ? titleBlockForPaging : nil
                    )
                )
                idx += 2
            }
        } else {
            for (idx, slice) in slices.enumerated() {
                pageModels.append(
                    MTSKPageViewModel(
                        chapterIndex: chapterIndex,
                        chapterTitle: ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle),
                        titleMediaSource: contentTitle,
                        chapterID: chapterID,
                        chapterURL: chapterURL,
                        sourceID: sourceID,
                        pageIndex: idx,
                        totalPages: slices.count,
                        attributedString: slice.attributedString,
                        sourceUTF16Range: slice.sourceUTF16Range,
                        titleBlock: idx == 0 ? titleBlockForPaging : nil
                    )
                )
            }
        }
        return pageModels
    }

    private func makeChapterSlice(
        text: String,
        contentRevision: String = "",
        mediaHTML: String = "",
        contentTitle: String = "",
        chapterTitle: String,
        chapterIndex: Int,
        chapterID: String = "",
        chapterURL: String = "",
        sourceID: String = "",
        tvSize: CGSize
    ) -> MTSKReadScrollContainer.ChapterSlice? {
        let attrString = makeAttributedString(from: text, html: mediaHTML, size: tvSize)
        let (slices, heights) = sliceAttributedStringWithHeights(attrString, in: tvSize, firstPageReserved: 0)
        guard !slices.isEmpty else { return nil }
        return MTSKReadScrollContainer.ChapterSlice(
            chapterIndex: chapterIndex,
            chapterID: chapterID,
            chapterTitle: ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle),
            slices: slices,
            heights: heights,
            sourceID: sourceID,
            chapterURL: chapterURL,
            titleMediaSource: contentTitle,
            contentRevision: contentRevision
        )
    }

    private func sliceAdjacentChapters(for containerSize: CGSize) {
        guard canPaginateViewport, containerSize.width > 80, containerSize.height > 120 else {
            adjacentPaginationWasDeferred = true
            return
        }
        guard !defersAdjacentPagination else {
            adjacentPaginationWasDeferred = true
            pageContainer?.setAdjacentPages([:])
            return
        }
        adjacentPaginationWasDeferred = false
        let signpost = ReaderPerformance.begin("AdjacentPagination")
        defer { ReaderPerformance.end("AdjacentPagination", id: signpost) }
        let layout = pageLayoutKey(for: containerSize)
        if adjacentLayoutKey != layout {
            adjacentChapterPageModels.removeAll()
            adjacentChapterSlices.removeAll()
            adjacentChapterRevisions.removeAll()
            adjacentLayoutKey = layout
        }
        let viewport = viewportLayout(for: containerSize)
        let doubleCol = viewport.isDoubleColumn
        let tvSize = viewport.columnSize

        if turnPageType == 3 {
            guard !adjacentCandidates.isEmpty || !(scrollContainer?.chapters.count == 1) else {
                return
            }
            var slicesByChapter: [Int: MTSKReadScrollContainer.ChapterSlice] = [:]
            if let existingChapters = scrollContainer?.chapters {
                for existing in existingChapters where abs(existing.chapterIndex - currentChapterIndex) <= 1 && existing.chapterIndex != currentChapterIndex {
                    slicesByChapter[existing.chapterIndex] = existing
                    if !existing.contentRevision.isEmpty {
                        adjacentChapterRevisions[existing.chapterIndex] = existing.contentRevision
                    }
                }
            }
            for candidate in adjacentCandidates where abs(candidate.chapterIndex - currentChapterIndex) <= 1 {
                if candidate.chapterIndex == currentChapterIndex { continue }
                if !candidate.contentRevision.isEmpty,
                   adjacentChapterRevisions[candidate.chapterIndex] == candidate.contentRevision,
                   let cached = adjacentChapterSlices[candidate.chapterIndex],
                   cached.chapterID == (candidate.nativeChapterID ?? candidate.chapter.id),
                   cached.sourceID == candidate.sourceID,
                   cached.chapterTitle == ReaderInlineMedia.displayTitle(contentTitle: candidate.contentTitle, chapterTitle: candidate.chapter.title),
                   cached.titleMediaSource == candidate.contentTitle {
                    slicesByChapter[candidate.chapterIndex] = cached
                    continue
                }
                if let slice = makeChapterSlice(
                    text: (candidate.nativeDisplayText ?? candidate.displayContent),
                    contentRevision: candidate.contentRevision,
                    mediaHTML: candidate.cleanContent,
                    contentTitle: candidate.contentTitle,
                    chapterTitle: candidate.chapter.title,
                    chapterIndex: candidate.chapterIndex,
                    chapterID: candidate.nativeChapterID ?? candidate.chapter.id,
                    chapterURL: candidate.finalURL ?? candidate.chapter.url,
                    sourceID: candidate.sourceID,
                    tvSize: tvSize
                ) {
                    slicesByChapter[candidate.chapterIndex] = slice
                    adjacentChapterRevisions[candidate.chapterIndex] = candidate.contentRevision
                }
            }
            self.adjacentChapterSlices = slicesByChapter
            adjacentChapterRevisions = adjacentChapterRevisions.filter { slicesByChapter[$0.key] != nil }
            if let scrollContainer,
               let activeSlice = scrollContainer.chapters.first(where: { $0.chapterIndex == currentChapterIndex }) {
                var ordered: [MTSKReadScrollContainer.ChapterSlice] = []
                if let prev = slicesByChapter[currentChapterIndex - 1] {
                    ordered.append(prev)
                }
                ordered.append(activeSlice)
                if let next = slicesByChapter[currentChapterIndex + 1] {
                    ordered.append(next)
                }
                scrollContainer.syncChapters(ordered, anchorChapterIndex: currentChapterIndex)
            }
            return
        }

        guard !adjacentCandidates.isEmpty else {
            adjacentChapterPageModels.removeAll()
            adjacentChapterRevisions.removeAll()
            pageContainer?.setAdjacentPages([:])
            return
        }

        var pagesByChapter: [Int: [MTSKPageViewModel]] = [:]

        // 只预排紧邻当前章节的前后各一章
        for candidate in adjacentCandidates where abs(candidate.chapterIndex - currentChapterIndex) <= 1 {
            if candidate.chapterIndex == currentChapterIndex { continue }
            // Catalog-title corrections do not change the content revision.
            // Reuse requires the rendered title and its attachment to match too.
            if !candidate.contentRevision.isEmpty,
               adjacentChapterRevisions[candidate.chapterIndex] == candidate.contentRevision,
               let cached = adjacentChapterPageModels[candidate.chapterIndex],
               let first = cached.first,
               first.chapterID == (candidate.nativeChapterID ?? candidate.chapter.id),
               first.sourceID == candidate.sourceID,
               first.chapterTitle == ReaderInlineMedia.displayTitle(contentTitle: candidate.contentTitle, chapterTitle: candidate.chapter.title),
               first.titleMediaSource == candidate.contentTitle {
                pagesByChapter[candidate.chapterIndex] = cached
                continue
            }
            let models = makePageModels(
                text: (candidate.nativeDisplayText ?? candidate.displayContent),
                mediaHTML: candidate.cleanContent,
                contentTitle: candidate.contentTitle,
                chapterTitle: candidate.chapter.title,
                chapterIndex: candidate.chapterIndex,
                chapterID: candidate.nativeChapterID ?? candidate.chapter.id,
                chapterURL: candidate.finalURL ?? candidate.chapter.url,
                sourceID: candidate.sourceID,
                tvSize: tvSize,
                doubleCol: doubleCol
            )
            if !models.isEmpty {
                pagesByChapter[candidate.chapterIndex] = models
                adjacentChapterRevisions[candidate.chapterIndex] = candidate.contentRevision
            }
        }
        if let retained = retainedLeftChapterIndex, abs(retained - currentChapterIndex) == 1,
           pagesByChapter[retained] == nil, let pages = adjacentChapterPageModels[retained] {
            pagesByChapter[retained] = pages
        }

        self.adjacentChapterPageModels = pagesByChapter
        adjacentChapterRevisions = adjacentChapterRevisions.filter { pagesByChapter[$0.key] != nil }
        pageContainer?.setAdjacentPages(pagesByChapter)
    }

    private func makeAttributedString(from rawText: String, html: String, size: CGSize) -> NSAttributedString {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing
        paragraphStyle.paragraphSpacing = paragraphSpacing.isFinite ? max(0, paragraphSpacing) : 14
        // 对齐与首行缩进分别由用户设置和 firstLineHeadIndent 控制。
        paragraphStyle.alignment = alignment
        paragraphStyle.headIndent = 0
        if typesetStyle == .refined {
            paragraphStyle.hyphenationFactor = MTSKCJKTypesetter.refinedHyphenationFactor
        }

        let resolved = ReaderFontWeightResolver.resolvedFont(
            name: fontName,
            size: fontSize,
            weight: fontWeight
        )
        let font = resolved.font
        // 首行缩进只影响排版，不改变正文字符，因此保持与 SpeechCue 相同的 UTF-16 坐标。
        // 使用实际字体的两个汉字宽度，避免把字号近似成缩进后产生视觉偏差。
        paragraphStyle.firstLineHeadIndent = ReaderCJKIndentMetrics.firstLineIndent(
            fontName: fontName,
            fontSize: fontSize,
            characterCount: headIndentCharacters
        )

        var attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: themeTextColor,
            .paragraphStyle: paragraphStyle
        ]
        if let stroke = resolved.syntheticStrokeWidth {
            attributes[.strokeWidth] = stroke
            attributes[.strokeColor] = themeTextColor
        }
        if abs(wordSpacing) > 0.01 {
            attributes[.kern] = wordSpacing
        }
        let result = NSMutableAttributedString(string: rawText, attributes: attributes)
        ReaderDialogueHighlightRenderer.apply(to: result, settings: dialogueHighlight)
        adjustLeadingFullWidthIndent(in: result, sourceText: rawText, desiredIndent: paragraphStyle.firstLineHeadIndent)
        ReaderInlineMedia.decorate(result, html: html, fontSize: fontSize, maxWidth: size.width, maxHeight: max(fontSize, size.height - fontSize - lineSpacing * 2), font: font)
        if typesetStyle == .refined {
            let signpost = ReaderPerformance.begin("RefinedTypeset")
            MTSKCJKTypesetter.apply(to: result, lineWidth: size.width)
            ReaderPerformance.end("RefinedTypeset", id: signpost)
        }
        assert(result.string == rawText, "Reader layout must not mutate source text")
        return result
    }

    private func adjustLeadingFullWidthIndent(
        in attributedText: NSMutableAttributedString,
        sourceText: String,
        desiredIndent: CGFloat
    ) {
        let string = sourceText as NSString
        guard string.length > 0 else { return }

        var paragraphLocation = 0
        while paragraphLocation < string.length {
            var paragraphStart = 0
            var paragraphEnd = 0
            var contentsEnd = 0
            string.getParagraphStart(
                &paragraphStart,
                end: &paragraphEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: paragraphLocation, length: 0)
            )

            var fullWidthSpaceCount = 0
            while paragraphStart + fullWidthSpaceCount < contentsEnd,
                  string.character(at: paragraphStart + fullWidthSpaceCount) == 0x3000 {
                fullWidthSpaceCount += 1
            }

            if fullWidthSpaceCount > 0 {
                let paragraphStyle = (attributedText.attribute(
                    .paragraphStyle,
                    at: paragraphStart,
                    effectiveRange: nil
                ) as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                let sourceIndent = ReaderCJKIndentMetrics.firstLineIndent(
                    fontName: fontName,
                    fontSize: fontSize,
                    characterCount: CGFloat(fullWidthSpaceCount)
                )
                // Some sources already prepend full-width spaces. Offset those
                // glyphs so the user-selected indent remains the final visual
                // indent instead of becoming source indent + reader indent.
                paragraphStyle.firstLineHeadIndent = desiredIndent - sourceIndent
                attributedText.addAttribute(
                    .paragraphStyle,
                    value: paragraphStyle,
                    range: NSRange(location: paragraphStart, length: paragraphEnd - paragraphStart)
                )
            }

            guard paragraphEnd > paragraphLocation else { break }
            paragraphLocation = paragraphEnd
        }
    }

    /// 章首大标题块；标题为空或章节标题不可读时返回 nil。
    private func chapterTitleBlock(chapterTitle: String, contentTitle: String, width: CGFloat) -> MTSKChapterTitleBlock? {
        MTSKChapterTitleBlock.make(
            title: ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle),
            bodyFontSize: fontSize,
            fontName: fontName,
            fontWeight: fontWeight,
            style: titleStyle,
            width: width
        )
    }

    /// 首页的所有栏都使用相同的标题占位，与实际绘制尺寸一致。
    private func sliceAttributedString(
        _ attrString: NSAttributedString,
        in size: CGSize,
        firstPageReserved: CGFloat = 0,
        firstPageColumnCount: Int = 1
    ) -> [MTSKTextSlice] {
        sliceAttributedStringWithHeights(attrString, in: size, firstPageReserved: firstPageReserved,
                                        firstPageColumnCount: firstPageColumnCount).slices
    }

    /// 分页保留整页画布；滚动片段按实际行位置衔接，不能把页底空白带进正文。
    private func sliceAttributedStringWithHeights(
        _ attrString: NSAttributedString,
        in size: CGSize,
        firstPageReserved: CGFloat = 0,
        firstPageColumnCount: Int = 1
    ) -> (slices: [MTSKTextSlice], heights: [CGFloat]) {
        guard attrString.length > 0 else { return ([], []) }

        let layout = MTSKHyphenatedLayout(attrString)
        let framesetter = CTFramesetterCreateWithAttributedString(layout.text)
        let reserved = min(max(firstPageReserved, 0), max(size.height - 40, 0))
        let firstSize = CGSize(width: size.width, height: size.height - reserved)
        let path = CGPath(rect: CGRect(origin: .zero, size: size), transform: nil)
        let firstPath = CGPath(rect: CGRect(origin: .zero, size: firstSize), transform: nil)

        var slices: [MTSKTextSlice] = []
        var heights: [CGFloat] = []
        var scrollMetrics: [ScrollSliceMetrics?] = []
        var textPos = 0
        let totalLength = attrString.length
        let justifyPages = typesetStyle == .refined && turnPageType != 3
        func pageText(in range: NSRange) -> NSAttributedString {
            let slice = Self.pageSlice(of: attrString, range: range)
            return justifyPages && NSMaxRange(range) < totalLength ? MTSKCJKTypesetter.markVerticalJustify(slice) : slice
        }

        while textPos < totalLength {
            let isFirst = slices.count < firstPageColumnCount
            let frameHeight = isFirst ? firstSize.height : size.height
            let pagePath = isFirst ? firstPath : path
            let frame = CTFramesetterCreateFrame(framesetter,
                CFRangeMake(layout.offsets.layoutOffset(forSource: textPos), 0), pagePath, nil)
            let visibleRange = CTFrameGetVisibleStringRange(frame)
            var end = min(totalLength, layout.offsets.sourceOffset(forLayout: visibleRange.location + visibleRange.length))

            guard end > textPos else {
                // An unplaceable run must not swallow the next 500 characters or the rest
                // of the chapter. Isolate one complete grapheme and keep making progress.
                let fallbackRange = (attrString.string as NSString).rangeOfComposedCharacterSequence(at: textPos)
                slices.append(MTSKTextSlice(
                    attributedString: pageText(in: fallbackRange),
                    sourceUTF16Range: fallbackRange
                ))
                heights.append(size.height)
                if turnPageType == 3 { scrollMetrics.append(nil) }
                textPos = NSMaxRange(fallbackRange)
                continue
            }

            var sourceRange = NSRange(location: textPos, length: end - textPos)
            var slice = pageText(in: sourceRange)
            if justifyPages, !layout.offsets.sourceBreaks.isEmpty {
                // Core Text can rewrap the final partial word when a chapter becomes a standalone page.
                // Leave any text below the actual canvas for the next page, using only source offsets.
                while true {
                    let local = MTSKHyphenatedLayout(slice)
                    let pageFrame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(local.text), CFRange(), pagePath, nil)
                    let visible = CTFrameGetVisibleStringRange(pageFrame)
                    let count = local.offsets.sourceOffset(forLayout: visible.location + visible.length)
                    guard count < sourceRange.length else { break }
                    let length = count > 0 ? count : (attrString.string as NSString).rangeOfComposedCharacterSequence(at: textPos).length
                    guard length < sourceRange.length else { break }
                    sourceRange.length = length
                    end = NSMaxRange(sourceRange)
                    slice = pageText(in: sourceRange)
                }
            }
            slices.append(MTSKTextSlice(attributedString: slice, sourceUTF16Range: sourceRange))
            if turnPageType == 3 {
                scrollMetrics.append(scrollSliceMetrics(
                    slices[slices.count - 1], in: size, sourceFramesetter: framesetter, offsets: layout.offsets,
                    hasNextSlice: end < totalLength
                ))
                heights.append(size.height)
            } else if end < totalLength || slices.count <= 2 {
                heights.append(size.height)
            } else {
                let lines = CTFrameGetLines(frame) as! [CTLine]
                if let lastLine = lines.last {
                    var origins = [CGPoint](repeating: .zero, count: lines.count)
                    CTFrameGetLineOrigins(frame, CFRangeMake(0, 0), &origins)
                    var ascent: CGFloat = 0
                    var descent: CGFloat = 0
                    var leading: CGFloat = 0
                    CTLineGetTypographicBounds(lastLine, &ascent, &descent, &leading)
                    let usedHeight = frameHeight - origins[lines.count - 1].y + descent + max(0, leading)
                    heights.append(min(size.height, max(ceil(usedHeight) + 12, fontSize * 2)))
                } else {
                    heights.append(size.height)
                }
            }
            textPos = end
        }

        if turnPageType == 3 {
            for index in slices.indices {
                guard let metrics = scrollMetrics[index] else { continue }
                var height = metrics.minimumHeight
                if index + 1 < slices.count, let next = scrollMetrics[index + 1],
                   let gap = metrics.nextLineGap {
                    // Match the unbroken paragraph's baseline gap, including font
                    // fallback, line spacing and paragraph spacing. Measuring each
                    // rendered slice also accounts for its own first-line ascent.
                    height = max(height, metrics.lastBaseline + gap - next.firstBaseline)
                }
                heights[index] = height
            }
        }

        return (slices, heights)
    }

    private struct ScrollSliceMetrics {
        let firstBaseline: CGFloat
        let lastBaseline: CGFloat
        let minimumHeight: CGFloat
        let nextLineGap: CGFloat?
    }

    private func scrollSliceMetrics(
        _ slice: MTSKTextSlice, in size: CGSize,
        sourceFramesetter: CTFramesetter, offsets: MTSKHyphenationOffsets, hasNextSlice: Bool
    ) -> ScrollSliceMetrics? {
        // A bounded lookahead fits the following line, even for inline media.
        // Avoid a CGFLOAT_MAX canvas: subtracting its flipped coordinates loses
        // precision. This work runs when paginating, never in scroll callbacks.
        let height = max(1, size.height * 2)
        let path = CGPath(rect: CGRect(x: 0, y: 0, width: size.width, height: height), transform: nil)
        let layout = MTSKHyphenatedLayout(slice.attributedString)
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(layout.text), CFRange(), path, nil)
        let lines = CTFrameGetLines(frame) as! [CTLine]
        guard let last = lines.last,
              CTFrameGetVisibleStringRange(frame).length == layout.text.length else { return nil }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(frame, CFRange(), &origins)
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        CTLineGetTypographicBounds(last, nil, &descent, &leading)
        let lastBaseline = height - origins[origins.count - 1].y

        var nextLineGap: CGFloat?
        if hasNextSlice {
            let sourceFrame = CTFramesetterCreateFrame(sourceFramesetter,
                CFRange(location: offsets.layoutOffset(forSource: slice.sourceUTF16Range.location), length: 0), path, nil)
            let sourceLines = CTFrameGetLines(sourceFrame) as! [CTLine]
            let nextStart = offsets.layoutOffset(forSource: NSMaxRange(slice.sourceUTF16Range))
            if let next = sourceLines.firstIndex(where: {
                CTLineGetStringRange($0).location == nextStart
            }), next > 0 {
                var sourceOrigins = [CGPoint](repeating: .zero, count: sourceLines.count)
                CTFrameGetLineOrigins(sourceFrame, CFRange(), &sourceOrigins)
                nextLineGap = sourceOrigins[next - 1].y - sourceOrigins[next].y
            }
        }
        return ScrollSliceMetrics(firstBaseline: height - origins[0].y,
            lastBaseline: lastBaseline,
            minimumHeight: max(1, ceil(lastBaseline + descent + max(0, leading))),
            nextLineGap: nextLineGap)
    }

    /// 页从段落中间开始时，单独排这一页的 CoreText 会把切片开头当成段首再缩进一次，
    /// 首行变窄后整页重新折行，页底最后一两行被挤出画布（分页量出 148 字、页面只画出 133 字）。
    /// 这里把续段首行的缩进还原成段内行的缩进，使逐页渲染与整章分页的折行一致。
    ///
    /// 页在段落中间结束时，在末字符上标 `continuesAttribute`，渲染时补做末行两端对齐。
    static func pageSlice(of text: NSAttributedString, range: NSRange) -> NSAttributedString {
        let slice = text.attributedSubstring(from: range)
        guard slice.length > 0 else { return slice }
        let source = text.string as NSString
        var mutable: NSMutableAttributedString?

        if range.location > 0, !isParagraphBreak(source.character(at: range.location - 1)),
           let style = slice.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
           style.firstLineHeadIndent != style.headIndent {
            let continuation = style.mutableCopy() as! NSMutableParagraphStyle
            continuation.firstLineHeadIndent = style.headIndent
            let firstParagraph = (slice.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            mutable = NSMutableAttributedString(attributedString: slice)
            mutable?.addAttribute(.paragraphStyle, value: continuation, range: firstParagraph)
        }

        let end = range.location + range.length
        if end < source.length, !isParagraphBreak(source.character(at: end - 1)) {
            if mutable == nil { mutable = NSMutableAttributedString(attributedString: slice) }
            mutable?.addAttribute(MTSKCJKTypesetter.continuesAttribute, value: true,
                                  range: NSRange(location: slice.length - 1, length: 1))
        }
        return mutable ?? slice
    }

    private static func isParagraphBreak(_ char: unichar) -> Bool {
        char == 0x0A || char == 0x0D || char == 0x2029 || char == 0x2028
    }

    static func localSpeechRange(_ speechRange: NSRange, in pageRange: NSRange) -> NSRange? {
        let intersection = NSIntersectionRange(speechRange, pageRange)
        guard intersection.length > 0 else { return nil }
        return NSRange(
            location: intersection.location - pageRange.location,
            length: intersection.length
        )
    }

    // MARK: - 容器代理转发

    public func pageContainer(_ container: MTSKReadPageContainer, didChangeToPageIndex pageIndex: Int, inChapter chapterIndex: Int) {
        pageContainer(container, didChangeToPageIndex: pageIndex, inChapter: chapterIndex, reason: .userNavigation)
    }

    public func pageContainer(
        _ container: MTSKReadPageContainer,
        didChangeToPageIndex pageIndex: Int,
        inChapter chapterIndex: Int,
        reason: ReaderPositionChangeReason
    ) {
        if reason != .repagination {
            repaginationAnchorTextOffset = nil
        }
        self.currentPageIndex = pageIndex
        let chapterChanged = (self.currentChapterIndex != chapterIndex)
        if chapterChanged {
            let leftIndex = currentChapterIndex
            if turnPageType != 3, !currentContentRevision.isEmpty,
               let leftPages = container.adjacentChapterPageModels[leftIndex], !leftPages.isEmpty {
                adjacentChapterPageModels[leftIndex] = leftPages
                adjacentChapterRevisions[leftIndex] = currentContentRevision
                retainedLeftChapterIndex = leftIndex
            }
            self.currentChapterIndex = chapterIndex
            if let candidate = adjacentCandidates.first(where: { $0.chapterIndex == chapterIndex }) {
                self.currentContentTitle = candidate.contentTitle
                self.currentMediaHTML = candidate.cleanContent
                self.currentChapterTitle = ReaderInlineMedia.displayTitle(contentTitle: candidate.contentTitle, chapterTitle: candidate.chapter.title)
                // 与预排同一份呈现文本：原文里的 <img> 标签不能在这里回到正文。
                self.currentText = (candidate.nativeDisplayText ?? candidate.displayContent)
                self.currentContentRevision = candidate.contentRevision
                self.currentChapterID = candidate.nativeChapterID ?? candidate.chapter.id
                self.currentChapterURL = candidate.finalURL ?? candidate.chapter.url
                self.currentSourceID = candidate.sourceID
            }
            if view.bounds.width > 80, view.bounds.height > 120 {
                if shouldDeferAdjacentPagination {
                    pendingAdjacentCandidates = adjacentCandidates
                } else {
                    pendingAdjacentCandidates = nil
                    sliceAdjacentChapters(for: view.bounds.size)
                }
            }
        }
        self.totalPagesCount = container.currentChapterPageModels.count
        let pageText = container.currentVisiblePageVC?.pageModel?.attributedString.string ?? ""
        delegate?.readerHost(
            self,
            didChangePage: pageIndex,
            inChapter: chapterIndex,
            chapterID: currentChapterID,
            chapterURL: currentChapterURL,
            chapterTitle: currentChapterTitle,
            sourceID: currentSourceID,
            totalPages: totalPagesCount,
            pageText: pageText
        )
    }

    public func pageContainerDidRequestPreviousChapter(_ container: MTSKReadPageContainer) {
        delegate?.readerHostRequestPreviousChapter(self)
    }

    public func pageContainerDidBeginUserNavigation(_ container: MTSKReadPageContainer) {
        autoReadNavigation?.session.pause()
        delegate?.readerHostDidBeginUserNavigation(self)
    }

    public func pageContainerDidRequestNextChapter(_ container: MTSKReadPageContainer) {
        delegate?.readerHostRequestNextChapter(self)
    }

    public func pageContainerDidTapCenter(_ container: MTSKReadPageContainer) {
        delegate?.readerHostDidTapCenter(self)
    }

    public func pageContainer(_ container: MTSKReadPageContainer, configureRole selection: ReaderRoleSelection) {
        delegate?.readerHost(self, configureRole: selection)
    }

    public func scrollContainer(_ container: MTSKReadScrollContainer, configureRole selection: ReaderRoleSelection) {
        delegate?.readerHost(self, configureRole: selection)
    }

    public func pageContainer(_ container: MTSKReadPageContainer, didPerformAction context: ReaderSelectionActionContext) {
        delegate?.readerHost(self, didPerformSelectionAction: context)
    }

    public func scrollContainer(_ container: MTSKReadScrollContainer, didPerformAction context: ReaderSelectionActionContext) {
        delegate?.readerHost(self, didPerformSelectionAction: context)
    }

    public func pageContainer(_ container: MTSKReadPageContainer, didSelectText text: String) {
        autoReadNavigation?.session.pause()
        delegate?.readerHost(self, didSelectText: text)
    }

    public func scrollContainerDidTapCenter(_ container: MTSKReadScrollContainer) {
        delegate?.readerHostDidTapCenter(self)
    }

    public func scrollContainerDidBeginUserNavigation(_ container: MTSKReadScrollContainer) {
        repaginationAnchorTextOffset = nil
        autoReadNavigation?.session.pause()
        delegate?.readerHostDidBeginUserNavigation(self)
    }

    public func scrollContainerDidEndScrolling(_ container: MTSKReadScrollContainer) {
        if pendingAdjacentCandidates != nil {
            pendingAdjacentCandidates = nil
            if view.bounds.width > 80, view.bounds.height > 120 {
                sliceAdjacentChapters(for: view.bounds.size)
            }
        }
    }

    public func scrollContainer(_ container: MTSKReadScrollContainer, didProgressChapter chapterIndex: Int, pageIndex: Int) {
        reportScrollProgress(from: container, chapterIndex: chapterIndex, pageIndex: pageIndex, force: false)
    }

    private func reportScrollProgress(
        from container: MTSKReadScrollContainer,
        chapterIndex: Int,
        pageIndex: Int,
        force: Bool
    ) {
        let chapterChanged = (self.currentChapterIndex != chapterIndex)
        let pageChanged = (self.currentPageIndex != pageIndex)
        if !force && (chapterChanged || pageChanged) {
            repaginationAnchorTextOffset = nil
        }
        self.currentPageIndex = pageIndex
        if chapterChanged {
            let previousIndex = self.currentChapterIndex
            if let previousSlice = container.chapters.first(where: { $0.chapterIndex == previousIndex }) {
                adjacentChapterSlices[previousIndex] = previousSlice
                if !previousSlice.contentRevision.isEmpty {
                    adjacentChapterRevisions[previousIndex] = previousSlice.contentRevision
                }
            }
            self.currentChapterIndex = chapterIndex
            if let candidate = adjacentCandidates.first(where: { $0.chapterIndex == chapterIndex }) {
                self.currentContentTitle = candidate.contentTitle
                self.currentMediaHTML = candidate.cleanContent
                self.currentChapterTitle = ReaderInlineMedia.displayTitle(contentTitle: candidate.contentTitle, chapterTitle: candidate.chapter.title)
                self.currentText = (candidate.nativeDisplayText ?? candidate.displayContent)
                self.currentContentRevision = candidate.contentRevision
                self.currentChapterID = candidate.nativeChapterID ?? candidate.chapter.id
                self.currentChapterURL = candidate.finalURL ?? candidate.chapter.url
                self.currentSourceID = candidate.sourceID
            } else if let slice = container.chapters.first(where: { $0.chapterIndex == chapterIndex }) {
                self.currentChapterTitle = slice.chapterTitle
                self.currentChapterID = slice.chapterID
                self.currentChapterURL = slice.chapterURL
                self.currentSourceID = slice.sourceID
                self.currentContentTitle = slice.titleMediaSource
                self.currentContentRevision = slice.contentRevision
                self.currentText = slice.slices.map(\.attributedString.string).joined()
            }
            if view.bounds.width > 80, view.bounds.height > 120 {
                if shouldDeferAdjacentPagination {
                    pendingAdjacentCandidates = adjacentCandidates
                } else {
                    pendingAdjacentCandidates = nil
                    sliceAdjacentChapters(for: view.bounds.size)
                }
            }
        }
        let activeSlice = container.chapters.first(where: { $0.chapterIndex == chapterIndex })
        if let activeSlice {
            self.totalPagesCount = activeSlice.slices.count
        }
        let pageText: String
        if let activeSlice, activeSlice.slices.indices.contains(pageIndex) {
            pageText = activeSlice.slices[pageIndex].attributedString.string
        } else {
            pageText = ""
        }
        guard force || chapterChanged || pageChanged else { return }
        delegate?.readerHost(
            self,
            didChangePage: pageIndex,
            inChapter: chapterIndex,
            chapterID: currentChapterID,
            chapterURL: currentChapterURL,
            chapterTitle: currentChapterTitle,
            sourceID: currentSourceID,
            totalPages: totalPagesCount,
            pageText: pageText
        )
    }

    public func scrollContainerRequestPreviousChapter(_ container: MTSKReadScrollContainer) {
        delegate?.readerHostRequestPreviousChapter(self)
    }

    public func scrollContainerRequestNextChapter(_ container: MTSKReadScrollContainer) {
        delegate?.readerHostRequestNextChapter(self)
    }

    func detachAutoRead() {
        scrollContainer?.stopAutoRead()
        let session = autoReadNavigation?.session
        autoReadNavigation = nil
        if let session {
            DispatchQueue.main.async { session.detach(self) }
        }
    }
}

extension MTSKReaderEngineHostViewController: ReaderAutoReadEngine {
    var autoReadMode: ReaderAutoReadMode { ReaderAutoReadMode(turnPageType: turnPageType) }

    var autoReadPage: MTSKPageViewModel? {
        guard !hasUnpaginatedContent, !isTransitioningViewport else { return nil }
        return pageContainer?.currentVisiblePageVC?.pageModel
    }

    func advanceAutoReadPage() -> Bool {
        guard !isChromeVisible, !hasActiveTextSelection,
              viewIfLoaded?.window?.windowScene?.activationState == .foregroundActive,
              let navigation = autoReadNavigation, let page = pageContainer,
              page.canAdvanceAutomatically else { return false }
        let chapterIndex = page.currentChapterIndex
        if page.hasPreparedAutomaticPage(nextChapterIndex: navigation.nextChapter(chapterIndex)) {
            page.gotoNextPage(animated: pageTurnAnimationEnabled && !UIAccessibility.isReduceMotionEnabled)
        } else {
            navigation.session.reachedBoundary(after: chapterIndex)
        }
        return true
    }

    func startAutoReadScroll(pace: Int) {
        repaginationAnchorTextOffset = nil
        scrollContainer?.startAutoRead(pace: pace)
    }

    func stopAutoReadScroll() {
        guard let scrollContainer, scrollContainer.isAutoReading else { return }
        repaginationAnchorTextOffset = nil
        scrollContainer.stopAutoRead()
        reportAutoReadScrollProgress()
    }

    private func reportAutoReadScrollProgress() {
        guard let scrollContainer else { return }
        reportScrollProgress(from: scrollContainer, chapterIndex: currentChapterIndex,
                             pageIndex: currentPageIndex, force: true)
    }
}

extension MTSKReaderEngineHostViewController: UIGestureRecognizerDelegate {
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === customSwipeGesture {
            guard allowsCustomSwipeGestures,
                  !ReaderInlineMedia.isControlTouch(touch),
                  activeCustomSwipeConfiguration().hasAnyAction else {
                return false
            }
            return true
        }
        guard gestureRecognizer === swipeUpExitGesture else { return true }
        swipeUpExitTouchInBand = false
        // 若用户为「上拉」配置了自定义手势，避免与底部上滑退出重复触发。
        if allowsCustomSwipeGestures, activeCustomSwipeConfiguration().up != .none {
            return false
        }
        guard allowsSwipeUpExit, !ReaderInlineMedia.isControlTouch(touch) else { return false }
        let bottomInset = resolvedViewportInsets.bottom
        swipeUpExitTouchInBand = ReaderSwipeUpExitPolicy.isInStartBand(
            startY: touch.location(in: view).y,
            containerHeight: view.bounds.height,
            bottomSafeInset: bottomInset
        )
        return swipeUpExitTouchInBand
    }

    /// 卷页和左右平移的内部 scroll pan 都可能先认领拖动。
    /// - 底部带内的触摸让翻页 pan 等退出手势判方向；
    /// - 已配置四向自定义拉动手势时，让翻页/滚动 pan 先等自定义拉动手势判定方向（未配置方向会立即失败并放行原翻页）。
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        if gestureRecognizer === customSwipeGesture {
            guard allowsCustomSwipeGestures,
                  activeCustomSwipeConfiguration().hasAnyAction,
                  otherGestureRecognizer is UIPanGestureRecognizer,
                  otherGestureRecognizer !== swipeUpExitGesture,
                  let gestureView = otherGestureRecognizer.view else { return false }
            if let pageView = pageContainer?.view, gestureView.isDescendant(of: pageView) {
                return true
            }
            if let scrollView = scrollContainer?.view, gestureView.isDescendant(of: scrollView) {
                return true
            }
            return false
        }
        guard gestureRecognizer === swipeUpExitGesture,
              allowsSwipeUpExit, swipeUpExitTouchInBand,
              ReaderSwipeUpExitPolicy.supportsTurnPageType(turnPageType),
              otherGestureRecognizer is UIPanGestureRecognizer,
              let pageView = pageContainer?.view,
              let gestureView = otherGestureRecognizer.view else { return false }
        return gestureView.isDescendant(of: pageView)
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === customSwipeGesture,
           let pan = gestureRecognizer as? UIPanGestureRecognizer {
            guard allowsCustomSwipeGestures, !hasActiveTextSelection else { return false }
            let config = activeCustomSwipeConfiguration()
            guard config.hasAnyAction,
                  let direction = ReaderSwipeGesturePolicy.detectedDirection(
                    translation: pan.translation(in: view),
                    velocity: pan.velocity(in: view)
                  ) else { return false }
            return config.action(for: direction) != .none
        }
        guard gestureRecognizer === swipeUpExitGesture,
              let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard allowsSwipeUpExit,
              ReaderSwipeUpExitPolicy.supportsTurnPageType(turnPageType),
              !hasActiveTextSelection else { return false }
        return ReaderSwipeUpExitPolicy.shouldBegin(
            translation: pan.translation(in: view),
            velocity: pan.velocity(in: view)
        )
    }
}
