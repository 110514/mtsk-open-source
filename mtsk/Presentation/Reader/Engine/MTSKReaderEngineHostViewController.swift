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

extension UIColor {
    /// 将 SwiftUI 桥接的动态色（如 `Color.black.opacity(0.86)` 生成的 `UIDynamicProviderColor`）
    /// 转为值语义静态 `UIColor`，避免 `!=` 因指针比对误触发全量重排与 `tableView.reloadData()`。
    func resolvedStaticColor(for traits: UITraitCollection) -> UIColor {
        let resolved = resolvedColor(with: traits)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return UIColor(red: r, green: g, blue: b, alpha: a)
        }
        var w: CGFloat = 0
        if resolved.getWhite(&w, alpha: &a) {
            return UIColor(white: w, alpha: a)
        }
        return UIColor(cgColor: resolved.cgColor)
    }
}

public protocol MTSKReaderEngineHostDelegate: AnyObject {
    @MainActor func readerHost(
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
    @MainActor func readerHost(_ host: MTSKReaderEngineHostViewController, didChangePage pageIndex: Int, inChapter chapterIndex: Int, totalPages: Int, pageText: String)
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
    func readerHost(
        _ host: MTSKReaderEngineHostViewController,
        didUpdateSwipeHint state: ReaderSwipeGestureHintState?
    )
}

public extension MTSKReaderEngineHostDelegate {
    func readerHost(_ host: MTSKReaderEngineHostViewController, configureRole selection: ReaderRoleSelection) {}
    func readerHost(_ host: MTSKReaderEngineHostViewController, didPerformSelectionAction context: ReaderSelectionActionContext) {}
    @MainActor func readerHost(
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

    @MainActor func readerHost(_ host: MTSKReaderEngineHostViewController, didChangePage pageIndex: Int, inChapter chapterIndex: Int, totalPages: Int, pageText: String) {}
    func readerHostDidBeginUserNavigation(_ host: MTSKReaderEngineHostViewController) {}
    func readerHostDidRequestSwipeUpExit(_ host: MTSKReaderEngineHostViewController) {}
    func readerHost(
        _ host: MTSKReaderEngineHostViewController,
        didTriggerSwipeGesture direction: ReaderSwipeDirection,
        action: ReaderSwipeGestureAction
    ) {}
    func readerHost(
        _ host: MTSKReaderEngineHostViewController,
        didUpdateSwipeHint state: ReaderSwipeGestureHintState?
    ) {}
}

public final class MTSKReaderEngineHostViewController: UIViewController, MTSKReadPageContainerDelegate, MTSKReadScrollContainerDelegate {
    public weak var delegate: MTSKReaderEngineHostDelegate?

    public var turnPageType: Int = 0 {
        didSet {
            if oldValue != turnPageType {
                repaginationAnchorTextOffset = nil
                if isViewLoaded {
                    rebuildContainers()
                }
            }
        }
    }

    public var themeBackgroundColor: UIColor = .systemBackground {
        didSet {
            guard oldValue != themeBackgroundColor else { return }
            cachedBackgroundSize = .zero
            cachedBackgroundScale = 0
            cachedBackgroundImage = nil
            updateBackgroundSurface()
        }
    }

    var backgroundTheme: ReaderThemeOption? {
        didSet {
            guard oldValue != backgroundTheme else { return }
            cachedBackgroundSize = .zero
            cachedBackgroundScale = 0
            cachedBackgroundImage = nil
            updateBackgroundSurface()
            let secondary = backgroundTheme.map { UIColor($0.subTextColor).resolvedStaticColor(for: traitCollection) }
            pageContainer?.themeSubTextColor = secondary
            scrollContainer?.themeSubTextColor = secondary
        }
    }
    private let backgroundImageView = UIImageView()
    private var cachedBackgroundSize: CGSize = .zero
    private var cachedBackgroundScale: CGFloat = 0
    private var cachedBackgroundImage: UIImage?

    private func renderedBackgroundImage() -> UIImage? {
        guard let theme = backgroundTheme,
              let image = ReaderAppearanceLibrary.shared.image(for: theme),
              view.bounds.width > 0, view.bounds.height > 0,
              image.size.width > 0, image.size.height > 0 else {
            cachedBackgroundSize = .zero
            cachedBackgroundScale = 0
            cachedBackgroundImage = nil
            return nil
        }
        let size = view.bounds.size
        let rawScale = view.window?.screen.scale ?? traitCollection.displayScale
        let scale = rawScale > 0 ? rawScale : UIScreen.main.scale
        if cachedBackgroundSize == size, cachedBackgroundScale == scale, let cached = cachedBackgroundImage {
            return cached
        }
        let style = theme.backgroundStyle ?? (theme.shouldTileImage ? .tile : .fill)
        let rendered: UIImage?
        switch style {
        case .tile:
            rendered = ReaderAppearanceLibrary.makeTiledBackgroundImage(
                tile: image,
                size: size,
                scale: scale,
                baseColor: themeBackgroundColor
            )
        case .stretch, .fill:
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = true
            rendered = UIGraphicsImageRenderer(size: size, format: format).image { context in
                themeBackgroundColor.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                switch style {
                case .tile:
                    break
                case .stretch:
                    image.draw(in: CGRect(origin: .zero, size: size))
                case .fill:
                    let fillScale = max(size.width / image.size.width, size.height / image.size.height)
                    let width = image.size.width * fillScale, height = image.size.height * fillScale
                    image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
                }
            }
        }
        guard let rendered else {
            cachedBackgroundSize = .zero
            cachedBackgroundScale = 0
            cachedBackgroundImage = nil
            return nil
        }
        cachedBackgroundSize = size
        cachedBackgroundScale = scale
        cachedBackgroundImage = rendered
        return rendered
    }

    private func updateBackgroundSurface() {
        guard isViewLoaded else { return }
        let image = renderedBackgroundImage()
        if view.backgroundColor != themeBackgroundColor { view.backgroundColor = themeBackgroundColor }
        backgroundImageView.image = image
        backgroundImageView.isHidden = (image == nil)
        if pageContainer?.themeBackgroundColor != themeBackgroundColor {
            pageContainer?.themeBackgroundColor = themeBackgroundColor
        }
        if pageContainer?.themeBackgroundImage !== image {
            pageContainer?.themeBackgroundImage = image
        }
        // 连续滚动：背景图画在宿主 backgroundImageView（不随内容滚动）上，滚动容器自身保持透明。
        // 否则 tableView 的背景会跟着 contentOffset 一起滚，且每个 cell 各自从原点重铺，出现接缝。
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

    var paragraphLayers: [String: ReaderParagraphLayer] = [:] {
        didSet {
            guard oldValue != paragraphLayers else { return }
            pageContainer?.paragraphLayers = paragraphLayers
            scrollContainer?.paragraphLayers = paragraphLayers
        }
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
        if backgroundImageView.frame != view.bounds {
            backgroundImageView.frame = view.bounds
        }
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
                    : (pendingInitialTextOffset ?? scrollContainer?.pendingClampedTargetTextOffset ?? currentVisibleSourceUTF16Range?.location)
                let initialLineFraction = hasUnpaginatedContent
                    ? pendingInitialLineOffsetFraction
                    : (pendingInitialLineOffsetFraction ?? scrollContainer?.pendingClampedTargetLineOffsetFraction)
                let initialHeaderOffset = hasUnpaginatedContent
                    ? pendingInitialHeaderOffset
                    : (pendingInitialHeaderOffset ?? scrollContainer?.pendingClampedTargetHeaderOffset)
                repaginateAndReload(
                    for: view.bounds.size,
                    anchorTextOffset: anchor,
                    anchorHeaderOffset: initialHeaderOffset,
                    anchorLineOffsetFraction: initialLineFraction
                )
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

    private func typesettingConfig(for size: CGSize) -> MTSKReaderTypesettingConfig {
        MTSKReaderTypesettingConfig(
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            paragraphSpacing: paragraphSpacing,
            wordSpacing: wordSpacing,
            fontWeight: fontWeight,
            headIndentCharacters: headIndentCharacters,
            alignment: alignment,
            titleStyle: titleStyle,
            typesetStyle: typesetStyle,
            textColor: themeTextColor,
            dialogueHighlight: dialogueHighlight,
            allowsDoubleColumn: isDoubleColumnOnPad,
            turnPageType: turnPageType,
            viewportBounds: CGRect(origin: .zero, size: size),
            safeAreaInsets: resolvedViewportInsets,
            horizontalPadding: horizontalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetInsets: widgetInsets,
            pageInfoVisibility: pageInfoVisibility
        )
    }

    func viewportLayout(for size: CGSize) -> ReaderViewportLayout {
        MTSKReaderTypesettingPipeline.viewportLayout(for: typesettingConfig(for: size))
    }

    public override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        autoReadNavigation?.session.pause()
        let anchor = currentVisibleSourceUTF16Range?.location
        pendingInitialLineOffsetFraction = nil
        pendingInitialHeaderOffset = nil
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
    public var followsSystemReduceMotion: Bool = true {
        didSet {
            guard oldValue != followsSystemReduceMotion else { return }
            pageContainer?.followsSystemReduceMotion = followsSystemReduceMotion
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
            pageContainer?.pageInfoVisibility = pageInfoVisibility
            scrollContainer?.pageInfoVisibility = pageInfoVisibility
            viewIfLoaded?.setNeedsLayout()
        }
    }

    /// 页内挂件位置契约（相对页面边缘的绝对距离）。
    public var widgetInsets = ReaderPageWidgetInsets() {
        didSet {
            guard oldValue != widgetInsets else { return }
            pageContainer?.widgetInsets = widgetInsets
            viewIfLoaded?.setNeedsLayout()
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

    /// 书名：供「书名（每章首页）」页眉/页脚模块使用，随书源切换更新。
    public var bookTitle: String = "" {
        didSet {
            guard oldValue != bookTitle else { return }
            pageContainer?.bookTitle = bookTitle
        }
    }

    // 当前章节数据
    var onInlineAction: ((String, String, String, String) -> Void)?
    var inlineMediaViewFactory: ReaderInlineMediaViewFactory?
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

    func bookmarkPageRange(forChapterID chapterID: String, chapterIndex: Int, pageIndex: Int) -> ReaderPageRange? {
        guard currentChapterIndex == chapterIndex,
              chapterID.isEmpty || currentChapterID.isEmpty || currentChapterID == chapterID else {
            return nil
        }
        let ranges = bookmarkPageRanges
        guard ranges.indices.contains(pageIndex), ranges[pageIndex].length > 0 else { return nil }
        return ranges[pageIndex]
    }

    func bookmarkPageSnapshot(
        forChapterID chapterID: String,
        sourceID: String,
        chapterIndex: Int,
        pageIndex: Int
    ) -> (range: ReaderPageRange, text: String)? {
        guard sourceID.isEmpty || currentSourceID.isEmpty || currentSourceID == sourceID,
              let range = bookmarkPageRange(forChapterID: chapterID, chapterIndex: chapterIndex, pageIndex: pageIndex),
              !currentText.isEmpty,
              range.location < currentText.utf16.count else {
            return nil
        }
        return (range, currentText)
    }

    public var currentVisibleSourceUTF16Range: NSRange? {
        if let offset = scrollContainer?.viewportSample?.textOffset { return NSRange(location: offset, length: 0) }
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
        let titleStyle: MTSKChapterTitleStyle
        let maxTitleUpwardShift: CGFloat
        let chapterHeadingAnchorOffset: CGFloat
        let titleSpacingReferenceHeight: CGFloat
        let textColor: UIColor
        let turnPageType: Int
        let alignment: NSTextAlignment
        let typesetStyle: ReaderTypesetStyle
        let dialogueHighlight: ReaderDialogueHighlightSettings
        let pageInfoVisibility: ReaderPageInfoVisibility
        let widgetInsets: ReaderPageWidgetInsets
    }
    private var adjacentLayoutKey: PageLayoutKey?

    private func pageLayoutKey(for size: CGSize) -> PageLayoutKey {
        let layout = viewportLayout(for: size)
        return PageLayoutKey(size: layout.columnSize,
                             doubleColumn: layout.isDoubleColumn, fontName: fontName, fontSize: fontSize,
                             fontWeight: fontWeight, wordSpacing: wordSpacing,
                             lineSpacing: lineSpacing, paragraphSpacing: paragraphSpacing, headIndent: headIndentCharacters,
                             titleStyle: titleStyle,
                             maxTitleUpwardShift: layout.maxTitleUpwardShift,
                             chapterHeadingAnchorOffset: layout.chapterHeadingAnchorOffset,
                             titleSpacingReferenceHeight: layout.titleSpacingReferenceHeight,
                             textColor: themeTextColor, turnPageType: turnPageType, alignment: alignment,
                             typesetStyle: typesetStyle, dialogueHighlight: dialogueHighlight,
                             pageInfoVisibility: pageInfoVisibility, widgetInsets: widgetInsets)
    }

    var isUserScrolling: Bool {
        scrollContainer?.isActivelyScrolling ?? false
    }

    func hasScrollNeighborsLoaded(around chapterIndex: Int) -> Bool {
        guard turnPageType == 3, let scrollContainer else { return false }
        let chapters = scrollContainer.chapters
        guard chapters.contains(where: { $0.chapterIndex == chapterIndex }) else { return false }
        let neighborWindow = window(around: chapterIndex)
        // 拖动期间容器可能暂留旧目录切片，只有身份匹配才可跳过窗口补载。
        func isLoaded(_ neighbor: ReaderChapterWindow.Neighbor) -> Bool {
            if case .boundary = neighbor { return true }
            return chapters.contains { neighbor.matches($0.chapterIndex, id: $0.chapterID) }
        }
        return isLoaded(neighborWindow.previous) && isLoaded(neighborWindow.next)
    }

    var isRestoringClampedPosition: Bool {
        turnPageType == 3 && (scrollContainer?.isRestoringClampedPosition ?? false)
    }

    var scrollViewportSample: MTSKReadScrollContainer.ViewportSample? {
        turnPageType == 3 ? scrollContainer?.viewportSample : nil
    }

    private var deferredActiveScrollSliceGeneration: UInt64 = 0

    private struct InFlightScrollSliceTask: Sendable {
        let token: UUID
        let cacheKey: String
        let task: Task<Void, Never>
    }

    private var scrollAdjacentSliceTasks: [Int: InFlightScrollSliceTask] = [:]

    private func cancelScrollAdjacentSlicing() {
        for entry in scrollAdjacentSliceTasks.values {
            entry.task.cancel()
        }
        scrollAdjacentSliceTasks.removeAll()
    }

    deinit {
        for entry in scrollAdjacentSliceTasks.values {
            entry.task.cancel()
        }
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
    var chapterWindow: ((Int) -> ReaderChapterWindow)?
    private func window(around index: Int) -> ReaderChapterWindow {
        chapterWindow?(index) ?? .contiguous(around: index, count: totalChapterCount)
    }
    private var pageContainer: MTSKReadPageContainer?
    var slideLoad = ReaderPageTurnPolicy.SlideChapterLoad() {
        didSet { pageContainer?.slideLoad = slideLoad }
    }
    private var scrollContainer: MTSKReadScrollContainer?
    // 每次重新排版换一份缓存。已在后台运行的任务只能写入它捕获的旧实例。
    private var frameCache = MTSKReaderTextFrameCache() {
        didSet {
            pageContainer?.frameCache = frameCache
            scrollContainer?.frameCache = frameCache
        }
    }
    var autoReadNavigation: ReaderAutoReadNavigation?

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = themeBackgroundColor
        backgroundImageView.contentMode = .scaleToFill
        backgroundImageView.isUserInteractionEnabled = false
        backgroundImageView.accessibilityElementsHidden = true
        backgroundImageView.isOpaque = true
        backgroundImageView.frame = view.bounds
        backgroundImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(backgroundImageView, at: 0)
        updateBackgroundSurface()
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
            customSwipeController.isEnabled = allowsCustomSwipeGestures
        }
    }
    /// 当前阅读器支持执行的四向自定义动作集合（本地书籍可排除换源/书签等在线专属动作）。
    public var supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = Set(ReaderSwipeGestureAction.allCases) {
        didSet {
            customSwipeController.supportedActions = supportedCustomSwipeActions
        }
    }
    public var supportedSelectionMenuItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases) {
        didSet {
            pageContainer?.supportedSelectionMenuItems = supportedSelectionMenuItems
            scrollContainer?.supportedSelectionMenuItems = supportedSelectionMenuItems
        }
    }
    private let customSwipeController = ReaderCustomSwipeGestureController(scope: .reader)

    private func setupCustomSwipeGesture() {
        customSwipeController.isEnabled = allowsCustomSwipeGestures
        customSwipeController.supportedActions = supportedCustomSwipeActions
        customSwipeController.shouldReceiveTouch = { [weak self] touch in
            guard let self else { return false }
            return !self.hasActiveTextSelection && !ReaderInlineMedia.isControlTouch(touch)
        }
        customSwipeController.canBegin = { [weak self] in
            self?.hasActiveTextSelection == false
        }
        customSwipeController.shouldRequireFailureOfOther = { [weak self] other in
            guard let self,
                  other !== self.swipeUpExitGesture,
                  let gestureView = other.view else { return false }
            if let pageView = self.pageContainer?.view, gestureView.isDescendant(of: pageView) {
                return true
            }
            if let scrollView = self.scrollContainer?.view, gestureView.isDescendant(of: scrollView) {
                return true
            }
            return false
        }
        customSwipeController.onHintChange = { [weak self] hint in
            guard let self else { return }
            self.delegate?.readerHost(self, didUpdateSwipeHint: hint)
        }
        customSwipeController.onTrigger = { [weak self] direction, action in
            guard let self else { return }
            self.delegate?.readerHost(self, didTriggerSwipeGesture: direction, action: action)
        }
        customSwipeController.attach(to: view)
    }

    @objc private func handleSwipeUpExit(_ gesture: UIPanGestureRecognizer) {
        guard allowsSwipeUpExit else {
            delegate?.readerHost(self, didUpdateSwipeHint: nil)
            return
        }
        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)

        switch gesture.state {
        case .began, .changed:
            delegate?.readerHost(self, didUpdateSwipeHint: ReaderSwipeUpExitPolicy.liveHintState(translation: translation))
        case .ended:
            delegate?.readerHost(self, didUpdateSwipeHint: nil)
            guard ReaderSwipeUpExitPolicy.shouldExit(
                translation: translation,
                velocity: velocity
            ) else { return }
            delegate?.readerHostDidRequestSwipeUpExit(self)
        case .cancelled, .failed:
            delegate?.readerHost(self, didUpdateSwipeHint: nil)
        default:
            break
        }
    }

    /// 选词/拖光标期间，竖向拖动属于选区。
    private var hasActiveTextSelection: Bool {
        pageContainer?.currentVisiblePageVC?.hasTextSelection == true
            || scrollContainer?.hasTextSelection == true
    }

    public func gotoPage(at index: Int, animated: Bool = false) {
        repaginationAnchorTextOffset = nil
        pendingInitialTextOffset = nil
        pendingInitialLineOffsetFraction = nil
        pendingInitialHeaderOffset = nil
        let clampedIndex = totalPagesCount > 0 ? min(max(index, 0), totalPagesCount - 1) : max(index, 0)
        self.currentPageIndex = clampedIndex
        pageContainer?.gotoPage(at: clampedIndex, animated: animated)
        if let scrollContainer {
            scrollContainer.scrollToPage(clampedIndex, animated: animated)
            reportScrollProgress(
                from: scrollContainer,
                chapterIndex: currentChapterIndex,
                pageIndex: clampedIndex,
                force: true
            )
        }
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
            animated: (pageContainer?.motionPolicy.animatesTapAndProgrammatic ?? pageTurnAnimationEnabled) && turnPageType != 1
        )
    }

    private func rebuildContainers() {
        cancelScrollAdjacentSlicing()
        frameCache = MTSKReaderTextFrameCache()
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
            scroll.frameCache = frameCache
            scroll.scrollDelegate = self
            scroll.onAutoReadBoundary = { [weak self] chapterIndex in
                self?.autoReadNavigation?.session.reachedBoundary(after: chapterIndex)
            }
            scroll.onAutoReadSelection = { [weak self] in self?.autoReadNavigation?.session.pause() }
            scroll.onAutoReadProgress = { [weak self] in self?.reportAutoReadScrollProgress() }
            scroll.onInlineAction = { [weak self] action, sourceID, chapterURL, chapterTitle in self?.onInlineAction?(action, sourceID, chapterURL, chapterTitle) }
            scroll.inlineMediaViewFactory = { [weak self] attachment, frame, chapterURL in
                self?.inlineMediaViewFactory?(attachment, frame, chapterURL)
            }
            scroll.themeBackgroundColor = .clear
            scroll.selectionMagnifierBackgroundColor = themeBackgroundColor
            scroll.themeTextColor = themeTextColor
            scroll.themeSubTextColor = backgroundTheme.map { UIColor($0.subTextColor).resolvedStaticColor(for: traitCollection) }
            scroll.speakingColor = speakingColor
            scroll.supportedSelectionMenuItems = supportedSelectionMenuItems
            scroll.fontSize = fontSize
            scroll.fontName = fontName
            scroll.fontWeight = fontWeight
            scroll.titleStyle = titleStyle
            scroll.isChromeVisible = isChromeVisible
            scroll.pageInfoVisibility = pageInfoVisibility
            scroll.paragraphLayers = paragraphLayers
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
            page.frameCache = frameCache
            page.chapterWindow = { [weak self] index in
                self?.window(around: index) ?? .contiguous(around: index, count: 0)
            }
            page.slideLoad = slideLoad
            page.pageTurnAnimationEnabled = pageTurnAnimationEnabled
            page.followsSystemReduceMotion = followsSystemReduceMotion
            page.pageDelegate = self
            page.onInlineAction = { [weak self] action, sourceID, chapterURL, chapterTitle in self?.onInlineAction?(action, sourceID, chapterURL, chapterTitle) }
            page.inlineMediaViewFactory = { [weak self] attachment, frame, chapterURL in
                self?.inlineMediaViewFactory?(attachment, frame, chapterURL)
            }
            page.themeBackgroundColor = themeBackgroundColor
            page.themeBackgroundImage = renderedBackgroundImage()
            page.themeSubTextColor = backgroundTheme.map { UIColor($0.subTextColor).resolvedStaticColor(for: traitCollection) }
            page.themeTextColor = themeTextColor
            page.speakingColor = speakingColor
            page.supportedSelectionMenuItems = supportedSelectionMenuItems
            page.topMargin = topMargin
            page.bottomMargin = bottomMargin
            page.leftMargin = horizontalPadding
            page.rightMargin = horizontalPadding
            page.isChromeVisible = isChromeVisible
            page.pageInfoVisibility = pageInfoVisibility
            page.widgetInsets = widgetInsets
            page.pageInfoSnapshot = pageInfoSnapshot
            page.totalChapterCount = totalChapterCount
            page.bookTitle = bookTitle
            page.paragraphLayers = paragraphLayers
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
    private var pendingInitialLineOffsetFraction: CGFloat?
    private var pendingInitialHeaderOffset: CGFloat?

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
        adjacentCandidates: [ReaderAdjacentChapterPageCandidate] = [],
        initialLineOffsetFraction: Double? = nil,
        initialHeaderOffset: Double? = nil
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
        self.currentPageIndex = max(0, initialPageIndex)
        self.pendingInitialTextOffset = initialTextOffset
        self.pendingInitialLineOffsetFraction = ReaderScrollSublinePosition.sanitizeLineOffsetFraction(initialLineOffsetFraction).map { CGFloat($0) }
        self.pendingInitialHeaderOffset = ReaderScrollSublinePosition.sanitizeChapterHeaderOffset(initialHeaderOffset).map { CGFloat($0) }
        self.repaginationAnchorTextOffset = nil
        self.totalChapterCount = totalChapterCount
        self.adjacentCandidates = adjacentCandidates
        hasUnpaginatedContent = true
        // store 推来了围绕新章的候选，以它为准。
        retainedLeftChapterIndex = nil

        if let pages = cachedTargetPages {
            hasUnpaginatedContent = false
            paginationWasDeferred = false
            currentPageIndex = initialTextOffset.flatMap { Self.pageIndex(forTextOffset: $0, in: pages) }
                ?? max(0, min(initialPageIndex, pages.count - 1))
            pendingInitialTextOffset = nil
            pendingInitialLineOffsetFraction = nil
            pendingInitialHeaderOffset = nil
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

    /// 目录对齐仅更新同一章节的身份/序号元数据（正文与标题均未变化）时，原地同步宿主与子容器，
    /// 避免重新排版和打断当前阅读位置。
    func adoptReconciledChapterIdentity(
        chapterID: String,
        chapterIndex: Int,
        chapterURL: String,
        totalChapterCount: Int
    ) {
        let previousIndex = currentChapterIndex
        let indexChanged = previousIndex != chapterIndex
        currentChapterID = chapterID
        currentChapterIndex = chapterIndex
        currentChapterURL = chapterURL
        self.totalChapterCount = totalChapterCount
        resolvedChapterAnnotationsCache.removeAll()
        if indexChanged {
            cancelScrollAdjacentSlicing()
            adjacentChapterPageModels.removeAll()
            adjacentChapterSlices.removeAll()
            adjacentChapterRevisions.removeAll()
            retainedLeftChapterIndex = nil
        }
        pageContainer?.reconcileCurrentChapterIdentity(
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            chapterURL: chapterURL
        )
        scrollContainer?.reconcileCurrentChapterIdentity(
            from: previousIndex,
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            chapterURL: chapterURL
        )
    }

    func seekToTextOffset(_ offset: Int) {
        repaginationAnchorTextOffset = nil
        pendingInitialTextOffset = max(0, offset)
        pendingInitialLineOffsetFraction = nil
        pendingInitialHeaderOffset = nil
        repaginateAndReload(for: view.bounds.size, anchorTextOffset: max(0, offset))
    }

    func seekToPageIndex(_ pageIndex: Int) {
        repaginationAnchorTextOffset = nil
        pendingInitialTextOffset = nil
        pendingInitialLineOffsetFraction = nil
        pendingInitialHeaderOffset = nil
        let target = max(0, pageIndex)
        let hasRenderedPages = turnPageType == 3
            ? !(scrollContainer?.chapters.isEmpty ?? true)
            : !(pageContainer?.currentChapterPageModels.isEmpty ?? true)
        if hasUnpaginatedContent || paginationWasDeferred || !hasRenderedPages {
            self.currentPageIndex = target
            repaginateAndReload(for: view.bounds.size)
            return
        }
        gotoPage(at: target, animated: false)
    }

    static func pageIndex(forTextOffset offset: Int, in pages: [MTSKPageViewModel]) -> Int? {
        guard !pages.isEmpty else { return nil }
        let clampedOffset = max(0, offset)
        if let exact = pages.firstIndex(where: {
            NSLocationInRange(clampedOffset, $0.sourceUTF16Range)
                || ($0.secondarySourceUTF16Range.map { NSLocationInRange(clampedOffset, $0) } == true)
        }) {
            return exact
        }
        if let next = pages.firstIndex(where: { page in
            let maxEnd = max(
                NSMaxRange(page.sourceUTF16Range),
                page.secondarySourceUTF16Range.map { NSMaxRange($0) } ?? 0
            )
            return clampedOffset < maxEnd
        }) {
            return next
        }
        return pages.count - 1
    }

    static func sliceIndex(forTextOffset offset: Int, in slices: [MTSKTextSlice]) -> Int? {
        guard !slices.isEmpty else { return nil }
        let clampedOffset = max(0, offset)
        if let exact = slices.firstIndex(where: { NSLocationInRange(clampedOffset, $0.sourceUTF16Range) }) {
            return exact
        }
        if let next = slices.firstIndex(where: { clampedOffset < NSMaxRange($0.sourceUTF16Range) }) {
            return next
        }
        return slices.count - 1
    }

    func updateAdjacentCandidates(_ candidates: [ReaderAdjacentChapterPageCandidate]) {
        // 推迟期间被跳过的分页必须在同一批候选再次到达时补做，否则排版编辑结束后相邻章永远没有页面。
        guard self.adjacentCandidates != candidates || adjacentPaginationWasDeferred else { return }
        self.adjacentCandidates = candidates
        guard view.bounds.width > 80, view.bounds.height > 120 else { return }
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
        let resolvedTextColor = textColor.resolvedStaticColor(for: traitCollection)
        let resolvedBackgroundColor = backgroundColor.resolvedStaticColor(for: traitCollection)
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
                      self.themeTextColor != resolvedTextColor ||
                      self.themeBackgroundColor != resolvedBackgroundColor ||
                      self.fontWeight != fontWeight

        guard changed else { return }
        cancelScrollAdjacentSlicing()
        frameCache = MTSKReaderTextFrameCache()

        // Capture the old layout before changing title metrics or reloading cells.
        // A character offset alone cannot distinguish the heading from body line 1.
        // During active auto-read scroll, the viewport keeps advancing within the same
        // slice without user touch callbacks; refresh the anchor from live scroll position.
        if scrollContainer?.isAutoReading == true {
            repaginationAnchorTextOffset = nil
        }
        let sample = scrollContainer?.viewportSample
        let scrollHeaderOffset = sample?.headerOffset
        let scrollTextOffset = repaginationAnchorTextOffset ?? sample?.textOffset ?? pageContainer?.currentVisiblePageVC?.pageModel?.sourceUTF16Range.location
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
        self.themeTextColor = resolvedTextColor
        self.themeBackgroundColor = resolvedBackgroundColor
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
        previousRatio: Double? = nil,
        anchorLineOffsetFraction: CGFloat? = nil
    ) {
        guard canPaginateViewport, containerSize.width > 80, containerSize.height > 120 else {
            paginationWasDeferred = !currentText.isEmpty
            return
        }
        guard !currentText.isEmpty else { return }
        let signpost = ReaderPerformance.begin("Pagination")
        defer { ReaderPerformance.end("Pagination", id: signpost) }

        let anchorTextOffset = anchorTextOffset ?? pendingInitialTextOffset
        let resolvedHeaderOffset = anchorHeaderOffset ?? pendingInitialHeaderOffset
        let resolvedLineFraction = anchorLineOffsetFraction ?? pendingInitialLineOffsetFraction
        cancelScrollAdjacentSlicing()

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
        scrollContainer?.applyTypographyIfNeeded(
            fontSize: fontSize,
            fontName: fontName,
            fontWeight: fontWeight,
            titleStyle: titleStyle,
            viewportLayout: layout
        )

        let attrString = makeAttributedString(from: currentText, html: currentMediaHTML, size: tvSize)

        // 4. 香色闺阁 CoreText 切片算法
        let titleBlock = turnPageType == 3 ? nil : chapterTitleBlock(
            chapterTitle: currentChapterTitle,
            contentTitle: currentContentTitle,
            width: tvSize.width,
            availableHeight: layout.titleSpacingReferenceHeight,
            maxNegativeTopSpacing: layout.maxTitleUpwardShift,
            anchorOffset: layout.chapterHeadingAnchorOffset
        )?
            .fitting(
                body: attrString,
                columnSize: tvSize,
                columnCount: doubleCol ? 2 : 1,
                maxNegativeTopSpacing: layout.maxTitleUpwardShift,
                spacingReferenceHeight: layout.titleSpacingReferenceHeight
            )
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
        pendingInitialLineOffsetFraction = nil
        pendingInitialHeaderOffset = nil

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
               let page = Self.sliceIndex(forTextOffset: offset, in: slices) {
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
                initialHeaderOffset: resolvedHeaderOffset,
                initialLineOffsetFraction: resolvedLineFraction
            )
            if window(around: currentChapterIndex).next == .boundary {
                scrollContainer?.resolvePendingClampedRestoreAtEndOfBookIfVisible()
            }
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
                viewportLayout: layout,
                precomputedSlices: slices,
                precomputedTitleBlock: titleBlock
            )

            if let offset = anchorTextOffset,
               let matchIndex = Self.pageIndex(forTextOffset: offset, in: pageModels) {
                self.currentPageIndex = matchIndex
            } else if let snippet = anchorSnippet, !snippet.isEmpty,
               let matchIndex = pageModels.firstIndex(where: { $0.attributedString.string.contains(snippet) }) {
                self.currentPageIndex = matchIndex
            } else if let previousRatio {
                let newTarget = min(max(0, Int(round(previousRatio * Double(pageModels.count - 1)))), max(0, pageModels.count - 1))
                self.currentPageIndex = newTarget
            } else {
                // 含 Int.max 哨兵（jumpToLast）或过期大序号/负值：钳到有效范围，保证 host 侧
                // 恒为有效下标，否则桥的进度同步会把 host 误判为过期。
                self.currentPageIndex = max(0, min(currentPageIndex, pageModels.count - 1))
            }

            let isFirstLiveRender = requiresAttachedWindow && (pageContainer?.currentChapterPageModels.isEmpty ?? true)
            self.totalPagesCount = pageModels.count
            pageContainer?.setChapterPages(
                models: pageModels,
                chapterIndex: currentChapterIndex,
                initialPageIndex: currentPageIndex,
                animated: false,
                reason: .repagination
            )
            delegate?.readerHost(self, didCompletePaginationWithTotalPages: pageModels.count)
            refreshSpeechPositionAfterPagination()
            if isFirstLiveRender {
                // 首屏先让当前章第一页尽快落屏并撤除加载层，再在下一轮主循环补排邻章。
                adjacentPaginationWasDeferred = !adjacentCandidates.isEmpty
                let scheduledRevision = layoutRevision
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.layoutRevision == scheduledRevision, self.turnPageType != 3 else { return }
                    self.sliceAdjacentChapters(for: self.view.bounds.size)
                }
            } else {
                sliceAdjacentChapters(for: containerSize)
            }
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
        viewportLayout: ReaderViewportLayout,
        precomputedSlices: [MTSKTextSlice]? = nil,
        precomputedTitleBlock: MTSKChapterTitleBlock? = nil
    ) -> [MTSKPageViewModel] {
        let tvSize = viewportLayout.columnSize
        let doubleCol = viewportLayout.isDoubleColumn
        let titleBlockForPaging: MTSKChapterTitleBlock?
        let slices: [MTSKTextSlice]
        if let precomputedSlices {
            slices = precomputedSlices
            titleBlockForPaging = precomputedTitleBlock
        } else {
            let attrString = makeAttributedString(from: text, html: mediaHTML, size: tvSize)
            titleBlockForPaging = turnPageType == 3 ? nil : chapterTitleBlock(
                chapterTitle: chapterTitle,
                contentTitle: contentTitle,
                width: tvSize.width,
                availableHeight: viewportLayout.titleSpacingReferenceHeight,
                maxNegativeTopSpacing: viewportLayout.maxTitleUpwardShift,
                anchorOffset: viewportLayout.chapterHeadingAnchorOffset
            )?
                .fitting(
                    body: attrString,
                    columnSize: tvSize,
                    columnCount: doubleCol ? 2 : 1,
                    maxNegativeTopSpacing: viewportLayout.maxTitleUpwardShift,
                    spacingReferenceHeight: viewportLayout.titleSpacingReferenceHeight
                )
            slices = sliceAttributedString(
                attrString, in: tvSize,
                firstPageReserved: titleBlockForPaging?.height ?? 0,
                firstPageColumnCount: doubleCol ? 2 : 1)
        }
        guard !slices.isEmpty else { return [] }

        return MTSKReaderTypesettingPipeline.makePageModels(
            chapterTitle: chapterTitle,
            contentTitle: contentTitle,
            chapterIndex: chapterIndex,
            chapterID: chapterID,
            chapterURL: chapterURL,
            sourceID: sourceID,
            slices: slices,
            doubleColumn: doubleCol,
            titleBlock: titleBlockForPaging
        )
    }

    private func resolveClampedRestoreAtEndOfBookIfNeeded() {
        guard let scrollContainer,
              scrollContainer.isRestoringClampedPosition,
              window(around: currentChapterIndex).next == .boundary,
              scrollContainer.resolvePendingClampedRestoreAtEndOfBookIfVisible() else { return }
        reportScrollProgress(
            from: scrollContainer,
            chapterIndex: currentChapterIndex,
            pageIndex: currentPageIndex,
            force: true
        )
    }

    static let maxRetainedScrollPrecedingChapters = 10
    static let retainedScrollPrecedingTrimTarget = 4

    static func retainedPrecedingChapters(
        existing: [MTSKReadScrollContainer.ChapterSlice],
        coreOrdered: [MTSKReadScrollContainer.ChapterSlice],
        adjacentCandidates: [ReaderAdjacentChapterPageCandidate],
        limit: Int = maxRetainedScrollPrecedingChapters,
        trimTarget: Int = retainedScrollPrecedingTrimTarget,
        windowProvider: (Int) -> ReaderChapterWindow = { ReaderChapterWindow.contiguous(around: $0, count: $0 + 1) }
    ) -> [MTSKReadScrollContainer.ChapterSlice] {
        guard limit > 0,
              let firstCore = coreOrdered.first,
              existing.contains(where: { $0.chapterIndex == firstCore.chapterIndex && $0.chapterID == firstCore.chapterID }) else {
            return []
        }
        let coreIDs = Set(coreOrdered.map(\.chapterID))
        let coreIndices = Set(coreOrdered.map(\.chapterIndex))
        var existingByIndex: [Int: MTSKReadScrollContainer.ChapterSlice] = [:]
        for slice in existing {
            existingByIndex[slice.chapterIndex] = slice
        }
        var candidatesByIndex: [Int: ReaderAdjacentChapterPageCandidate] = [:]
        for candidate in adjacentCandidates {
            candidatesByIndex[candidate.chapterIndex] = candidate
        }
        var reversedRetained: [MTSKReadScrollContainer.ChapterSlice] = []
        var visitedIndices: Set<Int> = [firstCore.chapterIndex]
        var cursor = firstCore.chapterIndex
        while true {
            let expectedPrevious = windowProvider(cursor).previous
            guard let prevIndex = expectedPrevious.index,
                  prevIndex < cursor,
                  !visitedIndices.contains(prevIndex),
                  !coreIndices.contains(prevIndex),
                  let slice = existingByIndex[prevIndex],
                  !coreIDs.contains(slice.chapterID),
                  expectedPrevious.matches(prevIndex, id: slice.chapterID) else {
                break
            }
            if let candidate = candidatesByIndex[prevIndex] {
                let candidateID = candidate.nativeChapterID ?? candidate.chapter.id
                let candidateTitle = ReaderInlineMedia.displayTitle(
                    contentTitle: candidate.contentTitle,
                    chapterTitle: candidate.chapter.title
                )
                guard !candidate.contentRevision.isEmpty,
                      slice.contentRevision == candidate.contentRevision,
                      slice.chapterID == candidateID,
                      slice.sourceID == candidate.sourceID,
                      slice.chapterTitle == candidateTitle,
                      slice.titleMediaSource == candidate.contentTitle else {
                    break
                }
            }
            reversedRetained.append(slice)
            visitedIndices.insert(prevIndex)
            cursor = prevIndex
        }
        let contiguous = Array(reversedRetained.reversed())
        if contiguous.count <= limit {
            return contiguous
        }
        return Array(contiguous.suffix(max(0, min(trimTarget, limit))))
    }

    private func syncScrollContainerNeighbors() {
        guard let scrollContainer,
              let activeSlice = scrollContainer.chapters.first(where: { $0.chapterIndex == currentChapterIndex }) else { return }
        var coreOrdered: [MTSKReadScrollContainer.ChapterSlice] = []
        let neighbors = window(around: currentChapterIndex)
        func slice(_ neighbor: ReaderChapterWindow.Neighbor) -> MTSKReadScrollContainer.ChapterSlice? {
            guard let index = neighbor.index else { return nil }
            let existing = scrollAdjacentSliceTasks[index] == nil ? nil
                : scrollContainer.chapters.first { $0.chapterIndex == index }
            guard let value = adjacentChapterSlices[index] ?? existing,
                  neighbor.matches(index, id: value.chapterID) else { return nil }
            return value
        }
        if let previous = slice(neighbors.previous) { coreOrdered.append(previous) }
        coreOrdered.append(activeSlice)
        if let next = slice(neighbors.next) { coreOrdered.append(next) }
        let retained = Self.retainedPrecedingChapters(
            existing: scrollContainer.chapters,
            coreOrdered: coreOrdered,
            adjacentCandidates: adjacentCandidates,
            windowProvider: { self.window(around: $0) }
        )
        scrollContainer.syncChapters(retained + coreOrdered, anchorChapterIndex: currentChapterIndex)
    }

    private func sliceAdjacentChapters(for containerSize: CGSize) {
        guard canPaginateViewport, containerSize.width > 80, containerSize.height > 120 else {
            adjacentPaginationWasDeferred = true
            return
        }
        guard !defersAdjacentPagination else {
            adjacentPaginationWasDeferred = true
            cancelScrollAdjacentSlicing()
            pageContainer?.setAdjacentPages([:])
            return
        }
        adjacentPaginationWasDeferred = false
        let signpost = ReaderPerformance.begin("AdjacentPagination")
        defer { ReaderPerformance.end("AdjacentPagination", id: signpost) }
        let layout = pageLayoutKey(for: containerSize)
        if adjacentLayoutKey != layout {
            cancelScrollAdjacentSlicing()
            frameCache = MTSKReaderTextFrameCache()
            adjacentChapterPageModels.removeAll()
            adjacentChapterSlices.removeAll()
            adjacentChapterRevisions.removeAll()
            adjacentLayoutKey = layout
        }
        let neighbors = window(around: currentChapterIndex)
        let viewport = viewportLayout(for: containerSize)
        let tvSize = viewport.columnSize

        if turnPageType == 3 {
            guard !adjacentCandidates.isEmpty || !(scrollContainer?.chapters.count == 1) else {
                cancelScrollAdjacentSlicing()
                return
            }
            for index in Array(scrollAdjacentSliceTasks.keys) {
                guard !neighbors.contains(index) || index == currentChapterIndex else { continue }
                scrollAdjacentSliceTasks.removeValue(forKey: index)?.task.cancel()
            }
            var candidatesByIndex: [Int: ReaderAdjacentChapterPageCandidate] = [:]
            for candidate in adjacentCandidates where neighbors.matchesNeighbor(candidate.chapterIndex, id: candidate.nativeChapterID ?? candidate.chapter.id) {
                candidatesByIndex[candidate.chapterIndex] = candidate
            }
            var slicesByChapter: [Int: MTSKReadScrollContainer.ChapterSlice] = [:]
            if let existingChapters = scrollContainer?.chapters {
                for existing in existingChapters where neighbors.matchesNeighbor(existing.chapterIndex, id: existing.chapterID) {
                    // 仅当 SwiftUI 候选窗口尚未包含该邻居（如刚跨章、150ms 窗口重居中前）时保留已渲染切片；
                    // 若候选窗口已给出该章，必须走下方元数据与 revision 校验，避免净化/繁简/标题变更后残留旧切片。
                    guard candidatesByIndex[existing.chapterIndex] == nil else { continue }
                    slicesByChapter[existing.chapterIndex] = existing
                    if !existing.contentRevision.isEmpty {
                        adjacentChapterRevisions[existing.chapterIndex] = existing.contentRevision
                    }
                }
            }
            let existingByIndex = Dictionary(
                uniqueKeysWithValues: (scrollContainer?.chapters ?? []).map { ($0.chapterIndex, $0) }
            )
            let config = typesettingConfig(for: containerSize)
            for (chapterIndex, candidate) in candidatesByIndex {
                let candidateID = candidate.nativeChapterID ?? candidate.chapter.id
                let candidateTitle = ReaderInlineMedia.displayTitle(contentTitle: candidate.contentTitle, chapterTitle: candidate.chapter.title)
                let existingMatch = [adjacentChapterSlices[chapterIndex], existingByIndex[chapterIndex]]
                    .compactMap { $0 }
                    .first { cached in
                        !candidate.contentRevision.isEmpty
                            && cached.contentRevision == candidate.contentRevision
                            && cached.chapterID == candidateID
                            && cached.sourceID == candidate.sourceID
                            && cached.chapterTitle == candidateTitle
                            && cached.titleMediaSource == candidate.contentTitle
                    }
                if let cached = existingMatch {
                    scrollAdjacentSliceTasks.removeValue(forKey: chapterIndex)?.task.cancel()
                    slicesByChapter[chapterIndex] = cached
                    adjacentChapterRevisions[chapterIndex] = candidate.contentRevision
                    continue
                }
                let sliceCacheKey = "\(candidateID)|\(candidate.sourceID)|\(candidate.contentRevision)|\(candidateTitle)|\(candidate.contentTitle)"
                if let inFlight = scrollAdjacentSliceTasks[chapterIndex],
                   inFlight.cacheKey == sliceCacheKey {
                    continue
                }
                scrollAdjacentSliceTasks.removeValue(forKey: chapterIndex)?.task.cancel()
                let token = UUID()
                let cachedDisplayText = candidate.nativeDisplayText
                let contentRevision = candidate.contentRevision
                let mediaHTML = candidate.cleanContent
                let contentTitle = candidate.contentTitle
                let chapterTitle = candidate.chapter.title
                let chapterID = candidateID
                let chapterURL = candidate.finalURL ?? candidate.chapter.url
                let sourceID = candidate.sourceID
                let frameCache = self.frameCache
                let prewarmBoundary: MTSKReaderTypesettingPipeline.ScrollPrewarmBoundary =
                    chapterIndex < currentChapterIndex ? .trailing : .leading
                let displayScale = view.window?.screen.scale ?? traitCollection.displayScale
                let task = Task.detached(priority: .userInitiated) { [weak self] in
                    let text = cachedDisplayText ?? ContentCleaner.displayTextWithoutImageMarkup(mediaHTML)
                    let result = MTSKReaderTypesettingPipeline.sliceScrollChapter(
                        text: text,
                        mediaHTML: mediaHTML,
                        contentTitle: contentTitle,
                        chapterTitle: chapterTitle,
                        columnSize: tvSize,
                        config: config,
                        prewarmBoundary: prewarmBoundary,
                        frameCache: frameCache,
                        displayScale: displayScale,
                        shouldCancel: { Task.isCancelled }
                    )
                    guard !Task.isCancelled else { return }
                    await MainActor.run { [weak self] in
                        guard let self,
                              !Task.isCancelled,
                              self.turnPageType == 3,
                              self.scrollAdjacentSliceTasks[chapterIndex]?.token == token else { return }
                        self.scrollAdjacentSliceTasks.removeValue(forKey: chapterIndex)
                        if let result, self.window(around: self.currentChapterIndex).matchesNeighbor(chapterIndex, id: chapterID) {
                            self.adjacentChapterSlices[chapterIndex] = MTSKReadScrollContainer.ChapterSlice(
                                chapterIndex: chapterIndex,
                                chapterID: chapterID,
                                chapterTitle: result.displayTitle,
                                slices: result.slices,
                                heights: result.heights,
                                sourceID: sourceID,
                                chapterURL: chapterURL,
                                titleMediaSource: contentTitle,
                                contentRevision: contentRevision,
                                precomputedTitleBlock: result.titleBlock,
                                precomputedTitleWidth: result.titleWidth
                            )
                            self.adjacentChapterRevisions[chapterIndex] = contentRevision
                        } else {
                            self.adjacentChapterSlices.removeValue(forKey: chapterIndex)
                            self.adjacentChapterRevisions.removeValue(forKey: chapterIndex)
                        }
                        self.syncScrollContainerNeighbors()
                        self.resolveClampedRestoreAtEndOfBookIfNeeded()
                    }
                }
                scrollAdjacentSliceTasks[chapterIndex] = InFlightScrollSliceTask(
                    token: token,
                    cacheKey: sliceCacheKey,
                    task: task
                )
            }
            self.adjacentChapterSlices = slicesByChapter
            adjacentChapterRevisions = adjacentChapterRevisions.filter { slicesByChapter[$0.key] != nil }
            syncScrollContainerNeighbors()
            resolveClampedRestoreAtEndOfBookIfNeeded()
            return
        }
        cancelScrollAdjacentSlicing()

        guard !adjacentCandidates.isEmpty else {
            adjacentChapterPageModels.removeAll()
            adjacentChapterRevisions.removeAll()
            pageContainer?.setAdjacentPages([:])
            return
        }

        var pagesByChapter: [Int: [MTSKPageViewModel]] = [:]

        // 只预排紧邻当前章节的前后各一章
        for candidate in adjacentCandidates where neighbors.matchesNeighbor(candidate.chapterIndex, id: candidate.nativeChapterID ?? candidate.chapter.id) {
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
                viewportLayout: viewport
            )
            if !models.isEmpty {
                pagesByChapter[candidate.chapterIndex] = models
                adjacentChapterRevisions[candidate.chapterIndex] = candidate.contentRevision
            }
        }
        if let retained = retainedLeftChapterIndex, pagesByChapter[retained] == nil,
           let pages = adjacentChapterPageModels[retained], let first = pages.first,
           neighbors.matchesNeighbor(retained, id: first.chapterID) {
            pagesByChapter[retained] = pages
        }

        self.adjacentChapterPageModels = pagesByChapter
        adjacentChapterRevisions = adjacentChapterRevisions.filter { pagesByChapter[$0.key] != nil }
        pageContainer?.setAdjacentPages(pagesByChapter)
    }

    private func makeAttributedString(from rawText: String, html: String, size: CGSize) -> NSAttributedString {
        MTSKReaderTypesettingPipeline.makeAttributedString(
            from: rawText,
            html: html,
            columnSize: size,
            config: typesettingConfig(for: view.bounds.size)
        )
    }

    /// 章首大标题块；标题为空或章节标题不可读时返回 nil。
    private func chapterTitleBlock(
        chapterTitle: String,
        contentTitle: String,
        width: CGFloat,
        availableHeight: CGFloat? = nil,
        maxNegativeTopSpacing: CGFloat = 0,
        anchorOffset: CGFloat = 0
    ) -> MTSKChapterTitleBlock? {
        MTSKReaderTypesettingPipeline.chapterTitleBlock(
            chapterTitle: chapterTitle,
            contentTitle: contentTitle,
            width: width,
            availableHeight: availableHeight,
            maxNegativeTopSpacing: maxNegativeTopSpacing,
            anchorOffset: anchorOffset,
            config: typesettingConfig(for: view.bounds.size)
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
        MTSKReaderTypesettingPipeline.slicePages(
            attrString,
            in: size,
            firstPageReserved: firstPageReserved,
            firstPageColumnCount: firstPageColumnCount,
            config: typesettingConfig(for: view.bounds.size)
        )
    }

    static func pageSlice(of text: NSAttributedString, range: NSRange) -> NSAttributedString {
        MTSKReaderTypesettingPipeline.pageSlice(of: text, range: range)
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
                sliceAdjacentChapters(for: view.bounds.size)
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
        // 取消滞后的跨章切片调度，滚动停稳后立刻同步邻章并完成必要预排。
        deferredActiveScrollSliceGeneration &+= 1
        if turnPageType == 3, view.bounds.width > 80, view.bounds.height > 120 {
            sliceAdjacentChapters(for: view.bounds.size)
        } else {
            syncScrollContainerNeighbors()
        }
        guard let settled = container.settledReadingPage() else { return }
        reportScrollProgress(from: container, chapterIndex: settled.chapter, pageIndex: settled.page, force: true)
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
        let previousIndex = self.currentChapterIndex
        if chapterChanged {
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
                if turnPageType == 3, container.isActivelyScrolling {
                    deferredActiveScrollSliceGeneration &+= 1
                    let gen = deferredActiveScrollSliceGeneration
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        guard let self,
                              self.deferredActiveScrollSliceGeneration == gen,
                              self.turnPageType == 3,
                              self.view.bounds.width > 80,
                              self.view.bounds.height > 120 else { return }
                        self.sliceAdjacentChapters(for: self.view.bounds.size)
                    }
                } else {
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
        bindEdgeTap(window(around: currentChapterIndex).previous, in: container)
        delegate?.readerHostRequestPreviousChapter(self)
    }

    public func scrollContainerRequestNextChapter(_ container: MTSKReadScrollContainer) {
        bindEdgeTap(window(around: currentChapterIndex).next, in: container)
        delegate?.readerHostRequestNextChapter(self)
    }

    private func bindEdgeTap(_ neighbor: ReaderChapterWindow.Neighbor, in container: MTSKReadScrollContainer) {
        switch neighbor {
        case .boundary:
            container.cancelEdgeTap()
        case .ready(_, let id), .pending(_, let id):
            if !id.isEmpty { container.bindEdgeTap(sourceID: currentChapterID, targetID: id) }
        }
    }

    func cancelEdgeTap() { scrollContainer?.cancelEdgeTap() }

    func detachAutoRead() {
        cancelEdgeTap()
        cancelScrollAdjacentSlicing()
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
            page.gotoNextPage(animated: page.motionPolicy.animatesTapAndProgrammatic)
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
        guard gestureRecognizer === swipeUpExitGesture else { return true }
        swipeUpExitTouchInBand = false
        // 若用户为「上拉」配置了自定义手势，避免与底部上滑退出重复触发。
        if allowsCustomSwipeGestures, customSwipeController.activeConfiguration().up != .none {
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

    /// 卷页和左右平移的内部 scroll pan 都可能先认领拖动；底部带内的触摸让翻页 pan 等退出手势判方向。
    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        guard gestureRecognizer === swipeUpExitGesture,
              allowsSwipeUpExit, swipeUpExitTouchInBand,
              ReaderSwipeUpExitPolicy.supportsTurnPageType(turnPageType),
              otherGestureRecognizer is UIPanGestureRecognizer,
              let pageView = pageContainer?.view,
              let gestureView = otherGestureRecognizer.view else { return false }
        return gestureView.isDescendant(of: pageView)
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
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
