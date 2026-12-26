//
//  MTSKUIKitReaderBridgeView.swift
//  mtsk
//
//  SwiftUI UIViewControllerRepresentable bridge connecting mtsk ReaderView
//  with the high-performance UIKit reading engine.
//

import SwiftUI
import UIKit

struct MTSKUIKitReaderBridgeView: UIViewControllerRepresentable {
    let bookID: String
    let chapterID: String
    let chapterIndex: Int
    let chapterURL: String
    let chapterSourceID: String
    let bookTitle: String
    let chapterTitle: String
    let text: String
    let contentRevision: String
    let mediaHTML: String
    let contentTitle: String
    let onInlineAction: ((String, String, String, String) -> Void)?
    let paragraphLayer: ReaderParagraphLayer?
    let inlineMediaViewFactory: ReaderInlineMediaViewFactory?
    let adjacentCandidates: [ReaderAdjacentChapterPageCandidate]
    let initialPage: Int
    let initialTextOffset: Int?
    let initialLineOffsetFraction: Double?
    let initialHeaderOffset: Double?
    let navigationRevision: Int
    let jumpToLastPage: Bool
    let onConsumeJumpToLast: () -> Void
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    let turnPageType: Int
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let paragraphSpacing: CGFloat
    let wordSpacing: CGFloat
    let fontName: String
    let fontWeight: Double
    let titleStyle: MTSKChapterTitleStyle
    let alignment: NSTextAlignment
    var viewportInsets: UIEdgeInsets? = nil
    var isViewportReady = true
    let headIndentCharacters: CGFloat
    var typesetStyle: ReaderTypesetStyle = .classic
    var dialogueHighlight = ReaderDialogueHighlightSettings()
    let pageTurnAnimationEnabled: Bool
    var followsSystemReduceMotion: Bool = true
    let isDoubleColumnOnPad: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let topMargin: CGFloat
    let bottomMargin: CGFloat
    let textColor: Color
    let backgroundColor: Color
    var backgroundTheme: ReaderThemeOption? = nil
    let totalChapterCount: Int
    let pageInfoVisibility: ReaderPageInfoVisibility
    let widgetInsets: ReaderPageWidgetInsets
    let pageInfoSnapshot: ReaderPageInfoSnapshot
    let isChromeVisible: Bool
    let speechPosition: ReadAloudSpeechPosition?
    let speechFollowMode: ReaderSpeechFollowMode

    let onPageSelectionChange: (ReaderVisiblePageSelection) -> Void
    let onPageRangesChange: (String, [ReaderPageRange]) -> Void
    let onPaginationComplete: (Int) -> Void
    let onCenterTap: () -> Void
    let onReachLeadingEdge: () -> Void
    let onReachTrailingEdge: () -> Void
    let slideLoad: ReaderPageTurnPolicy.SlideChapterLoad
    let onUserPageNavigation: () -> Void
    let onSelectText: ((String) -> Void)?
    var defersAdjacentPagination: Bool = false
    var allowsSwipeUpExit: Bool = false
    var onSwipeUpExit: () -> Void = {}
    var allowsCustomSwipeGestures: Bool = false
    var supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = Set(ReaderSwipeGestureAction.allCases)
    var supportedSelectionMenuItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases)
    var onCustomSwipeGesture: (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void = { _, _ in }
    var onSwipeHintChange: (ReaderSwipeGestureHintState?) -> Void = { _ in }
    var onReadFromSelection: ((ReaderRoleSelection, String) -> Void)? = nil
    var annotations: [BookAnnotationEntry] = []
    var onSelectionAction: ((ReaderSelectionActionContext, String) -> Void)? = nil
    var viewportReader: ReaderViewportReader? = nil
    var autoReadNavigation: ReaderAutoReadNavigation? = nil

    init(
        bookID: String,
        chapterID: String,
        chapterIndex: Int,
        chapterURL: String,
        chapterSourceID: String,
        bookTitle: String,
        chapterTitle: String,
        text: String,
        contentRevision: String = "",
        adjacentCandidates: [ReaderAdjacentChapterPageCandidate] = [],
        initialPage: Int = 0,
        initialTextOffset: Int? = nil,
        initialLineOffsetFraction: Double? = nil,
        initialHeaderOffset: Double? = nil,
        navigationRevision: Int = 0,
        jumpToLastPage: Bool = false,
        onConsumeJumpToLast: @escaping () -> Void = {},
        currentPage: Binding<Int>,
        totalPages: Binding<Int>,
        turnPageType: Int = 0,
        fontSize: CGFloat = 20,
        lineSpacing: CGFloat = 10,
        paragraphSpacing: CGFloat = 14,
        wordSpacing: CGFloat = 0,
        fontName: String = "",
        fontWeight: Double = 0,
        titleStyle: MTSKChapterTitleStyle = .standard,
        alignment: NSTextAlignment = .left,
        headIndentCharacters: CGFloat = 2,
        typesetStyle: ReaderTypesetStyle = .classic,
        dialogueHighlight: ReaderDialogueHighlightSettings = .init(),
        pageTurnAnimationEnabled: Bool = true,
        followsSystemReduceMotion: Bool = true,
        isDoubleColumnOnPad: Bool = true,
        horizontalPadding: CGFloat = 20,
        verticalPadding: CGFloat = 20,
        topMargin: CGFloat = 40,
        bottomMargin: CGFloat = 40,
        textColor: Color = .primary,
        backgroundColor: Color = Color(uiColor: .systemBackground),
        totalChapterCount: Int = 1,
        pageInfoVisibility: ReaderPageInfoVisibility = ReaderPageInfoVisibility(),
        widgetInsets: ReaderPageWidgetInsets = ReaderPageWidgetInsets(),
        pageInfoSnapshot: ReaderPageInfoSnapshot = ReaderPageInfoSnapshot(clockText: "", batteryLevel: nil),
        isChromeVisible: Bool = false,
        speechPosition: ReadAloudSpeechPosition? = nil,
        speechFollowMode: ReaderSpeechFollowMode = .following,
        onPageSelectionChange: @escaping (ReaderVisiblePageSelection) -> Void,
        onPageRangesChange: @escaping (String, [ReaderPageRange]) -> Void,
        onPaginationComplete: @escaping (Int) -> Void,
        onCenterTap: @escaping () -> Void,
        onReachLeadingEdge: @escaping () -> Void,
        onReachTrailingEdge: @escaping () -> Void,
        slideLoad: ReaderPageTurnPolicy.SlideChapterLoad,
        onUserPageNavigation: @escaping () -> Void = {},
        onSelectText: ((String) -> Void)? = nil,
        mediaHTML: String = "",
        contentTitle: String = "",
        onInlineAction: ((String, String, String, String) -> Void)? = nil,
        paragraphLayer: ReaderParagraphLayer? = nil,
        inlineMediaViewFactory: ReaderInlineMediaViewFactory? = nil,
        backgroundTheme: ReaderThemeOption? = nil,
        viewportInsets: UIEdgeInsets? = nil,
        isViewportReady: Bool = true,
        defersAdjacentPagination: Bool = false,
        allowsSwipeUpExit: Bool = false,
        onSwipeUpExit: @escaping () -> Void = {},
        allowsCustomSwipeGestures: Bool = false,
        supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = Set(ReaderSwipeGestureAction.allCases),
        supportedSelectionMenuItems: Set<ReaderSelectionMenuItem> = Set(ReaderSelectionMenuItem.allCases),
        onCustomSwipeGesture: @escaping (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void = { _, _ in },
        onSwipeHintChange: @escaping (ReaderSwipeGestureHintState?) -> Void = { _ in },
        onReadFromSelection: ((ReaderRoleSelection, String) -> Void)? = nil,
        annotations: [BookAnnotationEntry] = [],
        onSelectionAction: ((ReaderSelectionActionContext, String) -> Void)? = nil,
        viewportReader: ReaderViewportReader? = nil,
        autoReadNavigation: ReaderAutoReadNavigation? = nil
    ) {
        self.bookID = bookID
        self.chapterID = chapterID
        self.chapterIndex = chapterIndex
        self.chapterURL = chapterURL
        self.chapterSourceID = chapterSourceID
        self.bookTitle = bookTitle
        self.chapterTitle = chapterTitle
        self.text = text
        self.contentRevision = contentRevision
        self.mediaHTML = mediaHTML
        self.contentTitle = contentTitle
        self.onInlineAction = onInlineAction
        self.paragraphLayer = paragraphLayer
        self.inlineMediaViewFactory = inlineMediaViewFactory
        self.backgroundTheme = backgroundTheme
        self.adjacentCandidates = adjacentCandidates
        self.navigationRevision = navigationRevision
        self.initialTextOffset = initialTextOffset
        self.initialLineOffsetFraction = initialLineOffsetFraction
        self.initialHeaderOffset = initialHeaderOffset
        self.initialPage = initialPage
        self.jumpToLastPage = jumpToLastPage
        self.onConsumeJumpToLast = onConsumeJumpToLast
        self._currentPage = currentPage
        self._totalPages = totalPages
        self.turnPageType = turnPageType
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.paragraphSpacing = paragraphSpacing
        self.wordSpacing = wordSpacing
        self.fontName = fontName
        self.fontWeight = fontWeight
        self.titleStyle = titleStyle
        self.alignment = alignment
        self.viewportInsets = viewportInsets
        self.isViewportReady = isViewportReady
        self.defersAdjacentPagination = defersAdjacentPagination
        self.headIndentCharacters = headIndentCharacters
        self.typesetStyle = typesetStyle
        self.dialogueHighlight = dialogueHighlight
        self.pageTurnAnimationEnabled = pageTurnAnimationEnabled
        self.followsSystemReduceMotion = followsSystemReduceMotion
        self.isDoubleColumnOnPad = isDoubleColumnOnPad
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.topMargin = topMargin
        self.bottomMargin = bottomMargin
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.totalChapterCount = totalChapterCount
        self.pageInfoVisibility = pageInfoVisibility
        self.widgetInsets = widgetInsets
        self.pageInfoSnapshot = pageInfoSnapshot
        self.isChromeVisible = isChromeVisible
        self.speechPosition = speechPosition
        self.speechFollowMode = speechFollowMode
        self.onPageSelectionChange = onPageSelectionChange
        self.onPageRangesChange = onPageRangesChange
        self.onPaginationComplete = onPaginationComplete
        self.onCenterTap = onCenterTap
        self.onReachLeadingEdge = onReachLeadingEdge
        self.onReachTrailingEdge = onReachTrailingEdge
        self.slideLoad = slideLoad
        self.onUserPageNavigation = onUserPageNavigation
        self.onSelectText = onSelectText
        self.allowsSwipeUpExit = allowsSwipeUpExit
        self.onSwipeUpExit = onSwipeUpExit
        self.allowsCustomSwipeGestures = allowsCustomSwipeGestures
        self.supportedCustomSwipeActions = supportedCustomSwipeActions
        self.supportedSelectionMenuItems = supportedSelectionMenuItems
        self.onCustomSwipeGesture = onCustomSwipeGesture
        self.onSwipeHintChange = onSwipeHintChange
        self.onReadFromSelection = onReadFromSelection
        self.annotations = annotations
        self.onSelectionAction = onSelectionAction
        self.viewportReader = viewportReader
        self.autoReadNavigation = autoReadNavigation
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: MTSKReaderEngineHostViewController, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func makeUIViewController(context: Context) -> MTSKReaderEngineHostViewController {
        let host = MTSKReaderEngineHostViewController()
        host.slideLoad = slideLoad
        viewportReader?.host = host
        viewportReader?.bookID = bookID
        host.delegate = context.coordinator
        context.coordinator.awaitingInitialPageReport = true
        configureHost(host)

        let initial = jumpToLastPage ? Int.max : initialPage
        if jumpToLastPage {
            // 在视图更新过程中直接改 ObservableObject 会触发
            // "Publishing changes from within view updates"，推迟到下一个主线程循环。
            let consume = onConsumeJumpToLast
            DispatchQueue.main.async { consume() }
        }

        host.updateContent(
            text: text,
            contentRevision: contentRevision,
            mediaHTML: mediaHTML,
            contentTitle: contentTitle,
            chapterTitle: chapterTitle,
            chapterIndex: chapterIndex,
            chapterID: chapterID,
            chapterURL: chapterURL,
            sourceID: chapterSourceID,
            initialPageIndex: initial,
            initialTextOffset: jumpToLastPage ? nil : initialTextOffset,
            totalChapterCount: totalChapterCount,
            adjacentCandidates: adjacentCandidates,
            initialLineOffsetFraction: jumpToLastPage ? nil : initialLineOffsetFraction,
            initialHeaderOffset: jumpToLastPage ? nil : initialHeaderOffset
        )
        host.updateSpeechPosition(
            chapterIndex: speechPosition?.chapterIndex ?? chapterIndex,
            range: speechPosition?.range,
            autoFollow: speechFollowMode == .following
        )
        return host
    }

    static func dismantleUIViewController(_ host: MTSKReaderEngineHostViewController, coordinator: Coordinator) {
        host.detachAutoRead()
    }

    func updateUIViewController(_ host: MTSKReaderEngineHostViewController, context: Context) {
        host.slideLoad = slideLoad
        viewportReader?.bookID = bookID
        let pageRequestChanged = context.coordinator.requestedPage != currentPage
        context.coordinator.requestedPage = currentPage
        context.coordinator.parent = self
        host.defersAdjacentPagination = defersAdjacentPagination

        // Widget and safe-area settings affect the viewport and page chrome.
        // Apply them before typography triggers a new current/adjacent chapter slice,
        // and ensure chrome-only style changes (e.g. footer fontSize/fontWeight when
        // footer height stays equal) immediately invalidate page chrome layout.
        let pageInfoChanged = host.pageInfoVisibility != pageInfoVisibility || host.widgetInsets != widgetInsets
        host.pageInfoVisibility = pageInfoVisibility
        host.widgetInsets = widgetInsets
        host.viewportInsets = viewportInsets
        host.isViewportReady = isViewportReady
        host.requiresAttachedWindow = true
        if pageInfoChanged {
            host.viewIfLoaded?.setNeedsLayout()
        }

        let requestedChapter = RequestedChapter(bookID: bookID, chapterID: chapterID, index: chapterIndex)
        let requestedChapterChanged = context.coordinator.requestedChapter != requestedChapter
        let isHostOnChapter = host.currentChapterIndex == chapterIndex && host.currentChapterID == chapterID
        let displayTitle = ReaderInlineMedia.displayTitle(contentTitle: contentTitle, chapterTitle: chapterTitle)
        let hostBodyMatches: Bool
        if !contentRevision.isEmpty, !host.currentContentRevision.isEmpty {
            hostBodyMatches = host.currentContentRevision == contentRevision
        } else {
            hostBodyMatches = host.currentText == text && host.currentMediaHTML == mediaHTML
        }
        // Catalog metadata can change without changing the content revision.
        let hostTitleMatches = host.currentChapterTitle == displayTitle && host.currentContentTitle == contentTitle
        let hostTextMatches = hostBodyMatches && hostTitleMatches
        // When the host has already promoted an adjacent chapter via seamless
        // scroll or page gesture and its content matches, adopt the chapter
        // without calling `updateContent` (which would reset scroll offset).
        if requestedChapterChanged && isHostOnChapter && hostTextMatches {
            context.coordinator.requestedChapter = requestedChapter
        }
        // A cached adjacent chapter still needs to become the displayed one.
        // Conversely, a gesture may advance the host while the store's anchor
        // is unchanged; that must not pull the reader back to the anchor.
        let contentChanged = (context.coordinator.requestedChapter != requestedChapter) ||
            (isHostOnChapter && !hostTextMatches)

        if contentChanged {
            // A corrected title changes first-page height, but must not send a
            // reader back to the initial page. Explicit navigation still wins.
            let preservesTitleAnchor = isHostOnChapter && hostBodyMatches && !hostTitleMatches &&
                !pageRequestChanged && !jumpToLastPage && context.coordinator.navigationRevision == navigationRevision
            let titleAnchor = preservesTitleAnchor ? host.currentVisibleSourceUTF16Range?.location : nil
            let initial = jumpToLastPage ? Int.max : (preservesTitleAnchor ? host.currentPageIndex : initialPage)
            context.coordinator.requestedChapter = requestedChapter
            context.coordinator.presentationGeneration &+= 1
            context.coordinator.awaitingInitialPageReport = true
            context.coordinator.pendingReportedPage = nil
            configureHost(host)
            if jumpToLastPage {
                let consume = onConsumeJumpToLast
                DispatchQueue.main.async { consume() }
            }
            host.updateContent(
                text: text,
                contentRevision: contentRevision,
                mediaHTML: mediaHTML,
                contentTitle: contentTitle,
                chapterTitle: chapterTitle,
                chapterIndex: chapterIndex,
                chapterID: chapterID,
                chapterURL: chapterURL,
                sourceID: chapterSourceID,
                initialPageIndex: initial,
                initialTextOffset: jumpToLastPage ? nil : (titleAnchor ?? initialTextOffset),
                totalChapterCount: totalChapterCount,
                adjacentCandidates: adjacentCandidates,
                initialLineOffsetFraction: (jumpToLastPage || preservesTitleAnchor) ? nil : initialLineOffsetFraction,
                initialHeaderOffset: (jumpToLastPage || preservesTitleAnchor) ? nil : initialHeaderOffset
            )
            // 新内容落版上报是异步的（setViewControllers completion）。在首次
            // 上报到达前，currentPage binding 还是旧值，此时绝不能跑下面的
            // 进度条同步，否则会把刚落定的页（尤其 jumpToLast 的末页）抢回去。
        } else {
            let uiTextColor = UIColor(textColor)
            let uiBgColor = UIColor(backgroundColor)
            let typographyChanged = host.alignment != alignment ||
                                    host.isDoubleColumnOnPad != isDoubleColumnOnPad ||
                                    host.fontSize != fontSize ||
                                    host.lineSpacing != lineSpacing ||
                                    host.paragraphSpacing != paragraphSpacing ||
                                    host.wordSpacing != wordSpacing ||
                                    host.fontName != fontName ||
                                    host.fontWeight != fontWeight ||
                                    host.titleStyle != titleStyle ||
                                    host.headIndentCharacters != headIndentCharacters ||
                                    host.typesetStyle != typesetStyle ||
                                    host.dialogueHighlight != dialogueHighlight ||
                                    host.pageTurnAnimationEnabled != pageTurnAnimationEnabled ||
                                    host.horizontalPadding != horizontalPadding ||
                                    host.topMargin != topMargin ||
                                    host.bottomMargin != bottomMargin ||
                                    host.themeTextColor != uiTextColor ||
                                    host.themeBackgroundColor != uiBgColor ||
                                    host.turnPageType != turnPageType

            if typographyChanged {
                if host.turnPageType != turnPageType {
                    host.turnPageType = turnPageType
                }
                host.isDoubleColumnOnPad = isDoubleColumnOnPad
                host.updateTypography(
                    fontSize: fontSize,
                    lineSpacing: lineSpacing,
                    paragraphSpacing: paragraphSpacing,
                    wordSpacing: wordSpacing,
                    fontName: fontName,
                    headIndentCharacters: headIndentCharacters,
                    horizontalPadding: horizontalPadding,
                    topMargin: topMargin,
                    bottomMargin: bottomMargin,
                    textColor: uiTextColor,
                    backgroundColor: uiBgColor,
                    alignment: alignment,
                    fontWeight: fontWeight,
                    titleStyle: titleStyle,
                    typesetStyle: typesetStyle,
                    dialogueHighlight: dialogueHighlight
                )
            } else if pageRequestChanged,
                      context.coordinator.navigationRevision == navigationRevision,
                      !context.coordinator.awaitingInitialPageReport,
                      context.coordinator.pendingReportedPage == nil,
                      !host.isUserScrolling,
                      (turnPageType != 3 || isChromeVisible),
                      context.coordinator.reportedLayoutRevision == host.layoutRevision,
                      host.currentPageIndex != currentPage {
                // 用户通过底部进度条滑动调整页码。awaitingInitialPageReport 为真
                // 时 binding 是还没追上的旧值，跳过（落版上报到达后自动恢复）。
                let notify = onUserPageNavigation
                DispatchQueue.main.async { notify() }
                host.gotoPage(at: currentPage, animated: false)
            }
            configureHost(host)
        }

        if context.coordinator.navigationRevision != navigationRevision {
            context.coordinator.navigationRevision = navigationRevision
            switch Self.sameChapterNavigationAction(
                contentChanged: contentChanged,
                jumpToLastPage: jumpToLastPage,
                initialPage: initialPage,
                initialTextOffset: initialTextOffset
            ) {
            case .none:
                break
            case .seekTextOffset(let offset):
                context.coordinator.presentationGeneration &+= 1
                context.coordinator.awaitingInitialPageReport = true
                context.coordinator.pendingReportedPage = nil
                host.seekToTextOffset(offset)
            case .seekPageIndex(let pageIndex):
                context.coordinator.presentationGeneration &+= 1
                context.coordinator.awaitingInitialPageReport = true
                context.coordinator.pendingReportedPage = nil
                let previousPage = host.currentPageIndex
                host.seekToPageIndex(pageIndex)
                if host.currentPageIndex == previousPage, host.totalPagesCount > 0 {
                    let completion = onPaginationComplete
                    let total = host.totalPagesCount
                    DispatchQueue.main.async {
                        completion(total)
                    }
                }
            }
        }

        // Keep the target's existing page cache until updateContent has had a
        // chance to promote it. The new window excludes its anchor chapter.
        host.updateAdjacentCandidates(adjacentCandidates)

        host.updateSpeechPosition(
            chapterIndex: speechPosition?.chapterIndex ?? chapterIndex,
            range: speechPosition?.range,
            autoFollow: speechFollowMode == .following
        )
    }

    private func configureHost(_ host: MTSKReaderEngineHostViewController) {
        host.autoReadNavigation = autoReadNavigation
        autoReadNavigation?.session.attach(host)
        host.defersAdjacentPagination = defersAdjacentPagination
        host.backgroundTheme = backgroundTheme
        host.onInlineAction = onInlineAction
        host.paragraphLayer = paragraphLayer
        host.inlineMediaViewFactory = inlineMediaViewFactory
        host.turnPageType = turnPageType
        host.fontSize = fontSize
        host.lineSpacing = lineSpacing
        host.paragraphSpacing = paragraphSpacing
        host.wordSpacing = wordSpacing
        host.fontName = fontName
        host.fontWeight = fontWeight
        host.titleStyle = titleStyle
        host.alignment = alignment
        host.viewportInsets = viewportInsets
        host.isViewportReady = isViewportReady
        host.requiresAttachedWindow = true
        host.headIndentCharacters = headIndentCharacters
        host.typesetStyle = typesetStyle
        host.dialogueHighlight = dialogueHighlight
        host.pageTurnAnimationEnabled = pageTurnAnimationEnabled
        host.followsSystemReduceMotion = followsSystemReduceMotion
        host.isDoubleColumnOnPad = isDoubleColumnOnPad
        host.horizontalPadding = horizontalPadding
        host.verticalPadding = verticalPadding
        host.topMargin = topMargin
        host.bottomMargin = bottomMargin
        host.themeTextColor = UIColor(textColor)
        host.themeBackgroundColor = UIColor(backgroundColor)
        host.isChromeVisible = isChromeVisible
        host.allowsSwipeUpExit = allowsSwipeUpExit
        host.allowsCustomSwipeGestures = allowsCustomSwipeGestures
        host.supportedCustomSwipeActions = supportedCustomSwipeActions
        host.supportedSelectionMenuItems = supportedSelectionMenuItems
        host.pageInfoVisibility = pageInfoVisibility
        host.widgetInsets = widgetInsets
        host.pageInfoSnapshot = pageInfoSnapshot
        host.totalChapterCount = totalChapterCount
        host.bookTitle = bookTitle
        host.speakingColor = UIColor.systemOrange.withAlphaComponent(0.18)
        host.bookAnnotations = annotations
    }

    enum SameChapterNavigationAction: Equatable {
        case none
        case seekTextOffset(Int)
        case seekPageIndex(Int)
    }

    static func sameChapterNavigationAction(
        contentChanged: Bool,
        jumpToLastPage: Bool,
        initialPage: Int,
        initialTextOffset: Int?
    ) -> SameChapterNavigationAction {
        guard !contentChanged, !jumpToLastPage else { return .none }
        if let offset = initialTextOffset {
            return .seekTextOffset(max(0, offset))
        }
        return .seekPageIndex(max(0, initialPage))
    }

    struct RequestedChapter: Equatable {
        let bookID: String
        let chapterID: String
        let index: Int
    }

    final class Coordinator: NSObject, MTSKReaderEngineHostDelegate {
        var parent: MTSKUIKitReaderBridgeView
        var requestedChapter: RequestedChapter
        var navigationRevision: Int
        var presentationGeneration: UInt64 = 0
        var reportedLayoutRevision: UInt64 = 0
        /// 新内容已下发、host 首次落版上报还没到。此时跳过进度条同步，
        /// 否则 binding 里的旧页码会把刚落定的页抢回去。上报到达即清；
        /// 滚动模式没有单页上报，改由 didCompletePagination 清。
        var awaitingInitialPageReport = false
        private var lastLayoutChapter: Int?
        private var lastLayoutRevision: UInt64?

        private func reportRanges(_ host: MTSKReaderEngineHostViewController, force: Bool = false) {
            guard force || lastLayoutChapter != host.currentChapterIndex || lastLayoutRevision != host.layoutRevision else { return }
            let ranges = host.bookmarkPageRanges
            guard !ranges.isEmpty else { return }
            lastLayoutChapter = host.currentChapterIndex
            lastLayoutRevision = host.layoutRevision
            parent.onPageRangesChange(host.currentChapterURL.isEmpty ? parent.chapterURL : host.currentChapterURL, ranges)
        }

        var pendingReportedPage: Int?
        var requestedPage: Int

        init(_ parent: MTSKUIKitReaderBridgeView) {
            self.parent = parent
            requestedPage = parent.currentPage
            navigationRevision = parent.navigationRevision
            requestedChapter = RequestedChapter(bookID: parent.bookID, chapterID: parent.chapterID, index: parent.chapterIndex)
        }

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
            let generation = presentationGeneration
            let layoutRevision = host.layoutRevision
            let reportedBookID = parent.bookID
            let bounds = host.view.bounds
            let sample = host.scrollViewportSample
            let displayedRevision = sample?.contentRevision ?? host.currentContentRevision
            let identity = sample.map { ReaderViewportReader.identity(for: host, bookID: reportedBookID, sample: $0) }
            if let sample {
                guard sample.chapterIndex == chapterIndex, sample.pageIndex == pageIndex, sample.totalPages == totalPages,
                      sample.chapterID.isEmpty || chapterID.isEmpty || sample.chapterID == chapterID else { return }
            }
            let reportedTextOffset = sample?.textOffset ?? host.currentVisibleSourceUTF16Range?.location ?? 0
            let isRestoringClampedPosition = host.isRestoringClampedPosition
            let reportedLineOffsetFraction = isRestoringClampedPosition ? nil : sample?.lineOffsetFraction.map(Double.init)
            let reportedHeaderOffset = isRestoringClampedPosition ? nil : sample?.headerOffset.map(Double.init)
            let isActivelyScrolling = host.isUserScrolling
            pendingReportedPage = pageIndex
            DispatchQueue.main.async {
                guard self.presentationGeneration == generation, host.layoutRevision == layoutRevision,
                      self.parent.bookID == reportedBookID else { return }
                self.reportedLayoutRevision = layoutRevision
                self.awaitingInitialPageReport = false
                self.pendingReportedPage = nil
                // 先认领本次上报为 requestedPage 再回写 binding：updateUIView
                // 靠 requestedPage != currentPage 区分“用户拖进度条”与“上报回声”。
                // 快速连点时容器已乐观推进到下一页动画，若回声到达时还没同步
                // requestedPage，updateUIView 会误判为进度条跳转，把旧页码
                // 以 gotoPage 发回容器排队，动画落地后跳回旧页——进度卡住。
                self.requestedPage = pageIndex
                if self.parent.currentPage != pageIndex {
                    self.parent.currentPage = pageIndex
                }
                if self.parent.totalPages != totalPages {
                    self.parent.totalPages = totalPages
                }

                let location = ReaderPageLocation(
                    pageIndex: pageIndex,
                    totalPages: max(totalPages, 1),
                    paragraphIndex: 0,
                    textOffset: reportedTextOffset,
                    progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: pageIndex, totalPages: max(totalPages, 1)),
                    screenSize: ReaderScreenSize(width: Double(bounds.width), height: Double(bounds.height)),
                    pageText: pageText,
                    lineOffsetFraction: reportedLineOffsetFraction,
                    chapterHeaderOffset: reportedHeaderOffset
                )
                let resolvedChapterID = !chapterID.isEmpty ? chapterID : self.parent.chapterID
                let resolvedChapterURL = !chapterURL.isEmpty ? chapterURL : self.parent.chapterURL
                let resolvedChapterTitle = !chapterTitle.isEmpty ? chapterTitle : self.parent.chapterTitle
                let resolvedSourceID = !sourceID.isEmpty ? sourceID : self.parent.chapterSourceID

                let selection = ReaderVisiblePageSelection(
                    id: ReaderPageID(chapterID: resolvedChapterID, pageIndex: pageIndex),
                    bookID: self.parent.bookID,
                    chapterID: resolvedChapterID,
                    chapterURL: resolvedChapterURL,
                    chapterTitle: resolvedChapterTitle,
                    chapterIndex: chapterIndex,
                    sourceID: resolvedSourceID,
                    pageIndex: pageIndex,
                    totalPages: max(totalPages, 1),
                    location: location,
                    isRestoringClampedPosition: isRestoringClampedPosition,
                    isActivelyScrolling: isActivelyScrolling,
                    displayedRevision: displayedRevision, viewportIdentity: identity
                )
                if !isActivelyScrolling {
                    self.reportRanges(host)
                }
                self.parent.onPageSelectionChange(selection)
                if host.currentChapterIndex == chapterIndex {
                    host.autoReadNavigation?.session.didPresentChapter(
                        chapterIndex,
                        chapterID: resolvedChapterID,
                        in: host
                    )
                }
            }
        }

        func readerHost(
            _ host: MTSKReaderEngineHostViewController,
            didChangePage pageIndex: Int,
            inChapter chapterIndex: Int,
            totalPages: Int,
            pageText: String
        ) {
            readerHost(
                host,
                didChangePage: pageIndex,
                inChapter: chapterIndex,
                chapterID: self.parent.chapterID,
                chapterURL: self.parent.chapterURL,
                chapterTitle: self.parent.chapterTitle,
                sourceID: self.parent.chapterSourceID,
                totalPages: totalPages,
                pageText: pageText
            )
        }

        func readerHost(_ host: MTSKReaderEngineHostViewController, didCompletePaginationWithTotalPages totalPages: Int) {
            let generation = presentationGeneration
            let layoutRevision = host.layoutRevision
            DispatchQueue.main.async {
                guard self.presentationGeneration == generation, host.layoutRevision == layoutRevision else { return }
                // 滚动模式没有单页落版上报，排版完成即视为落定，避免 flag 卡死
                // 导致进度条同步永久关闭。分页模式等 didChangePage 来清。
                if self.parent.turnPageType == 3 {
                    self.awaitingInitialPageReport = false
                    self.reportedLayoutRevision = layoutRevision
                }
                if self.parent.totalPages != totalPages {
                    self.parent.totalPages = totalPages
                }
                self.reportRanges(host, force: true)
                self.parent.onPaginationComplete(totalPages)
            }
        }

        func readerHostRequestPreviousChapter(_ host: MTSKReaderEngineHostViewController) {
            let request = parent.slideLoad.pending
            DispatchQueue.main.async {
                guard request === self.parent.slideLoad.pending else { return }
                self.parent.onReachLeadingEdge()
            }
        }

        func readerHostRequestNextChapter(_ host: MTSKReaderEngineHostViewController) {
            let request = parent.slideLoad.pending
            DispatchQueue.main.async {
                guard request === self.parent.slideLoad.pending else { return }
                self.parent.onReachTrailingEdge()
            }
        }

        func readerHostDidTapCenter(_ host: MTSKReaderEngineHostViewController) {
            DispatchQueue.main.async {
                self.parent.onCenterTap()
            }
        }

        func readerHostDidBeginUserNavigation(_ host: MTSKReaderEngineHostViewController) {
            DispatchQueue.main.async {
                self.parent.onUserPageNavigation()
            }
        }

        func readerHostDidRequestSwipeUpExit(_ host: MTSKReaderEngineHostViewController) {
            DispatchQueue.main.async {
                self.parent.onSwipeUpExit()
            }
        }

        func readerHost(
            _ host: MTSKReaderEngineHostViewController,
            didTriggerSwipeGesture direction: ReaderSwipeDirection,
            action: ReaderSwipeGestureAction
        ) {
            DispatchQueue.main.async {
                self.parent.onCustomSwipeGesture(direction, action)
            }
        }

        func readerHost(
            _ host: MTSKReaderEngineHostViewController,
            didUpdateSwipeHint state: ReaderSwipeGestureHintState?
        ) {
            if Thread.isMainThread {
                self.parent.onSwipeHintChange(state)
            } else {
                DispatchQueue.main.async {
                    self.parent.onSwipeHintChange(state)
                }
            }
        }

        func readerHost(_ host: MTSKReaderEngineHostViewController, configureRole selection: ReaderRoleSelection) {
            let text = host.chapterText(for: selection)
            guard let text, selection.range.location >= 0, selection.range.length > 0,
                  NSMaxRange(selection.range) <= (text as NSString).length,
                  (text as NSString).substring(with: selection.range) == selection.text,
                  host.presentedViewController == nil else { return }
            let onRead = parent.onReadFromSelection
            let screen = SpeechRoleSettingsView(bookID: parent.bookID, chapterText: text, selection: selection,
                onRead: onRead.map { callback in { [weak host] selected in
                    host?.dismiss(animated: true) { callback(selected, text) }
                } })
            host.present(UIHostingController(rootView: screen), animated: true)
        }

        func readerHost(_ host: MTSKReaderEngineHostViewController, didPerformSelectionAction context: ReaderSelectionActionContext) {
            let text = host.chapterText(for: context.selection) ?? host.currentText
            DispatchQueue.main.async {
                self.parent.onSelectionAction?(context, text)
            }
        }

        func readerHost(_ host: MTSKReaderEngineHostViewController, didSelectText text: String) {
            DispatchQueue.main.async {
                self.parent.onSelectText?(text)
            }
        }
    }
}
