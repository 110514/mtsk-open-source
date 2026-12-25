import SwiftUI
import PDFKit
import UniformTypeIdentifiers
import WebKit

struct LocalBookmarkNavigationTarget: Equatable {
    let chapterIndex: Int
    let pageIndex: Int
    let initialTextOffset: Int?

    var restoresTextOffset: Bool {
        initialTextOffset != nil
    }

    static func resolve(
        bookmark: BookmarkEntry,
        chapterIndex: Int,
        chapterText: String? = nil,
        usesOriginalEPUB: Bool
    ) -> LocalBookmarkNavigationTarget {
        let safePage = max(bookmark.pageIndex, 0)
        let resolvedOffset: Int?
        if usesOriginalEPUB || !bookmark.anchor.isResolved {
            resolvedOffset = nil
        } else if let chapterText, !chapterText.isEmpty {
            resolvedOffset = ReaderBookmarkController.textOffset(for: bookmark.anchor, in: chapterText)
                ?? max(bookmark.anchor.utf16Offset, 0)
        } else {
            resolvedOffset = max(bookmark.anchor.utf16Offset, 0)
        }
        return LocalBookmarkNavigationTarget(
            chapterIndex: chapterIndex,
            pageIndex: safePage,
            initialTextOffset: resolvedOffset
        )
    }
}

enum LocalBookFilteredContentResolver {
    private struct LineSpan {
        let nextStart: Int
        let text: String
    }

    static func resolve(
        text: String,
        anchors: [String: Int],
        filter: ReaderContentFilter,
        allowsFilter: Bool,
        deduplicatingLeadingTitle: String? = nil
    ) -> ReaderContentFilter.FilteredTextResult {
        let baseResult: ReaderContentFilter.FilteredTextResult
        if allowsFilter, !text.isEmpty, filter.isActive {
            baseResult = filter.apply(to: text, mappingAnchors: anchors)
        } else {
            baseResult = ReaderContentFilter.FilteredTextResult(text: text, anchors: anchors)
        }
        if let title = deduplicatingLeadingTitle,
           let range = leadingTitleRange(in: baseResult.text, matching: title) {
            return baseResult.removing(utf16Range: range)
        }
        return baseResult
    }

    static func leadingTitleRange(in text: String, matching chapterTitle: String) -> NSRange? {
        let normalizedTitle = normalizedTitleText(chapterTitle)
        guard !normalizedTitle.isEmpty, !text.isEmpty else { return nil }

        let nsText = text as NSString
        var index = 0
        var deleteStart = 0
        var firstLine: LineSpan?

        // 跳过开头的空行与独立成行的插图/附件占位符，定位首个有效文字行。
        while let line = nextLine(in: nsText, from: index) {
            index = line.nextStart
            if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            if isStandaloneAttachmentPlaceholderLine(line.text) {
                deleteStart = line.nextStart
                continue
            }
            firstLine = line
            break
        }

        guard let firstLine, !containsInlineMedia(firstLine.text) else { return nil }

        let matchedEnd: Int
        if normalizedTitleText(firstLine.text) == normalizedTitle {
            matchedEnd = firstLine.nextStart
        } else {
            // 仅跨空白行取第二个有效文字行，避免删除夹在标题两行之间的附件。
            var secondLine: LineSpan?
            var probe = firstLine.nextStart
            while let line = nextLine(in: nsText, from: probe) {
                probe = line.nextStart
                if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }
                secondLine = line
                break
            }
            guard let secondLine,
                  !containsInlineMedia(secondLine.text),
                  normalizedTitleText(firstLine.text + secondLine.text) == normalizedTitle else {
                return nil
            }
            matchedEnd = secondLine.nextStart
        }

        var bodyStart = matchedEnd
        while let line = nextLine(in: nsText, from: bodyStart) {
            if !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return NSRange(location: deleteStart, length: bodyStart - deleteStart)
            }
            bodyStart = line.nextStart
        }
        return nil
    }

    private static func nextLine(in nsText: NSString, from start: Int) -> LineSpan? {
        let totalLength = nsText.length
        guard start < totalLength else { return nil }
        var end = start
        while end < totalLength {
            let unit = nsText.character(at: end)
            if unit == 0x000A || unit == 0x000D { break }
            end += 1
        }
        let text = nsText.substring(with: NSRange(location: start, length: end - start))
        let nextStart = advancePastLineBreak(in: nsText, from: end)
        return LineSpan(nextStart: nextStart, text: text)
    }

    private static func isStandaloneAttachmentPlaceholderLine(_ line: String) -> Bool {
        var hasPlaceholder = false
        for scalar in line.unicodeScalars {
            if scalar.value == 0xFFFC {
                hasPlaceholder = true
            } else if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                return false
            }
        }
        return hasPlaceholder
    }

    private static func containsInlineMedia(_ line: String) -> Bool {
        line.utf16.contains(0xFFFC) || line.range(of: "<img", options: .caseInsensitive) != nil
    }

    private static func normalizedTitleText(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping
            .components(separatedBy: .whitespacesAndNewlines)
            .joined()
            .lowercased()
    }

    private static func advancePastLineBreak(in nsText: NSString, from index: Int) -> Int {
        guard index < nsText.length else { return index }
        let unit = nsText.character(at: index)
        if unit == 0x000D {
            if index + 1 < nsText.length, nsText.character(at: index + 1) == 0x000A {
                return index + 2
            }
            return index + 1
        }
        if unit == 0x000A {
            return index + 1
        }
        return index
    }

    static func anchorOffset(
        forFragment fragment: String,
        in resolved: ReaderContentFilter.FilteredTextResult
    ) -> Int? {
        if let direct = resolved.anchors[fragment] {
            return direct
        }
        if let decoded = fragment.removingPercentEncoding,
           let mapped = resolved.anchors[decoded] {
            return mapped
        }
        return nil
    }

    static func shouldClearTargetPath(
        fragment: String,
        in resolved: ReaderContentFilter.FilteredTextResult,
        visiblePageOffset: Int,
        visiblePageUTF16Length: Int
    ) -> Bool {
        guard let anchor = anchorOffset(forFragment: fragment, in: resolved) else {
            return false
        }
        let span = max(1, visiblePageUTF16Length)
        return visiblePageOffset <= anchor && anchor < visiblePageOffset + span
    }
}

/// 当前是否有本地阅读器以全屏模态覆盖在根视图之上（根视图历史记录与书架卡片两条打开路径都会登记）。
/// 根视图据此让出听书/有声书播放页的 fullScreenCover，改由本地阅读器按全局会话状态呈现。
@MainActor
final class LocalReaderPresentationState: ObservableObject {
    static let shared = LocalReaderPresentationState()
    @Published private(set) var activeCount = 0
    var isActive: Bool { activeCount > 0 }
    private init() {}
    func begin() { activeCount += 1 }
    func end() { activeCount = max(0, activeCount - 1) }
}

struct LocalBookReaderView: View {
    @Environment(\.colorScheme) private var inheritedColorScheme
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme
    @Environment(\.windowMetrics) private var windowMetrics
    let book: LocalBook
    @ObservedObject var library: LocalBookLibrary
    private let epubSpineLayout: EPUBPublicationParser.SpineLayout
    @EnvironmentObject private var container: DependencyContainer
    @StateObject private var speech = LocalBookSpeechController()
    @StateObject private var consentGate = ReaderCloudConsentGate()
    @State private var showsFanjianDialog = false
    /// 本书繁简覆盖值（nil 跟随全局）。`book` 是传入的快照，改动先落这里再写回书库。
    @State private var bookFanjianMode: Int?
    @State private var listeningRequest: SpeechListeningRequest?
    @StateObject private var paging: LocalBookPagingStore
    @AppStorage private var prefersOriginalEPUB: Bool?
    @AppStorage private var pdfDisplayModeRaw: Int
    @State private var textOffset: Int?
    @State private var initialTextOffset: Int?
    @State private var jumpToLastPage = false
    @State private var localBookmarks: [BookmarkEntry] = []
    @State private var loadedLocalBookmarksBookID: String?
    @State private var isWritingLocalBookmark = false
    @State private var localBookmarkRevision = 0
    @State private var isBookmarked = false
    @State private var legacyProgress: Double?
    @State private var followsSpeech = true
    @State private var originalPresented = false
    @State private var tutorialPresented = false
    @State private var showsTapZoneEditor = false
    @State private var showsSelectionMenuEditor = false
    @ObservedObject private var speechSession = ReadAloudSessionStore.shared
    @ObservedObject private var audioBookSession = AudioBookSessionStore.shared
    @ObservedObject private var miniPillDismissal = ListeningMiniPillDismissal.shared
    /// 跟随朗读（对齐在线阅读器 `ReadAloudFollowPolicy`）：上次处理的朗读章节与正在跳转的章节。
    @State private var lastFollowedSpeechChapterIndex: Int?
    @State private var speechFollowTargetChapterIndex: Int?
    @State private var speechFollowTask: Task<Void, Never>?
    @State private var readingSession = ReadingSessionCoordinator(mediaType: .local)
    @State private var isReaderVisible = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.bookCloseAction) private var bookCloseAction
    @Environment(\.scenePhase) private var scenePhase
    @State private var chapter: Int
    @State private var progression: Double
    @StateObject private var preferences = ReaderPreferencesStore()
    @StateObject private var autoReadSession = ReaderAutoReadSession()
    @StateObject private var brightnessController = ReaderBrightnessController()
    @ObservedObject private var appearance = ReaderAppearanceLibrary.shared
    @State private var allowsDialogueHighlight = PremiumGate.current?.allows(.dialogueHighlight) ?? true
    @State private var appearanceManagerMode: ReaderAppearanceManagerMode?
    @State private var wallpaperPaywallFeature: PremiumFeature?
    @State private var wallpaperActionTask: Task<Void, Never>?
    @State private var showsChapterEditor = false
    @State private var showsBookSearch = false
    @State private var bookSearchInitialQuery = ""
    @State private var catalogWasRebuilt = false
    @State private var appearanceMessage: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var barsVisible = false
    /// 面板三段状态统一走共享状态机（`ReaderPanelTransitionState`）：`panel` 是「当前在用的面板」，
    /// `renderedPanel` 是真正挂在视图里的那一个，`isPanelVisible` 驱动进出场过渡。
    /// 下面三个只读别名保持既有调用点不变；状态只在 open/close 里经状态机转换。
    @State private var panelState = ReaderPanelTransitionState<Panel>()
    @State private var catalogSession = ReaderCatalogTransitionSession()
    @State private var isCatalogInteractiveDismissing = false
    private var panel: Panel? { panelState.active }
    private var renderedPanel: Panel? { panelState.rendered }
    private var isPanelVisible: Bool { panelState.isVisible }
    /// 面板钻层导航栈（与在线同一套）：记住来路，返回回上一层，切换带方向动画。
    @State private var panelNavigation = ReaderPanelNavigation<Panel>()
    @State private var panelContentDirection = ReaderPanelNavigation<Panel>.Direction.replace
    @State private var swipeGestureFeedback = ReaderSwipeGestureFeedbackState()
    @State private var catalogReversed = false
    @State private var catalogSegment = 0
    @State private var catalogSearch = ""
    @State private var frozenCatalogChapterID: String?
    @State private var catalogChapters: [ChapterItem] = []
    @State private var catalogChapterIDSet: Set<String> = []
    @State private var localCatalogJumpGeneration = 0
    @State private var activeLocalCatalogJump: LocalCatalogJumpTarget?
    @State private var localCatalogJumpPhase: LocalCatalogJumpOverlayPhase?
    @State private var localCatalogJumpChromeRevealTask: Task<Void, Never>?
    @State private var localCatalogJumpSafetyTask: Task<Void, Never>?
    @State private var lastVisibleLocalChapterIndex: Int?
    @State private var lastVisibleOriginalEPUBReady: LocalEPUBReadySignal?
    @State private var contentFilterRevision = ReaderContentFilterSnapshot.shared.currentRevision
    private struct LocalSelectionFilterDraft: Identifiable {
        let id = UUID()
        let pattern: String
    }
    @State private var selectionFilterDraft: LocalSelectionFilterDraft?
    @State private var navigationRevision = 0
    @State private var slideLoad = ReaderPageTurnPolicy.SlideChapterLoad()
    @State private var visiblePage = 0
    @State private var visiblePageCount = 1
    @State private var currentPageUTF16Length = 1
    private struct LocalTypographyEditorSession: Identifiable {
        let id = UUID()
        let context: ReaderLivePreviewContext
        let anchorChapter: Int
        let anchorTextOffset: Int?
    }

    @State private var typographyEditorSession: LocalTypographyEditorSession?
    private enum Panel: String, Identifiable {
        case contents, settings, fonts, theme, paging, interaction, more, speech

        var id: String { rawValue }

        /// 是否是设置页的子面板（钻进子面板时入栈，返回回上一层）。
        var isSettingsDetail: Bool {
            switch self {
            case .fonts, .theme, .paging, .interaction, .more: return true
            case .contents, .settings, .speech: return false
            }
        }
    }
    @State private var pdf: PDFDocument?
    @State private var pdfOutline: [PDFOutlineRow] = []
    @State private var loadingError: String?
    @State private var webError: String?
    @State private var retryRevision = 0
    @State private var targetPath: String?
    @State private var resourcePath: String?
    @State private var originalResourcePath: String?
    @State private var pendingCatalogResource: String?
    @State private var originalPDFPageIndex: Int?
    @State private var originalTargetPath: String?
    @State private var originalImagePreview: LocalEPUBImageReference?
    @State private var originalImageGallery: [LocalEPUBImageReference] = []
    @State private var originalImageInToolbar: LocalEPUBImageReference?
    @State private var originalFootnote: LocalEPUBFootnote?
    @State private var nativeFootnote: LocalBookPublicationChapter.FootnoteData?
    @State private var pendingNativeFootnote: LocalBookPublicationChapter.FootnoteData?
    @State private var nativeTable: LocalBookPublicationChapter.TableData?
    @State private var nativeMedia: LocalEPUBMediaPresentation?
    @State private var deferredOriginalMediaPath: String?
    @State private var deferredFootnoteLink: String?
    @State private var footnoteFocusRevision = 0
    @State private var originalLinkOrigin: OriginalLinkOrigin?
    @State private var isClosingEPUB = false
    @StateObject private var annotationController = ReaderAnnotationController()
    @State private var readerToast: String?
    /// 进度保存防抖：延时合并写入，快照没变不重复写（与在线 `scheduleProgressSave` 同一节奏）。
    @State private var progressSaveTask: Task<Void, Never>?
    @State private var lastScheduledProgressKey: String?
    /// 本书已保存的听书进度，只影响听书面板的展示（继续听标题、跳到听书进度），启动决策仍以读库为准。
    @State private var speechResumeProgress: ReadAloudProgressEntry?
    /// “跳到听书进度”的异步定位任务；重复点击或离场时取消旧任务。
    @State private var speechJumpTask: Task<Void, Never>?
    /// 本地书独立管理笔记导出的系统文件选择器。
    @State private var annotationExportDocument: ReaderExportDocument?
    @State private var isAnnotationExporterPresented = false

    private struct OriginalLinkOrigin {
        let chapter: Int
        let progression: Double
        let resourcePath: String?
        let textOffset: Int?
    }

    private var annotationBookID: String {
        LocalBookReadAloudSource.bookID(for: book)
    }

    /// 本地阅读器的能力配置，与在线阅读器共用同一套外壳后只在这里区分入口。
    private var capabilities: ReaderCapabilities {
        ReaderCapabilities.local(format: book.format, usesOriginalEPUB: usesOriginalEPUB)
    }

    /// 本地 TXT 和重排 EPUB 使用与在线阅读器相同的书签；PDF、原书排版暂不显示入口。
    private var supportsLocalBookmarks: Bool {
        capabilities.showsBookmarks
    }

    private var usesIsolatedOriginalLayout: Bool {
        usesPDFImageLayout || usesOriginalEPUB
    }
    private var bookAppearanceScope: ReaderBookAppearanceScope? {
        guard !usesIsolatedOriginalLayout else { return nil }
        return .init(bookID: annotationBookID, systemIsDark: effectiveReaderColorScheme == .dark)
    }

    private var effectiveReaderColorScheme: ColorScheme? {
        preferences.sessionAppearanceOverride ?? readerSystemColorScheme
    }

    init(book: LocalBook, library: LocalBookLibrary, epubSpineLayout: EPUBPublicationParser.SpineLayout,
         preloadedPaging: LocalBookPagingStore? = nil,
         initialChapter: Int? = nil, initialChapterPath: String? = nil) {
        self.book = book
        self.library = library
        self.epubSpineLayout = epubSpineLayout
        _prefersOriginalEPUB = AppStorage(book.originalEPUBPreferenceKey)
        _pdfDisplayModeRaw = AppStorage(wrappedValue: LocalPDFDisplayMode.original.rawValue, book.pdfDisplayModePreferenceKey)
        _paging = StateObject(wrappedValue: preloadedPaging ?? LocalBookPagingStore(book: book))
        let epubResume = book.format == .epub ? LocalEPUBResumePosition(book: book, root: Self.contentRoot(for: book, in: library)) : nil
        let offset = epubResume == nil ? book.textOffset : epubResume?.textOffset
        let path = epubResume == nil ? book.lastResourcePath : epubResume?.path
        let progress = epubResume?.progression ?? book.progression
        let chapter = book.format == .pdf ? max(0, book.chapterIndex) : min(max(0, book.chapterIndex), max(0, book.chapters.count - 1))
        let requestedChapter = initialChapter.map {
            book.format == .pdf ? max(0, $0) : min(max(0, $0), max(0, book.chapters.count - 1))
        }
        let startsAtRequestedChapter = requestedChapter != nil
        _pendingCatalogResource = State(initialValue: book.format == .epub && !startsAtRequestedChapter ? initialChapterPath : nil)
        let requestedChapterPath: String? = {
            guard let requestedChapter else { return nil }
            if book.format == .pdf { return "pdf-page-\(requestedChapter)" }
            return book.chapters.indices.contains(requestedChapter) ? book.chapters[requestedChapter].path : nil
        }()
        let requestedPath = initialChapterPath ?? (book.format == .epub ? requestedChapterPath : nil)
        let requestedResourcePath: String? = initialChapterPath ?? requestedChapterPath
        _textOffset = State(initialValue: startsAtRequestedChapter ? 0 : (book.format == .epub ? offset : (offset ?? 0)))
        _initialTextOffset = State(initialValue: startsAtRequestedChapter ? 0 : offset)
        _legacyProgress = State(initialValue: startsAtRequestedChapter ? nil
            : (offset == nil && progress > 0 && book.format != .pdf ? progress : nil))
        _chapter = State(initialValue: requestedChapter ?? epubResume?.chapter ?? chapter)
        _progression = State(initialValue: startsAtRequestedChapter ? 0 : progress)
        _targetPath = State(initialValue: startsAtRequestedChapter ? requestedPath : path)
        _resourcePath = State(initialValue: startsAtRequestedChapter ? requestedResourcePath : path)
        _originalTargetPath = State(initialValue: startsAtRequestedChapter ? requestedPath : epubResume?.path)
        _bookFanjianMode = State(initialValue: book.fanjianMode.flatMap { (0...2).contains($0) ? $0 : nil })
    }
    /// 生效的繁简模式：本书覆盖优先（0…2），否则跟随全局偏好。
    private var effectiveFanjianMode: Int {
        if let bookFanjianMode, (0...2).contains(bookFanjianMode) { return bookFanjianMode }
        return preferences.fanjianMode
    }

    private func setBookFanjianMode(_ mode: Int?) {
        let normalized = mode.flatMap { (0...2).contains($0) ? $0 : nil }
        bookFanjianMode = normalized
        let id = book.id
        Task {
            try? await library.setFanjianMode(id: id, mode: normalized)
        }
    }
    private var usesOriginalEPUB: Bool {
        book.format == .epub && (prefersOriginalEPUB ?? epubSpineLayout.isEntirelyFixed)
    }
    private var pdfDisplayMode: LocalPDFDisplayMode {
        book.format == .pdf ? (LocalPDFDisplayMode(rawValue: pdfDisplayModeRaw) ?? .original) : .original
    }
    private var usesPDFReflow: Bool {
        book.format == .pdf && pdfDisplayMode == .reflow
    }
    private var usesPDFImageLayout: Bool { book.format == .pdf && !usesPDFReflow }
    private var originalEPUBURL: URL? {
        guard let path = originalTargetPath ?? book.chapters[safeLocal: chapter]?.path else { return nil }
        return try? LocalBookFiles.resource(path, in: root)
    }
    private var showsFixedEPUBPage: Bool {
        guard usesOriginalEPUB, let url = originalEPUBURL else { return false }
        return epubSpineLayout[url] == .fixed
    }
    private var usesPageControls: Bool { book.format == .pdf || showsFixedEPUBPage }
    private var chapterCount: Int { book.format == .pdf ? (pdf?.pageCount ?? 0) : book.chapters.count }
    private var root: URL { Self.contentRoot(for: book, in: library) }

    static func contentRoot(for book: LocalBook, in library: LocalBookLibrary) -> URL {
        library.rootURL.appendingPathComponent(book.id, isDirectory: true).appendingPathComponent("contents", isDirectory: true)
    }

    private var theme: ReaderThemeOption {
        appearance.readingTheme(for: preferences, systemScheme: usesPDFImageLayout ? nil : effectiveReaderColorScheme)
    }
    /// 原书 EPUB 模式脱离简洁阅读的主题色与自定义壁纸，日间使用纯净白纸画布保留原书背景，夜间使用中性深色底。
    private var originalEPUBBackgroundUIColor: UIColor {
        theme.isDark ? UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1) : .white
    }
    private var originalEPUBBackgroundColor: Color {
        Color(originalEPUBBackgroundUIColor)
    }
    private func originalEPUBStyle(isFixedLayout: Bool) -> LocalPublicationStyle {
        let ink = theme.isDark ? "rgba(235,235,240,1.0)" : "rgba(28,28,30,1.0)"
        return LocalPublicationStyle(
            css: LocalPublicationStyle.makeCSS(
                ink: ink,
                isDark: theme.isDark,
                preservesPublisherStyles: true,
                isFixedLayout: isFixedLayout
            )
        )
    }
    private func chapterTitle(at index: Int) -> String {
        usesPageControls ? "第 \(index + 1) 页" : (book.chapters[safeLocal: index]?.title ?? book.title)
    }
    private var title: String {
        chapterTitle(at: chapter)
    }
    private var bookProgress: Double {
        // 页数类（PDF / 固定版式 EPUB）沿用原来的「页码 / (总页数-1)」。
        if usesPageControls { return Double(chapter) / Double(max(chapterCount - 1, 1)) }
        // 其余用与书架同一份「章序 + 章内进度」算法，保证页脚与书架显示同一个百分比。
        // 章序取阅读器的实时状态，而不是书上已存的值。
        return book.wholeBookProgress(chapterCount: max(chapterCount, 0), chapterProgression: progression, chapter: chapter)
    }
    @State private var viewportSafeAreaInsets = EdgeInsets()
    @State private var hasMeasuredViewport = false

    private var readerViewport: some View {
        GeometryReader { geometry in
            let safeTop = geometry.safeAreaInsets.top
            let safeBottom = geometry.safeAreaInsets.bottom
            let chromeVisible = barsVisible && renderedPanel != .contents
            let floatingVisible = barsVisible && panel == nil
            let topBarHeight = safeTop + ReadingChromeStyle.topBarHeight
            let bottomLayout = ReaderBottomBarLayout()
            let bottomBarHeight = safeBottom + bottomLayout.height
            let showsProgress = !panelState.retractsProgressRow
            ZStack {
                if usesOriginalEPUB {
                    originalEPUBBackgroundColor.ignoresSafeArea()
                    originalEPUBContent
                } else {
                    theme.fallbackBackgroundColor.ignoresSafeArea()
                    ReaderThemeTextureView(theme: theme).ignoresSafeArea()
                    // The native engine applies its own viewport insets.
                    readerContent.ignoresSafeArea()
                }
                if !usesOriginalEPUB && preferences.turnPageType == 3 && !barsVisible && panel == nil {
                    TimelineView(.everyMinute) { context in
                        let chapterPageText = usesPageControls
                            ? ReaderPageInfoText.chapterPage(pageIndex: chapter, totalPages: max(chapterCount, 1))
                            : ReaderPageInfoText.chapterPage(pageIndex: visiblePage, totalPages: max(visiblePageCount, 1))
                        let bookProgressText = String(format: "%.1f%%", min(max(bookProgress, 0), 1) * 100)
                        let snapshot = ReaderPageInfoSnapshot(
                            clockText: ReaderPageInfoText.clock(context.date),
                            batteryLevel: UIDevice.current.batteryLevel >= 0 ? UIDevice.current.batteryLevel : nil
                        )
                        ReaderScrollPageInfoOverlay(
                            chapterTitle: title,
                            chapterPageText: chapterPageText,
                            bookProgressText: bookProgressText,
                            visibility: preferences.pageInfoVisibility,
                            widgetInsets: preferences.widgetInsets,
                            snapshot: snapshot,
                            safeAreaInsets: UIEdgeInsets(
                                top: viewportSafeAreaInsets.top,
                                left: viewportSafeAreaInsets.leading,
                                bottom: viewportSafeAreaInsets.bottom,
                                right: viewportSafeAreaInsets.trailing
                            ),
                            fontSize: CGFloat(preferences.fontSize),
                            textColor: theme.subTextColor,
                            chapterProgressText: ReaderPageInfoText.chapterProgress(
                                pageIndex: usesPageControls ? chapter : visiblePage,
                                totalPages: max(usesPageControls ? chapterCount : visiblePageCount, 1)
                            ),
                            bookTitle: book.title,
                            isChapterFirstPage: (usesPageControls ? chapter : visiblePage) == 0
                        )
                    }
                }
                if barsVisible && panel == nil {
                    TextReaderChromeSurface(
                        allowsRightSwipeExit: !isClosingEPUB,
                        onHideChrome: { setBars(false) },
                        onSwipeHintChange: updateSwipeGestureHint,
                        onExitReader: handleChromeRightSwipeExit
                    )
                }
                if !usesOriginalEPUB && !barsVisible && panel == nil {
                    ReaderAutoReadControls(session: autoReadSession, onStart: startAutoRead)
                        .padding(.bottom, localDynamicFooterClearance(viewportWidth: geometry.size.width, safeBottom: safeBottom))
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                VStack(spacing: 0) {
                    topBar.padding(.leading, geometry.safeAreaInsets.leading)
                        .padding(.trailing, geometry.safeAreaInsets.trailing).padding(.top, safeTop).background(ReadingChromeStyle.background)
                        .offset(y: chromeVisible || reduceMotion ? 0 : -topBarHeight)
                        .opacity(chromeVisible ? 1 : 0)
                        .animation(AppMotion.panel(reduceMotion: reduceMotion), value: chromeVisible)
                    Spacer()
                    ReaderBottomControls(
                        layout: bottomLayout,
                        stepper: readerChapterStepper,
                        items: bottomBarItems,
                        animation: AppMotion.panel(reduceMotion: reduceMotion),
                        showsProgress: showsProgress
                    )
                    .padding(.leading, geometry.safeAreaInsets.leading)
                    .padding(.trailing, geometry.safeAreaInsets.trailing)
                    .padding(.bottom, safeBottom)
                    .readerBottomBarBackground(bottomLayout, safeBottomInset: safeBottom)
                    .offset(y: chromeVisible || reduceMotion ? 0 : bottomBarHeight)
                    .opacity(chromeVisible ? 1 : 0)
                    .animation(AppMotion.panel(reduceMotion: reduceMotion), value: chromeVisible)
                }.ignoresSafeArea()
                .allowsHitTesting(chromeVisible)
                .accessibilityHidden(!chromeVisible)
                .zIndex(20)
                ReaderFloatingActionColumn(items: localFloatingActions)
                    .padding(.trailing, AppSpacing.compact)
                    .padding(.bottom, bottomLayout.height + 18)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .readerFloatingColumnTransition(isVisible: floatingVisible, reduceMotion: reduceMotion)
                    .zIndex(9)
                if speechSession.isMiniPillVisible, panel == nil, capabilities.showsReadAloud,
                   speechSession.readAloudBookID == annotationBookID {
                    ReaderReturnToSpeechCapsule(
                        widgetInsets: preferences.widgetInsets,
                        visibility: preferences.pageInfoVisibility,
                        onReturn: { returnToSpeechPosition() },
                        onListenFromHere: { chooseListeningMode(fromCurrentChapter: true) },
                        returnAccessibilityIdentifier: "local.reader.speech.returnToSpeech",
                        listenAccessibilityIdentifier: "local.reader.speech.listenFromPage"
                    )
                }
                if usesOriginalEPUB && originalLinkOrigin != nil && panel == nil {
                    ReaderFloatingCircleButton(systemImage: "arrow.uturn.backward", accessibilityLabel: "返回原处",
                        action: returnFromOriginalLink)
                        .accessibilityIdentifier("local.reader.original.return")
                        .padding(.leading, AppSpacing.compact)
                        .padding(.bottom, floatingVisible ? bottomLayout.height + 18 : AppSpacing.standard)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
                Group {
                    if let jumpPhase = localCatalogJumpPhase, panel == nil {
                        LocalCatalogJumpLoadingPage(
                            phase: jumpPhase,
                            theme: theme,
                            textColor: usesOriginalEPUB ? (theme.isDark ? Color(white: 0.85) : Color(white: 0.25)) : theme.subTextColor,
                            backgroundColor: usesOriginalEPUB ? originalEPUBBackgroundColor : theme.fallbackBackgroundColor,
                            onCancel: cancelLocalCatalogJumpByUser,
                            onRetry: retryLocalCatalogJump,
                            onBackToCatalog: returnToCatalogFromLocalJumpFailure
                        )
                        .transition(.asymmetric(insertion: .identity, removal: .opacity))
                    }
                }
                .animation(
                    reduceMotion ? .easeOut(duration: 0.08) : .easeOut(duration: 0.13),
                    value: localCatalogJumpPhase != nil && panel == nil
                )
                .zIndex(15)
                if let renderedPanel {
                    if renderedPanel == .contents {
                        ReaderCatalogSwipeDismissContainer(
                            session: $catalogSession,
                            isInteractiveDismissing: $isCatalogInteractiveDismissing,
                            isGesturePaused: isCatalogGesturePaused,
                            paperColor: theme.fallbackBackgroundColor,
                            onInteractiveDismissCommit: { _ in
                                commitInteractiveCatalogDismissToReading()
                            },
                            onExitCompleted: completeCatalogExitFromAnimator
                        ) {
                            catalog
                                .environmentObject(container)
                                .environment(\.colorScheme, theme.isDark ? .dark : .light)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .environment(\.colorScheme, theme.isDark ? .dark : .light)
                        .zIndex(25)
                    } else {
                        // 蒙层与卡片分两层（与在线一致）：蒙层复用 ReaderDimmedBackdrop 负责变暗和点按关闭，卡片走共用外壳滑出。
                        Group {
                            ReaderDimmedBackdrop(
                                isVisible: isPanelVisible,
                                opacity: 0.25,
                                onTap: { closePanel() }
                            )
                        }
                        .animation(AppMotion.panel(reduceMotion: reduceMotion), value: isPanelVisible)
                        .zIndex(7)
                        settingsPanelShell(renderedPanel, geometry: geometry)
                            .environment(\.colorScheme, theme.isDark ? .dark : .light)
                            .zIndex(8)
                    }
                }
                ReaderSwipeGestureHintOverlay(
                    hint: swipeGestureFeedback.hint,
                    context: currentSwipeActionContext,
                    topInset: safeTop,
                    isDarkTheme: theme.isDark,
                    onThresholdHaptic: {
                        swipeGestureFeedback.recordThresholdHaptic()
                    }
                )
            }
        }
    }

    private var readerWithLifecycle: some View {
        readerViewport
            .environment(\.colorScheme, AppSkinBehavior.active.readerFollowsThemeColorScheme ? (theme.isDark ? .dark : .light) : inheritedColorScheme)
            .overlay { listeningOverlay }
        .readerSystemStatusBar(
            followsSystemAppearance: preferences.autoDarkMode && !usesPDFImageLayout,
            isFullPlayerPresented: speechSession.isFullPlayerPresented,
            menuVisible: barsVisible || panel != nil,
            backgroundColor: theme.fallbackBackgroundColor
        )
        .readerPersistentOverlaysHidden(preferences.autoHideHomeIndicator && !barsVisible && panel == nil)
        .appToast(message: readerToast, bottomPadding: 36)
        .task(id: bookAppearanceScope) { preferences.bindBookAppearance(to: bookAppearanceScope) }
        .onChangeCompat(of: usesPDFImageLayout) { isPDFOriginal in
            if isPDFOriginal {
                preferences.clearSessionAppearanceOverride()
            }
        }
        .onChangeCompat(of: readerSystemColorScheme) { _ in
            preferences.clearSessionAppearanceOverride()
        }
        .onAppear {
            ReaderLongPressSelectionPreference.migrateLegacyTrialKeyIfNeeded()
            UIDevice.current.isBatteryMonitoringEnabled = true
            isReaderVisible = true
            brightnessController.activate(scenePhase: scenePhase)
            LocalReaderPresentationState.shared.begin()
            syncLocalReadingSession()
        }
        .onChangeCompat(of: book.id) { _ in
            slideLoad.pending = nil
            syncLocalReadingSession()
        }
        .onChangeCompat(of: loadingError) { error in
            if error != nil { slideLoad.pending = nil }
            syncLocalReadingSession()
        }
        .onChangeCompat(of: webError) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: paging.error) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: isCurrentNativeContentReady) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: usesOriginalEPUB) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: isClosingEPUB) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: typographyEditorSession != nil) { _ in syncLocalReadingSession() }
        .readerAutoReadLifecycle(
            session: autoReadSession,
            keepScreenOn: preferences.keepScreenOn,
            turnPageType: preferences.turnPageType,
            isSuspended: typographyEditorSession != nil
        )
        .onAppear {
            reloadCatalogChapters()
            if let path = pendingCatalogResource {
                pendingCatalogResource = nil
                _ = openBookResource(path)
            }
        }
        .task(id: book.id) {
            await annotationController.load(bookID: annotationBookID, repository: container.bookAnnotationRepository)
            await loadLocalBookmarks()
        }
        .onChangeCompat(of: chapter) { _ in
            syncLocalBookmarkStatus()
        }
        .onChangeCompat(of: visiblePage) { _ in
            syncLocalBookmarkStatus()
        }
        .onChangeCompat(of: panel == .contents) { isCatalogOpen in
            if isCatalogOpen && book.format != .pdf {
                Task { await loadLocalBookmarks() }
            }
        }
        .onChangeCompat(of: pdf != nil) { _ in
            reloadCatalogChapters()
            syncLocalReadingSession()
        }
        .onChangeCompat(of: loadingError) { message in
            if let message { handleLocalCatalogJumpErrorIfNeeded(message) }
        }
        .onChangeCompat(of: paging.error) { message in
            if let message { handleLocalCatalogJumpErrorIfNeeded(message) }
        }
        .onChangeCompat(of: webError) { message in
            if let message { handleLocalCatalogJumpErrorIfNeeded(message) }
        }
        .task(id: retryRevision) {
            guard book.format == .pdf else { return }
            let url = LocalBookFiles.directory(book.id).appendingPathComponent("original.pdf")
            let document = await Task.detached(priority: .userInitiated) { PDFDocument(url: url) }.value
            if let document, !document.isLocked, document.pageCount > 0 {
                pdf = document
                pdfOutline = Self.outlineRows(document)
                chapter = min(chapter, document.pageCount - 1)
            } else { loadingError = "PDF 无法打开，请重新导入。" }
            syncLocalReadingSession()
        }
        .task(id: "\(chapter):\(chapterCount):\(retryRevision):\(effectiveFanjianMode):\(navigationRevision):\(usesOriginalEPUB):\(pdfDisplayModeRaw)") {
            guard !usesOriginalEPUB, chapterCount > 0 else { return }
            let index = chapter, revision = navigationRevision, target = targetPath
            await paging.load(
                index: index,
                count: chapterCount,
                transform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original,
                pdfDisplayMode: pdfDisplayMode
            )
            syncLocalReadingSession()
            guard book.format != .epub, !Task.isCancelled, chapter == index, navigationRevision == revision, targetPath == target,
                  let target, let url = try? LocalBookFiles.resource(target, in: root), let fragment = url.fragment,
                  let chapterContent = paging.chapters[index],
                  let offset = chapterContent.anchors[fragment] ?? fragment.removingPercentEncoding.flatMap({ chapterContent.anchors[$0] }),
                  initialTextOffset != offset else { return }
            initialTextOffset = offset; textOffset = offset; navigationRevision += 1
        }
        .modifier(ReaderSafeAreaObserver(insets: $viewportSafeAreaInsets, hasMeasured: $hasMeasuredViewport))
        .onChangeCompat(of: speechSession.activeSpeechPosition) { position in
            handleSpeechPositionChange(position)
        }
    }

    private var readerWithContentSheets: some View {
        readerWithLifecycle
            .alert("字体与背景", isPresented: Binding(get: { appearanceMessage != nil }, set: { if !$0 { appearanceMessage = nil } })) {
            Button("确定", role: .cancel) { appearanceMessage = nil }
        } message: { Text(appearanceMessage ?? "") }
        .premiumPaywallSheet(feature: $wallpaperPaywallFeature)
        .sheet(item: $appearanceManagerMode) { mode in
            ReaderAppearanceManager(fontName: $preferences.fontName, themeIndex: $preferences.themeIndex,
                                    mode: mode)
                .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showsChapterEditor) {
            LocalTXTChapterEditor(book: book, library: library) {
                catalogWasRebuilt = true
                dismiss()
            }
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showsBookSearch, onDismiss: { bookSearchInitialQuery = "" }) {
            let searchReader = LocalBookPublicationReader(
                book: book,
                directoryURL: library.rootURL.appendingPathComponent(book.id, isDirectory: true)
            )
            let transform = ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
            let bookFilter = ReaderContentFilterSnapshot.shared.snapshot.filter.forBook(localFilterBookScope)
            let chapters = book.chapters
            ReaderBookSearchSheet(
                requests: {
                    chapters.enumerated().map { index, chapter in
                        let item = ChapterItem(
                            sourceID: "local",
                            title: chapter.title,
                            url: chapter.path,
                            bookUrl: book.id,
                            index: index
                        )
                        return BookExportChapterRequest(chapter: item, nextChapterURL: nil, bookContext: [:])
                    }
                },
                searchChapter: { request, term in
                    let rawText = try await searchReader.chapter(at: request.chapter.index, transform: transform).text
                    let resolved = filteredLocalContent(
                        text: rawText,
                        anchors: [:],
                        chapterIndex: request.chapter.index,
                        filter: bookFilter
                    )
                    return ReaderBookSearchMatch.make(
                        chapter: request.chapter,
                        in: resolved.text,
                        for: term,
                        mapOffset: { resolved.sourceOffset(forDisplayOffset: $0) }
                    )
                },
                onSelect: { match in
                    showsBookSearch = false
                    enterSpeechBrowsing()
                    goToChapter(match.chapter.index, offset: match.utf16Offset ?? 0)
                },
                initialQuery: bookSearchInitialQuery
            )
            .id("\(book.id)|\(bookSearchInitialQuery)")
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $originalPresented, onDismiss: { originalResourcePath = nil; originalPDFPageIndex = nil; webError = nil }) {
            CompatibleNavigationRoot {
                if #available(iOS 16.0, *) {
                    originalContent
                        .navigationTitle(originalSheetTitle).navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { originalPresented = false }
                            }
                            if book.format != .pdf, !usesOriginalEPUB, chapterCount > 0 {
                                ToolbarItemGroup(placement: .bottomBar) {
                                    Button {
                                        stepOriginalChapter(-1)
                                    } label: {
                                        Label("上一章", systemImage: "chevron.left")
                                    }
                                    .disabled(originalResourcePath == nil && chapter <= 0)
                                    .accessibilityIdentifier("local.original.prevChapter")

                                    Spacer()
                                    Text(originalResourcePath == nil ? "\(chapter + 1) / \(chapterCount)" : "原书浏览")
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()

                                    Button {
                                        stepOriginalChapter(1)
                                    } label: {
                                        Label("下一章", systemImage: "chevron.right")
                                    }
                                    .disabled(originalResourcePath == nil && chapter >= chapterCount - 1)
                                    .accessibilityIdentifier("local.original.nextChapter")
                                }
                            }
                        }
                } else {
                    originalContent
                        .navigationTitle(originalSheetTitle).navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { originalPresented = false }
                            }
                            ToolbarItemGroup(placement: .bottomBar) {
                                if book.format != .pdf, !usesOriginalEPUB, chapterCount > 0 {
                                    Button {
                                        stepOriginalChapter(-1)
                                    } label: {
                                        Label("上一章", systemImage: "chevron.left")
                                    }
                                    .disabled(originalResourcePath == nil && chapter <= 0)
                                    .accessibilityIdentifier("local.original.prevChapter")

                                    Spacer()
                                    Text(originalResourcePath == nil ? "\(chapter + 1) / \(chapterCount)" : "原书浏览")
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    Spacer()

                                    Button {
                                        stepOriginalChapter(1)
                                    } label: {
                                        Label("下一章", systemImage: "chevron.right")
                                    }
                                    .disabled(originalResourcePath == nil && chapter >= chapterCount - 1)
                                    .accessibilityIdentifier("local.original.nextChapter")
                                }
                            }
                        }
                }
            }
        }
        .sheet(item: $originalFootnote, onDismiss: finishOriginalFootnote) { footnote in
            LocalEPUBFootnoteSheet(
                footnote: footnote,
                root: root,
                style: originalEPUBStyle(isFixedLayout: false),
                background: originalEPUBBackgroundColor,
                onClose: { originalFootnote = nil },
                onOpenLink: { path in
                    deferredFootnoteLink = path
                    originalFootnote = nil
                }
            )
        }
        .task(id: pendingNativeFootnote) {
            guard let note = pendingNativeFootnote else { return }
            let revision = navigationRevision
            let resolved = await paging.resolveFootnote(note)
            guard !Task.isCancelled, pendingNativeFootnote == note else { return }
            pendingNativeFootnote = nil
            guard navigationRevision == revision, !usesOriginalEPUB else { return }
            if let resolved { nativeFootnote = resolved }
            else { followOriginalLink(note.targetPath) }
        }
        .sheet(item: $nativeFootnote, onDismiss: finishOriginalFootnote) { footnote in
            CompatibleNavigationRoot {
                ScrollView {
                    Text(footnote.body ?? "")
                        .appFont(size: 16)
                        .lineSpacing(6)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(20)
                }
                .navigationTitle(footnote.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        if footnote.canNavigate {
                            Button("跳转原处") {
                                deferredFootnoteLink = footnote.targetPath
                                nativeFootnote = nil
                            }
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("关闭") { nativeFootnote = nil }
                            .accessibilityIdentifier("local.reader.footnote.close")
                    }
                }
            }
        }
        .sheet(item: $nativeTable) { table in
            LocalEPUBTableSheet(table: table)
        }
        .sheet(item: $nativeMedia, onDismiss: {
            if let path = deferredOriginalMediaPath {
                deferredOriginalMediaPath = nil
                openOriginalPage(path: path)
            } else {
                LocalEPUBPlaybackController.shared.endFullscreen()
            }
        }) { item in
            LocalEPUBMediaSheet(presentation: item) {
                deferredOriginalMediaPath = item.chapterPath
                nativeMedia = nil
            }
        }
        .fullScreenCover(item: $originalImagePreview, onDismiss: { originalImageGallery = [] }) { image in
            LocalEPUBImagePreview(image: image, gallery: originalImageGallery, background: theme.fallbackBackgroundColor)
        }
        .onChangeCompat(of: navigationRevision) { _ in originalImageInToolbar = nil }
        .onChangeCompat(of: paging.error) { error in
            if error != nil { slideLoad.pending = nil }
        }
        .alert("翻页区域", isPresented: $tutorialPresented) {
            Button("知道了", role: .cancel) {}
        } message: { Text("轻触中间显示工具栏，展开时可点左上角返回或直接右滑退出。正文四向滑动可在「设置 → 交互」中自定义。") }
        .sheet(isPresented: $showsTapZoneEditor) {
            ReaderTapZoneEditor(
                onBackToInteraction: {
                    showsTapZoneEditor = false
                    open(.interaction)
                }
            )
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(item: $selectionFilterDraft) { draft in
            ReaderFilterRuleEditorSheet(
                initialRule: nil,
                currentBook: localFilterBookScope,
                prefilledPattern: draft.pattern,
                defaultToCurrentBook: true
            ) { rule in
                let saved = ReaderContentFilterStore.shared.update { config in
                    config.rules.insert(rule, at: 0)
                }
                if saved {
                    contentFilterRevision = ReaderContentFilterSnapshot.shared.currentRevision
                    showReaderToast("已添加净化规则")
                } else {
                    showReaderToast("规则数量已达上限")
                }
            }
        }
        .sheet(isPresented: $showsSelectionMenuEditor) {
            CompatibleNavigationRoot {
                ReaderSelectionMenuEditorView(
                    showsDoneButton: true,
                    supportedItems: supportedLocalSelectionMenuItems,
                    onBackToInteraction: {
                        showsSelectionMenuEditor = false
                        open(.interaction)
                    }
                )
            }
        }
    }

    var body: some View {
        readerWithContentSheets
        .onDisappear {
            LocalEPUBPlaybackController.shared.stop()
            // 全屏排版编辑器弹出时会触发底层阅读页的 onDisappear，此时暂停计时但不终止阅读态或取消任务（自动阅读已在 openTypographyEditor 中暂停）。
            guard typographyEditorSession == nil else {
                readingSession.pause()
                return
            }
            isReaderVisible = false
            LocalReaderPresentationState.shared.end()
            readingSession.end()
            autoReadSession.end()
            cancelLocalCatalogJump()
            catalogSession.invalidate()
            isCatalogInteractiveDismissing = false
            wallpaperActionTask?.cancel()
            if !isClosingEPUB { save() }
            // 离开阅读器不取消尚未完成的起播：与在线阅读器一致，后台继续由全局听书胶囊接管。
            speechJumpTask?.cancel()
            speechJumpTask = nil
            speechFollowTask?.cancel()
            speechFollowTask = nil
            speechFollowTargetChapterIndex = nil
            if originalImagePreview == nil && !speechSession.isFullPlayerPresented && !audioBookSession.isFullPlayerPresented {
                brightnessController.deactivate()
            }
        }
        .onReceive(PremiumGate.observedAccess(for: .dialogueHighlight)) { allowsDialogueHighlight = $0 }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            readingSession.pause()
        }
        .onChangeCompat(of: scenePhase) { phase in
            brightnessController.handleScenePhaseChange(phase)
            if phase != .active {
                save()
            }
            syncLocalReadingSession(phase: phase)
        }
        .alert("书籍页面无法打开", isPresented: Binding(get: { webError != nil && !originalPresented }, set: { if !$0 { webError = nil } })) {
            Button("确定", role: .cancel) { webError = nil }
        } message: { Text(webError ?? "") }
        .overlay {
            if let choice = speech.positionChoice {
                ReadAloudPositionChoiceCard(choice: choice,
                    onResume: {
                        speech.positionChoice = nil
                        if choice.resumesPausedSession { speechSession.resume() }
                        else { startListening(useStored: true) }
                    },
                    onFromReading: { speech.positionChoice = nil; startListening(fromCurrentChapter: true) },
                    onCancel: { speech.positionChoice = nil })
                .zIndex(45)
                .transition(.opacity)
            }
        }
        // 播放页状态统一由全局会话持有（与在线阅读器一致）：根视图在本地阅读器覆盖期间让出 cover，
        // 本地阅读器自己按 readAloudSession.isFullPlayerPresented 呈现，深链/实时活动也能正常打开。
        .fullScreenCover(isPresented: $speechSession.isFullPlayerPresented) {
            AudioBookPlayerModalView(sessionStore: speechSession).environmentObject(container)
        }
        .fullScreenCover(isPresented: $audioBookSession.isFullPlayerPresented) {
            if let activeAudioVM = audioBookSession.activeViewModel {
                CompatibleNavigationRoot {
                    AudioBookPlayerView(viewModel: activeAudioVM)
                }
                .environmentObject(container)
            }
        }
        // 与在线阅读器一致：位置选择卡出现时先把读到的进度写入面板展示缓存。
        .onChangeCompat(of: speech.positionChoice) { choice in
            if let choice { speechResumeProgress = choice.resume }
        }
        // 听书进度在后台推进/暂停/停止后，面板展示（“继续听 · 第 N 章”“跳到听书进度”）要跟着数据库走，
        // 与在线一致：先等在途保存落盘再读库刷新。
        .onChangeCompat(of: speechSession.isPlaying) { _ in
            Task {
                await speechSession.flushReadAloudProgress()
                await refreshSpeechResumeProgress()
            }
        }
        .onChangeCompat(of: speechSession.currentChapterIndex) { _ in
            Task {
                await speechSession.flushReadAloudProgress()
                await refreshSpeechResumeProgress()
            }
        }
        // 起播读库失败等轻提示走 toast（与在线阅读器一致），不弹窗。
        .onChangeCompat(of: speech.noticeMessage) { message in
            guard let message else { return }
            speech.noticeMessage = nil
            showReaderToast(message)
        }
        .background(
            Color.clear
                .sheet(item: $typographyEditorSession) { editor in
                    ReaderUnifiedTypographyEditorView(
                        preferences: preferences,
                        presetStore: .shared,
                        appearance: appearance,
                        previewContext: editor.context,
                        forceStandardScope: false,
                        bookID: annotationBookID,
                        allowsDialogueHighlight: allowsDialogueHighlight,
                        showDialogueHighlight: true,
                        onDidCommit: { _ in
                            if chapter == editor.anchorChapter {
                                initialTextOffset = editor.anchorTextOffset
                                textOffset = editor.anchorTextOffset
                                navigationRevision += 1
                            }
                        },
                        onDidCancel: {}
                    )
                }
        )
        .listeningSetup($listeningRequest)
        .sheet(isPresented: $speech.needsConfiguration) {
            CompatibleNavigationRoot { TTSConfigSettingsView() }
                .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(item: $consentGate.pendingProfile, onDismiss: { consentGate.presentationDidDismiss() }) { profile in
            CloudTTSConsentView(profile: profile) { consentGate.approve() }
                .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showsFanjianDialog) {
            let selectedMode = ChineseConversionMode(rawValue: bookFanjianMode ?? -1) ?? .followGlobal
            let globalTitle = ReaderChineseConversionMode(rawValue: preferences.fanjianMode)?.title ?? String(localized: "保持原文")
            ReaderActionChoiceSheet(
                title: "繁简转换（仅当前书）",
                options: ChineseConversionMode.allCases.map { mode in
                    ReaderActionChoiceOption(
                        id: "fanjian.\(mode.rawValue)",
                        title: mode.title,
                        subtitle: mode == .followGlobal ? "当前全局：\(globalTitle)" : nil,
                        isSelected: selectedMode == mode,
                        accessibilityIdentifier: "reader.fanjian.mode.\(mode.rawValue)",
                        action: {
                            showsFanjianDialog = false
                            setBookFanjianMode(mode == .followGlobal ? nil : mode.rawValue)
                        }
                    )
                },
                onCancel: { showsFanjianDialog = false }
            )
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .fileExporter(
            isPresented: $isAnnotationExporterPresented,
            document: annotationExportDocument,
            contentType: annotationExportDocument?.contentType ?? .plainText,
            defaultFilename: annotationExportDocument?.suggestedFilename ?? "reader-export.md"
        ) { result in
            switch result {
            case .success:
                showReaderToast("导出完成")
            case .failure(let error):
                let nsError = error as NSError
                let isCancelled = (error as? CocoaError)?.code == .userCancelled
                    || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError)
                if !isCancelled {
                    showReaderToast("导出失败：\(error.localizedDescription)")
                }
            }
            annotationExportDocument = nil
        }
        .onChangeCompat(of: isAnnotationExporterPresented) { presented in
            if !presented {
                annotationExportDocument = nil
            }
        }
        .sheet(item: $annotationController.activeNoteDraft) { draft in
            ReaderNoteEditorSheet(
                draft: draft,
                onSave: { updated in
                    await annotationController.saveDraft(
                        updated,
                        repository: container.bookAnnotationRepository,
                        onToast: { showReaderToast($0) }
                    )
                },
                onDelete: { id in
                    Task {
                        await annotationController.delete(
                            id: id,
                            bookID: annotationBookID,
                            repository: container.bookAnnotationRepository,
                            onToast: { showReaderToast($0) }
                        )
                    }
                }
            )
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(item: $annotationController.activeSharePayload) { payload in
            ReaderQuoteShareSheet(payload: payload) {
                appearanceMessage = "已复制到剪贴板"
            }
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
    }

    private var localSpeechSource: RepositoryReadAloudChapterSource {
        LocalBookReadAloudSource.make(book: book, pdfPageCount: pdf?.pageCount ?? 0,
            transform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original)
    }

    private func chooseListeningMode(fromCurrentChapter: Bool = false, onStart: (() -> Void)? = nil) {
        autoReadSession.pause()
        let source = localSpeechSource
        let start: () -> Void = onStart ?? { startListening(fromCurrentChapter: fromCurrentChapter) }
        if let profile = SpeechListeningQuickStart.readyProfile(forBook: source.context.bookID) {
            TTSProfileStore.shared.selectQuickStartProfile(profile)
            start()
            return
        }
        listeningRequest = SpeechListeningRequest(bookID: source.context.bookID, source: source, chapter: chapter, startPlayback: start)
    }

    /// 起播。跟随状态与在线阅读器一致：只有真正从当前位置/存储进度/选段起播时才 `beginFollowingSpeech()`；
    /// 原地恢复暂停或同书已在播不改变用户的自由浏览状态。
    private func startListening(fromCurrentChapter: Bool = false, useStored: Bool = false) {
        speech.start(book: book, currentChapter: chapter, pdfPageCount: pdf?.pageCount ?? 0,
                     transform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original,
                     repository: container.readAloudProgressRepository, fromCurrentChapter: fromCurrentChapter, currentTextOffset: usesPDFImageLayout ? 0 : (textOffset ?? 0),
                     currentPageLength: currentPageUTF16Length, checkPositionConflict: !useStored, consentGate: consentGate,
                     currentLocationReadiness: currentLocationReadiness,
                     onBeginFollowing: { beginFollowingSpeech() })
    }

    /// 当前阅读位置是否可用于“从当前位置听”（对齐在线阅读器起播前的正文/位置检查）。
    private var currentLocationReadiness: LocalSpeechLocationReadiness {
        guard !usesOriginalEPUB, (0..<chapterCount).contains(chapter),
              let content = paging.chapters[chapter] else { return .notReady }
        return content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .ready
    }

    /// 恢复跟随朗读（起播、从本页听、继续听存储进度、选段朗读），与在线 `beginFollowingSpeech` 一致：
    /// 暂停自动阅读、清掉上一章记录和在途的跟随跳章。
    private func beginFollowingSpeech() {
        autoReadSession.pause()
        followsSpeech = true
        lastFollowedSpeechChapterIndex = nil
        speechFollowTask?.cancel()
        speechFollowTask = nil
        speechFollowTargetChapterIndex = nil
    }

    // 本地书以全屏模态打开，根视图的悬浮层在它下方；这里复刻根视图的全局胶囊与撤销条：
    // 朗读与有声书按 resolveActiveMiniPill 仲裁优先级，任意书在播都显示，播放页呈现期间隐藏胶囊。
    @ViewBuilder private var listeningOverlay: some View {
        let activeMiniPill = AudioBookSessionStore.resolveActiveMiniPill(
            readAloudVisible: speechSession.isMiniPillVisible && !speechSession.isFullPlayerPresented
                && !miniPillDismissal.isSuppressing(.readAloud),
            readAloudActive: speechSession.isMiniPillActivelyPlaying,
            readAloudSequence: speechSession.miniPillActivationSequence,
            audioBookVisible: audioBookSession.isMiniPillVisible && !miniPillDismissal.isSuppressing(.audioBook),
            audioBookActive: audioBookSession.isMiniPillActivelyPlaying,
            audioBookSequence: audioBookSession.miniPillActivationSequence
        )
        if activeMiniPill == .readAloud {
            ReadAloudMiniPillBar(sessionStore: speechSession) {
                speechSession.isFullPlayerPresented = true
            }
        } else if activeMiniPill == .audioBook, let activeAudioVM = audioBookSession.activeViewModel {
            GeometryReader { pillGeo in
                AudioBookMiniPillBar(
                    sessionStore: audioBookSession,
                    viewModel: activeAudioVM,
                    containerSize: pillGeo.size,
                    safeAreaInsets: pillGeo.safeAreaInsets
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .zIndex(9999)
            }
        }
        // 关闭悬浮胶囊后的撤销条（朗读与有声书共用，几秒内可撤销）。
        if let pending = miniPillDismissal.pending {
            ListeningMiniPillUndoOverlay(pending: pending)
        }
    }

    /// 正在播的是否是本书（面板暂停按钮只暂停同书，跨书走切换决策）。
    private var isPlayingCurrentBook: Bool {
        speechSession.isPlaying && speechSession.readAloudBookID == annotationBookID
    }

    private var speechResumeTitle: String {
        speechResumeProgress == nil ? "开始听书" : "继续听"
    }

    private var speechResumeSubtitle: String {
        guard let resume = speechResumeProgress else { return "继续听" }
        let title = resume.chapterTitle.isEmpty ? "第 \(resume.chapterIndex + 1) 章" : resume.chapterTitle
        return "继续听 · \(title)"
    }

    private func refreshSpeechResumeProgress() async {
        let bookID = annotationBookID
        let progress = try? await container.readAloudProgressRepository.fetch(bookID: bookID)
        guard bookID == annotationBookID else { return }
        speechResumeProgress = progress
    }

    /// 把阅读页跳到上次听到的位置（只移阅读位置，不改变播放状态），流程与在线阅读器一致：
    /// 正在播时先回到活动朗读位置并恢复跟随；否则读库取最新进度，按目录定位章节、打开正文、
    /// 用文字锚点把保存偏移换算到当前文本后再跳过去。
    private func jumpToSavedListeningPosition() {
        if localSpeechPosition != nil {
            closePanel()
            setBars(false)
            returnToSpeechPosition()
            return
        }
        speechJumpTask?.cancel()
        let bookID = annotationBookID
        let source = localSpeechSource
        speechJumpTask = Task { @MainActor in
            do {
                let saved = try await container.readAloudProgressRepository.fetch(bookID: bookID)
                guard !Task.isCancelled, bookID == annotationBookID else { return }
                guard let saved, let descriptor = source.resolveResumeDescriptor(for: saved),
                      (0..<chapterCount).contains(descriptor.index) else {
                    showReaderToast("找不到上次听书的章节")
                    return
                }
                save()
                guard !Task.isCancelled, bookID == annotationBookID else { return }
                autoReadSession.pause()
                jumpToLastPage = false
                let transform = ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
                let opened = await paging.prepareChapter(descriptor.index, transform: transform, pdfDisplayMode: pdfDisplayMode)
                guard !Task.isCancelled, bookID == annotationBookID else { return }
                goToChapter(descriptor.index, offset: saved.textOffset)
                guard opened, chapter == descriptor.index, let content = paging.chapters[descriptor.index] else {
                    showReaderToast("暂时无法打开听书进度所在章节")
                    return
                }
                let text = content.text
                let target = ReadAloudAnchor.locate(
                    offset: saved.textOffset, anchor: saved.anchorText, prefix: saved.anchorPrefix,
                    savedLength: saved.chapterLength, in: text
                )
                let offset = min(max(target.offset, 0), max(text.utf16.count - 1, 0))
                initialTextOffset = offset
                textOffset = offset
                navigationRevision += 1
                closePanel()
                setBars(false)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, bookID == annotationBookID else { return }
                showReaderToast("读取听书进度失败，请重试")
            }
        }
    }

    private var speechPanel: some View {
        ReaderSpeechPanel(
            isPlayingCurrentBook: isPlayingCurrentBook,
            isPlaying: speechSession.isPlaying,
            resumeTitle: speechResumeTitle,
            playbackRate: Double(speechSession.playbackRate),
            showsResumeRow: speechResumeProgress != nil
                && (speechSession.readAloudBookID != annotationBookID || speechSession.segments.isEmpty),
            resumeSubtitle: speechResumeSubtitle,
            showsSavedPositionJump: speechResumeProgress != nil,
            onTogglePlayPause: {
                if isPlayingCurrentBook {
                    speechSession.pause()
                } else {
                    chooseListeningMode { startListening() }
                }
            },
            onSpeedChange: { rate in
                let newRate = Float(rate)
                if speechSession.playbackRate != newRate {
                    speechSession.playbackRate = newRate
                }
            },
            onOpenListeningSetup: {
                let source = localSpeechSource
                listeningRequest = SpeechListeningRequest(bookID: source.context.bookID, source: source, chapter: chapter) {
                    startListening()
                }
            },
            onOpenTTSConfig: { speech.needsConfiguration = true },
            onResumeLatest: { startListening(useStored: true) },
            onListenFromCurrent: { startListening(fromCurrentChapter: true) },
            onJumpToSavedPosition: jumpToSavedListeningPosition,
            onPreviousChapter: {
                changeChapter(-1)
                if isPlayingCurrentBook { startListening(fromCurrentChapter: true) }
            },
            onNextChapter: {
                changeChapter(1)
                if isPlayingCurrentBook { startListening(fromCurrentChapter: true) }
            },
            onOpenFullPlayer: { speechSession.isFullPlayerPresented = true }
        )
    }

    private var isSettingsPanelSelected: Bool {
        switch panel {
        case .settings, .fonts, .theme, .paging, .interaction: return true
        case .contents, .more, .speech, nil: return false
        }
    }

    private var readerChapterStepper: ReaderBottomChapterStepper {
        ReaderBottomChapterStepper(
            canGoPrevious: chapter > 0, canGoNext: chapter + 1 < chapterCount,
            progress: usesPageControls ? bookProgress : progression,
            currentPage: usesPageControls ? chapter : visiblePage,
            totalPages: usesPageControls ? chapterCount : visiblePageCount,
            onPrevious: { changeChapter(-1) }, onNext: { changeChapter(1) }, onScrub: seek,
            previousTitle: usesPageControls ? "上一页" : "上一章",
            nextTitle: usesPageControls ? "下一页" : "下一章"
        )
    }

    private var localFloatingActions: [ReaderFloatingActionColumn.Item] {
        var items: [ReaderFloatingActionColumn.Item] = []
        if capabilities.showsReadAloud {
            items.append(.init(
                id: "listen",
                systemImage: "headphones",
                accessibilityLabel: isPlayingCurrentBook ? "听书中" : "听书"
            ) {
                if speechSession.readAloudBookID == annotationBookID, speechSession.isMiniPillVisible {
                    open(.speech)
                } else {
                    chooseListeningMode { startListening(); open(.speech) }
                }
            })
        }
        items.append(.init(
            id: "nightMode",
            systemImage: theme.isDark ? "sun.max" : "moon.stars",
            accessibilityLabel: theme.isDark ? "白天模式" : "夜间模式",
            action: toggleNight
        ))
        return items
    }

    private var bottomBarItems: [ReaderBottomBar.Item] {
        ReaderBottomBar.makeItems(capabilities: capabilities, isSelected: { id in
            (id == "catalog" && panel == .contents) || (id == "settings" && isSettingsPanelSelected)
        }) { id in
            switch id {
            case "catalog": open(.contents)
            case "settings":
                if panel == .settings { closePanel() } else { open(.settings) }
            default: break
            }
        }
    }

    private var topBar: some View {
        let isInk = AppSkinLayout.active.readerBars.isInk
        return ReaderTopBar(
            style: isInk ? .ink : .classic,
            bookTitle: book.title,
            chapterTitle: usesPageControls ? "" : (book.chapters[safeLocal: chapter]?.title ?? ""),
            isBookmarked: isBookmarked,
            showsBookmark: supportsLocalBookmarks,
            isBookmarkDisabled: isWritingLocalBookmark,
            titleAccessibilityIdentifier: "local.reader.title",
            backAccessibilityIdentifier: "local.reader.back",
            bookmarkAccessibilityIdentifier: "local.reader.bookmark",
            moreAccessibilityIdentifier: "local.reader.more",
            trailingAccessory: originalImageInToolbar.map { image in
                AnyView(localTopImageButton(image, isInk: isInk))
            },
            onBack: finish,
            onBookmark: toggleLocalBookmark,
            onMore: { open(.more) }
        )
        .overlay(alignment: .bottom) {
            if isInk {
                Rectangle().fill(InkReader.hairline).frame(height: 0.5)
            }
        }
    }

    @ViewBuilder
    private func localTopImageButton(_ image: LocalEPUBImageReference, isInk: Bool) -> some View {
        let label = Text("查看图片").appChromeFont(size: 14)
            .foregroundStyle(isInk ? InkReader.accent : ReadingChromeStyle.iconTint)
            .padding(.horizontal, 8).frame(minHeight: 44)
        if isInk {
            Button {
                setBars(false)
                originalImagePreview = image
            } label: { label }
            .buttonStyle(InkReaderPressStyle())
            .accessibilityIdentifier("local.reader.image.open")
        } else {
            Button {
                setBars(false)
                originalImagePreview = image
            } label: { label }
            .buttonStyle(ReaderToolbarButtonStyle())
            .accessibilityIdentifier("local.reader.image.open")
        }
    }

    private func localDynamicFooterClearance(viewportWidth: CGFloat, safeBottom: CGFloat) -> CGFloat {
        let insets = preferences.widgetInsets
        let footerWidth = ReaderViewportLayout.resolvedFooterWidth(
            containerWidth: viewportWidth,
            widgetInsets: insets
        )
        let footerHeight = ReaderViewportLayout.resolvedFooterHeight(
            for: preferences.pageInfoVisibility,
            availableWidth: footerWidth
        )
        let footerAboveSafeArea = ReaderViewportLayout.footerSafeAreaPadding(insets.bottom, safeAreaBottom: safeBottom)
        return max(16, footerAboveSafeArea + footerHeight + 12)
    }

    private func openTypographyEditor() {
        guard !usesOriginalEPUB && !usesPDFImageLayout else { return }
        autoReadSession.pause()
        closePanel()
        let viewportSize = windowMetrics.size
        let safeInsets = ReaderViewportLayout.mergedSafeAreaInsets(viewportSafeAreaInsets)
        let dialogueHighlight = preferences.effectiveDialogueHighlight(
            for: annotationBookID,
            allowed: allowsDialogueHighlight
        )
        let anchorChapter = chapter
        let anchorOffset = textOffset ?? initialTextOffset
        let liveContent: (body: String, mediaHTML: String, offset: Int)? = {
            guard let content = paging.chapters[chapter],
                  !content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let projection = filteredLocalContent(for: content, chapterIndex: chapter)
            return (
                body: projection.text,
                mediaHTML: content.mediaHTML,
                offset: projection.displayOffset(forSourceOffset: anchorOffset ?? 0)
            )
        }()
        let context = ReaderLivePreviewContextFactory.liveOrSample(
            chapterTitle: title,
            contentTitle: nil,
            bodyText: liveContent?.body,
            mediaHTML: liveContent?.mediaHTML,
            textOffset: liveContent?.offset ?? 0,
            viewportSize: viewportSize,
            safeAreaInsets: safeInsets,
            theme: theme,
            dialogueHighlight: dialogueHighlight,
            allowsDoubleColumn: preferences.iPadDoubleCol,
            turnPageType: preferences.turnPageType,
            currentPageNumber: visiblePage + 1,
            totalPageCount: max(visiblePageCount, 1),
            bookProgress: bookProgress,
            bookTitle: book.title
        )
        typographyEditorSession = LocalTypographyEditorSession(
            context: context,
            anchorChapter: anchorChapter,
            anchorTextOffset: anchorOffset
        )
    }

    private func setBars(_ visible: Bool) {
        if visible {
            autoReadSession.pause()
            updateSwipeGestureHint(nil)
        } else {
            originalImageInToolbar = nil
        }
        withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) { barsVisible = visible }
    }
    private var isCatalogGesturePaused: Bool {
        annotationController.activeNoteDraft != nil
            || annotationController.activeSharePayload != nil
            || isAnnotationExporterPresented
            || showsChapterEditor
            || showsBookSearch
            || originalPresented
            || showsFanjianDialog
            || selectionFilterDraft != nil
            || showsTapZoneEditor
            || showsSelectionMenuEditor
            || typographyEditorSession != nil
            || appearanceManagerMode != nil
            || wallpaperPaywallFeature != nil
            || appearanceMessage != nil
            || listeningRequest != nil
            || speech.needsConfiguration
            || consentGate.pendingProfile != nil
            || originalImagePreview != nil
            || originalFootnote != nil
            || nativeFootnote != nil
            || nativeTable != nil
            || nativeMedia != nil
            || tutorialPresented
            || (webError != nil && !originalPresented)
    }

    private func open(_ target: Panel, returningToParent: Bool = false) {
        autoReadSession.pause()
        updateSwipeGestureHint(nil)
        if localCatalogJumpPhase != nil { cancelLocalCatalogJump(restoreRollback: true) }
        if target == .contents {
            // 与在线一致：每次打开目录都从头开始，不保留上次的搜索词和分段，并一次性解析锁定退出方向。
            frozenCatalogChapterID = nil
            catalogSegment = 0
            catalogSearch = ""
            isCatalogInteractiveDismissing = false
            let direction = ReaderCatalogDismissDirectionPreference.resolved()
            panelContentDirection = panelNavigation.open(target, asDetail: false)
            panelState.openCatalog(.contents, direction: direction, session: &catalogSession)
            barsVisible = true
            return
        }
        if catalogSession.phase != .idle {
            catalogSession.invalidate()
            isCatalogInteractiveDismissing = false
        }
        panelContentDirection = panelNavigation.open(
            target, asDetail: returningToParent || (target.isSettingsDetail && panel != nil))
        let animation = panelState.openingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        // 面板状态先落位，再按 chrome 自身曲线显现顶底栏：从沉浸态直接开面板时悬浮按钮不会中途闪出。
        withAnimation(animation) {
            panelState.applyOpen(target)
        }
        if !barsVisible {
            withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                barsVisible = true
            }
        }
        if target == .speech {
            Task { await refreshSpeechResumeProgress() }
        }
    }
    private func closeCatalogToReading() {
        guard panelState.rendered == .contents else { return }
        guard panelState.beginCatalogExit(
            catalogPanel: .contents,
            intent: .returnToCurrent,
            session: &catalogSession
        ) != nil else { return }
        cancelLocalCatalogJump()
        originalImageInToolbar = nil
        barsVisible = false
    }
    @discardableResult
    private func closeCatalogToReadingForJump() -> Bool {
        guard panelState.rendered == .contents else { return false }
        guard panelState.beginCatalogExit(
            catalogPanel: .contents,
            intent: .selectTarget,
            session: &catalogSession
        ) != nil else { return false }
        originalImageInToolbar = nil
        barsVisible = false
        return true
    }
    private func commitInteractiveCatalogDismissToReading() -> Int? {
        guard let closeToken = panelState.beginCatalogExit(
            catalogPanel: .contents,
            intent: .returnToCurrent,
            session: &catalogSession
        ) else { return nil }
        cancelLocalCatalogJump()
        frozenCatalogChapterID = nil
        originalImageInToolbar = nil
        barsVisible = false
        return closeToken
    }
    private func completeCatalogExitFromAnimator(
        sessionID: Int,
        closeToken: Int,
        endpoint: ReaderCatalogTransitionEndpoint
    ) {
        if panelState.completeCatalogExit(
            sessionID: sessionID,
            closeToken: closeToken,
            endpoint: endpoint,
            session: &catalogSession,
            navigation: &panelNavigation
        ) != nil {
            frozenCatalogChapterID = nil
        }
    }
    private func closePanel(hideBars: Bool = false) {
        if panel == .contents || renderedPanel == .contents {
            closeCatalogToReading()
            return
        }
        // 只先收起，让 .appMove 的退出过渡有对象可演；卡片真的卸掉放在动画之后。
        let animation = panelState.closingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        var transition = 0
        withAnimation(animation) {
            transition = panelState.applyClose()
            if hideBars { barsVisible = false }
        }
        ReaderPanelTransitionState.scheduleRetirement(
            token: transition,
            reduceMotion: reduceMotion,
            isFullScreen: false,
            state: $panelState,
            navigation: $panelNavigation
        )
    }
    private func seek(_ value: Double) {
        if usesPageControls {
            enterSpeechBrowsing()
            goToChapter(Int((value * Double(max(chapterCount - 1, 0))).rounded()))
        } else if usesOriginalEPUB {
            originalTargetPath = nil
            resourcePath = book.chapters[safeLocal: chapter]?.path
            textOffset = nil
            progression = value
            navigationRevision += 1
        }
        else {
            legacyProgress = nil
            visiblePage = Int((value * Double(max(visiblePageCount - 1, 0))).rounded())
            progression = value
        }
        scheduleProgressSave()
    }
    private func toggleNight() {
        wallpaperActionTask?.cancel()
        appearance.toggleNight(for: preferences, current: theme, followsSystem: !usesPDFImageLayout)
    }

    private func selectTheme(_ selected: ReaderThemeOption) {
        wallpaperActionTask?.cancel()
        wallpaperActionTask = Task {
            do {
                try await appearance.selectReadingTheme(selected, for: preferences,
                    systemScheme: usesPDFImageLayout ? nil : readerSystemColorScheme)
                preferences.clearSessionAppearanceOverride()
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                wallpaperPaywallFeature = required.feature
            } catch {
                appearanceMessage = error.localizedDescription
            }
        }
    }

    private var displayedLocalChapter: (index: Int, content: LocalBookPublicationChapter, isHoldingFallback: Bool)? {
        if let current = paging.chapters[chapter], current.pdfDisplayMode == pdfDisplayMode {
            return (index: chapter, content: current, isHoldingFallback: false)
        }
        if activeLocalCatalogJump != nil,
           let fallbackIndex = lastVisibleLocalChapterIndex ?? activeLocalCatalogJump?.rollbackPosition?.chapter,
           let fallback = paging.chapters[fallbackIndex],
           fallback.pdfDisplayMode == pdfDisplayMode {
            return (index: fallbackIndex, content: fallback, isHoldingFallback: true)
        }
        return nil
    }

    @ViewBuilder private var readerContent: some View {
        if let error = loadingError ?? paging.error {
            VStack(spacing: AppSpacing.compact) {
                Text(error)
                Button("重试") {
                    loadingError = nil
                    retryRevision += 1
                    syncLocalReadingSession()
                }
                Button("原书页面") { openOriginal() }
                Button("返回书架", action: finish)
            }.padding().background(theme.fallbackBackgroundColor)
        } else if let displayed = displayedLocalChapter {
            TimelineView(.everyMinute) { context in
                nativeReader(
                    displayed.content,
                    chapterIndex: displayed.index,
                    isHoldingFallback: displayed.isHoldingFallback,
                    date: context.date
                )
            }
        } else {
            ProgressView("正在打开书籍…").frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle()).onTapGesture { setBars(true) }
        }
    }

    private func nativeReader(
        _ content: LocalBookPublicationChapter,
        chapterIndex index: Int,
        isHoldingFallback: Bool,
        date: Date
    ) -> some View {
        let filtered = filteredLocalContent(for: content, chapterIndex: index)
        let rollback = isHoldingFallback ? activeLocalCatalogJump?.rollbackPosition : nil
        let resolvedInitialTextOffset = isHoldingFallback ? nil : restoredNativeOffset(in: content, chapterIndex: index, filtered: filtered)
        let effectiveCurrentPage: Binding<Int> = isHoldingFallback
            ? .constant(rollback?.visiblePage ?? visiblePage)
            : $visiblePage
        let effectiveTotalPages: Binding<Int> = isHoldingFallback
            ? .constant(rollback?.visiblePageCount ?? visiblePageCount)
            : $visiblePageCount
        return ReaderRendererHost(
            bookID: LocalBookReadAloudSource.bookID(for: book), chapterID: localChapterID(index),
            chapterIndex: index, chapterURL: content.path, chapterSourceID: "local",
            bookTitle: book.title, chapterTitle: chapterTitle(at: index),
            text: filtered.text,
            contentRevision: localChapterContentRevision(content),
            attributedText: nil, adjacentPageCandidates: adjacentCandidates(around: index),
            initialPage: isHoldingFallback ? (rollback?.visiblePage ?? visiblePage) : visiblePage,
            initialTextOffset: isHoldingFallback ? (rollback?.initialTextOffset ?? 0) : (resolvedInitialTextOffset ?? 0),
            jumpToLastPage: isHoldingFallback ? false : jumpToLastPage,
            gesturesEnabled: panel == nil && localCatalogJumpPhase == nil, fontName: preferences.fontName,
            fontSize: preferences.fontSize, lineSpacing: preferences.lineSpacing, alignment: readerAlignment,
            typography: .init(headIndentCharacters: preferences.headIndentCharacters, fontWeight: preferences.fontWeight,
                wordSpacing: preferences.wordSpacing, paragraphSpacing: preferences.paragraphSpacing,
                titleWordSpacing: preferences.titleWordSpacing, titleLineSpacing: preferences.titleLineSpacing,
                titleTopSpacing: preferences.titleTopSpacing, titleBottomSpacing: preferences.titleBottomSpacing,
                titleFontWeight: preferences.titleFontWeight,
                titleFontSizeOffset: preferences.titleFontSizeOffset, titleAlignmentRaw: preferences.titleAlignmentRaw),
            typesetStyle: preferences.typesetStyle,
            dialogueHighlight: preferences.effectiveDialogueHighlight(for: annotationBookID, allowed: allowsDialogueHighlight),
            pageTurnAnimationEnabled: preferences.pageTurnAnimationEnabled,
            followsSystemReduceMotion: preferences.followsSystemReduceMotion,
            pageInfoVisibility: preferences.pageInfoVisibility,
            pageInfoSnapshot: .init(clockText: ReaderPageInfoText.clock(date),
                batteryLevel: UIDevice.current.batteryLevel >= 0 ? UIDevice.current.batteryLevel : nil),
            useDoubleColumnOnPad: !usesPDFImageLayout && preferences.iPadDoubleCol, horizontalPadding: preferences.horizontalPadding,
            verticalPadding: preferences.verticalPadding, topMargin: preferences.topMargin, bottomMargin: preferences.bottomMargin,
            widgetInsets: preferences.widgetInsets,
            turnPageType: preferences.turnPageType, totalChapterCount: chapterCount,
            textColor: theme.textColor, readerBackgroundColor: theme.fallbackBackgroundColor,
            currentPage: effectiveCurrentPage, totalPages: effectiveTotalPages,
            onConsumeJumpToLast: { jumpToLastPage = false },
            onPageSelectionChange: { selection in
                receivePage(selection, filtered: selection.chapterIndex == index ? filtered : nil)
            },
            onPaginationComplete: { total in
                guard !isHoldingFallback else { return }
                if book.format != .epub, let ratio = legacyProgress {
                    legacyProgress = nil
                    DispatchQueue.main.async { visiblePage = Int((ratio * Double(max(total - 1, 0))).rounded()) }
                }
                completeLocalCatalogJumpForReflow(chapterIndex: index)
            },
            isChromeVisible: barsVisible || panel != nil, onCenterTap: {
                if !barsVisible, panel == nil, autoReadSession.revealCollapsedControls() { return }
                setBars(!barsVisible)
            },
            onReachLeadingEdge: { turnAtEdge(-1) }, onReachTrailingEdge: { turnAtEdge(1) },
            slideLoad: slideLoad,
            speechPosition: usesPDFImageLayout || isHoldingFallback ? nil : displaySpeechPosition(in: filtered),
            speechFollowMode: followsSpeech ? .following : .browsing,
            onUserPageNavigation: { enterSpeechBrowsing() },
            restoreTextOffset: isHoldingFallback ? false : resolvedInitialTextOffset != nil,
            navigationRevision: isHoldingFallback ? (rollback?.navigationRevision ?? navigationRevision) : navigationRevision,
            mediaHTML: content.mediaHTML,
            onInlineAction: { action, _, chapterPath, _ in
                let owner = paging.chapters.values.first { $0.path == chapterPath }
                if action.hasPrefix("local-footnote:") {
                    let noteID = String(action.dropFirst("local-footnote:".count))
                    if let note = owner?.footnotes[noteID] {
                        if note.body != nil { nativeFootnote = note }
                        else { pendingNativeFootnote = note }
                    }
                } else if action.hasPrefix("local-table:") {
                    let tableID = String(action.dropFirst("local-table:".count))
                    if let table = owner?.tables[tableID] {
                        nativeTable = table
                    }
                } else if action.hasPrefix("local-link:") {
                    // 书内链接直接按资源跳转，不误触发目录退场或目录等待层。
                    followInlineBookLink(String(action.dropFirst("local-link:".count)))
                } else if action.hasPrefix("local-image:") {
                    let relativePath = String(action.dropFirst("local-image:".count))
                    if barsVisible || panel != nil {
                        let chapterImages = owner?.chapterImages ?? []
                        let gallery = chapterImages.compactMap { item in
                            LocalEPUBImageReference(path: item.path, root: root, alternativeText: item.alt)
                        }
                        let alt = chapterImages.first { $0.path == relativePath }?.alt ?? ""
                        if let tapped = LocalEPUBImageReference(path: relativePath, root: root, alternativeText: alt) {
                            LocalEPUBPlaybackController.shared.stop()
                            originalImageGallery = gallery
                            originalImagePreview = tapped
                        } else {
                            openOriginalPage(path: chapterPath)
                        }
                    } else {
                        setBars(true)
                    }
                } else if action.hasPrefix("local-epub-media:") {
                    if let resolved = resolveInlineMedia(action: action, chapterPath: chapterPath) {
                        autoReadSession.pause()
                        speech.cancelPendingStart()
                        LocalEPUBPlaybackController.shared.beginFullscreen(url: resolved.url, kind: resolved.item.kind, host: nil)
                        nativeMedia = LocalEPUBMediaPresentation(media: resolved.item, url: resolved.url, chapterPath: chapterPath)
                    } else {
                        openOriginalPage(path: chapterPath)
                    }
                } else if action == "local-epub-media" {
                    openOriginalPage(path: chapterPath)
                } else if action.hasPrefix("local-pdf:") {
                    // 插图常常占满整页：点它等于点屏幕，先切换工具栏（返回、目录都在里面），
                    // 工具栏已显示时再点才打开原图。否则满页插图的书没有任何退出入口。
                    if barsVisible || panel != nil {
                        originalPDFPageIndex = owner?.index
                        originalPresented = true
                    } else { setBars(true) }
                }
            },
            inlineMediaViewFactory: { attachment, frame, chapterPath in
                guard let resolved = resolveInlineMedia(action: attachment.action, chapterPath: chapterPath) else {
                    return nil
                }
                return LocalEPUBInlineMediaView(
                    frame: frame,
                    media: resolved.item,
                    url: resolved.url,
                    posterImage: attachment.bitmapData.flatMap(UIImage.init(data:)),
                    isDarkTheme: theme.isDark,
                    onWillStartPlayback: {
                        autoReadSession.pause()
                        speech.cancelPendingStart()
                    },
                    onRequestFullscreen: {
                        nativeMedia = LocalEPUBMediaPresentation(media: resolved.item, url: resolved.url, chapterPath: chapterPath)
                    },
                    onOpenOriginal: {
                        openOriginalPage(path: chapterPath)
                    }
                )
            },
            backgroundTheme: theme,
            viewportInsets: UIEdgeInsets(top: viewportSafeAreaInsets.top, left: viewportSafeAreaInsets.leading,
                bottom: viewportSafeAreaInsets.bottom, right: viewportSafeAreaInsets.trailing),
            isViewportReady: hasMeasuredViewport,
            defersAdjacentPagination: preferences.isAdjustingTypography,
            allowsCustomSwipeGestures: allowsCustomLocalSwipeGestures,
            supportedCustomSwipeActions: supportedLocalCustomSwipeActions,
            supportedSelectionMenuItems: supportedLocalSelectionMenuItems,
            onCustomSwipeGesture: handleCustomSwipeGesture,
            onSwipeHintChange: updateSwipeGestureHint,
            onReadFromSelection: { selection, _ in
                let sourceRange = sourceSelectionRange(selection, displayedChapter: index, filtered: filtered)
                speech.start(book: book, currentChapter: selection.chapterIndex, pdfPageCount: pdf?.pageCount ?? 0,
                    transform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original,
                    repository: container.readAloudProgressRepository, fromCurrentChapter: true,
                    currentTextOffset: sourceRange.location, currentPageLength: sourceRange.length,
                    checkPositionConflict: false, consentGate: consentGate,
                    currentLocationReadiness: currentLocationReadiness,
                    onBeginFollowing: { beginFollowingSpeech() })
            },
            annotations: annotationsForDisplay(current: filtered, chapterIndex: index),
            onSelectionAction: { context, chapterText in
                if context.action == .filterContent {
                    let trimmed = context.selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, book.format != .pdf else { return }
                    selectionFilterDraft = LocalSelectionFilterDraft(pattern: trimmed)
                    return
                }
                if context.action == .searchInBook {
                    let trimmed = context.selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, book.format == .txt else { return }
                    bookSearchInitialQuery = trimmed
                    showsBookSearch = true
                    return
                }
                let annotationInput = self.annotationInput(context, chapterText: chapterText, displayedChapter: index, filtered: filtered)
                guard let annotationInput else { return }
                annotationController.handleSelectionAction(
                    annotationInput.context,
                    chapterText: annotationInput.chapterText,
                    bookID: annotationBookID,
                    bookTitle: book.title,
                    author: book.author,
                    repository: container.bookAnnotationRepository,
                    onReadFromHere: { selection, _ in
                        let sourceRange = sourceSelectionRange(selection, displayedChapter: index, filtered: filtered)
                        speech.start(book: book, currentChapter: selection.chapterIndex, pdfPageCount: pdf?.pageCount ?? 0,
                            transform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original,
                            repository: container.readAloudProgressRepository, fromCurrentChapter: true,
                            currentTextOffset: sourceRange.location, currentPageLength: sourceRange.length,
                            checkPositionConflict: false, consentGate: consentGate,
                            currentLocationReadiness: currentLocationReadiness,
                            onBeginFollowing: { beginFollowingSpeech() })
                    },
                    onToast: { showReaderToast($0) }
                )
            },
            autoReadNavigation: book.format == .pdf ? nil : ReaderAutoReadNavigation(
                session: autoReadSession,
                nextChapter: { index in (index + 1 < chapterCount) ? index + 1 : nil },
                openChapter: { _, index, _ in await openAutoReadChapter(index) }
            )
        )
    }

    private func displaySpeechPosition(in projection: ReaderContentFilter.FilteredTextResult) -> ReadAloudSpeechPosition? {
        guard let position = localSpeechPosition, position.chapterIndex == chapter else { return nil }
        let range = projection.displayRange(forSourceRange: position.range)
        guard range.length > 0 else { return nil }
        return ReadAloudSpeechPosition(bookID: position.bookID, sourceID: position.sourceID,
            chapterID: position.chapterID, chapterIndex: position.chapterIndex, range: range)
    }

    private func sourceSelectionRange(
        _ selection: ReaderRoleSelection,
        displayedChapter: Int,
        filtered: ReaderContentFilter.FilteredTextResult
    ) -> NSRange {
        let projection = selection.chapterIndex == displayedChapter
            ? filtered : paging.chapters[selection.chapterIndex].map { filteredLocalContent(for: $0, chapterIndex: selection.chapterIndex) }
        return projection?.sourceRange(forDisplayRange: selection.range) ?? selection.range
    }

    private func annotationInput(
        _ context: ReaderSelectionActionContext,
        chapterText: String,
        displayedChapter: Int,
        filtered: ReaderContentFilter.FilteredTextResult
    ) -> (context: ReaderSelectionActionContext, chapterText: String)? {
        switch context.action {
        case .underline, .writeNote:
            let selection = context.selection
            guard let content = paging.chapters[selection.chapterIndex] else { return (context, chapterText) }
            let range = sourceSelectionRange(selection, displayedChapter: displayedChapter, filtered: filtered)
            guard range.length > 0 else { return nil }
            let rawSelection = ReaderRoleSelection(chapterID: selection.chapterID, sourceID: selection.sourceID,
                chapterIndex: selection.chapterIndex, range: range, text: selection.text)
            let rawContext = ReaderSelectionActionContext(selection: rawSelection, chapterTitle: context.chapterTitle,
                chapterURL: context.chapterURL, action: context.action, pendingAnnotationID: context.pendingAnnotationID)
            return (rawContext, content.text)
        default:
            return (context, chapterText)
        }
    }

    private func annotationsForDisplay(
        current: ReaderContentFilter.FilteredTextResult,
        chapterIndex: Int
    ) -> [BookAnnotationEntry] {
        let annotations = annotationController.annotations
        guard !annotations.isEmpty, book.format != .pdf else { return annotations }

        var projections = [chapterIndex: current]
        for index in [chapterIndex - 1, chapterIndex + 1] {
            if let content = paging.chapters[index] { projections[index] = filteredLocalContent(for: content, chapterIndex: index) }
        }
        return annotations.compactMap { entry in
            guard let projection = projections[entry.chapterIndex], projection.hasEdits,
                  let content = paging.chapters[entry.chapterIndex],
                  BookAnnotationAnchorResolver.belongs(entry, toChapterID: localChapterID(entry.chapterIndex),
                      chapterURL: content.path, chapterIndex: entry.chapterIndex, sourceID: "local")
            else { return entry }
            guard let sourceRange = BookAnnotationAnchorResolver.resolveRange(for: entry, in: content.text)
            else { return nil }
            let range = projection.displayRange(forSourceRange: sourceRange)
            let context = BookAnnotationAnchorResolver.captureContext(in: projection.text, range: range)
            guard !context.quote.isEmpty else { return nil }
            return BookAnnotationEntry(id: entry.id, bookID: entry.bookID, sourceID: entry.sourceID,
                chapterID: entry.chapterID, chapterURL: entry.chapterURL, chapterTitle: entry.chapterTitle,
                chapterIndex: entry.chapterIndex, utf16Location: range.location, utf16Length: range.length,
                quoteText: context.quote, prefixContext: context.prefix, suffixContext: context.suffix,
                style: entry.style, color: entry.color, noteText: entry.noteText, createdAt: entry.createdAt,
                updatedAt: entry.updatedAt)
        }
    }

    private var localSpeechPosition: ReadAloudSpeechPosition? {
        guard let position = speechSession.activeSpeechPosition,
              position.bookID == LocalBookReadAloudSource.bookID(for: book) else { return nil }
        return position
    }

    /// 朗读章节在本地目录中的位置：优先按章节 ID 匹配，其次按索引（对齐在线 `speechPositionInCurrentCatalog`）。
    private func resolvedSpeechChapterIndex(for position: ReadAloudSpeechPosition) -> Int? {
        guard chapterCount > 0 else { return nil }
        if !position.chapterID.isEmpty,
           let matched = (0..<chapterCount).first(where: { localChapterID($0) == position.chapterID }) {
            return matched
        }
        return (0..<chapterCount).contains(position.chapterIndex) ? position.chapterIndex : nil
    }

    /// 与在线阅读器 `handleReadAloudSpeechPositionChange` 同一套规则：只在跟随模式下按
    /// `ReadAloudFollowPolicy` 决定是否跳章；朗读所在章已显示时由渲染器跟随（autoFollow），
    /// 用户离开朗读章后进入自由浏览，直到再次点“原进度/从本页听”。
    private func handleSpeechPositionChange(_ position: ReadAloudSpeechPosition?) {
        guard !usesOriginalEPUB, followsSpeech, let position,
              position.bookID == LocalBookReadAloudSource.bookID(for: book) else { return }
        autoReadSession.pause()
        let previousSpeechChapter = lastFollowedSpeechChapterIndex
        lastFollowedSpeechChapterIndex = position.chapterIndex
        let currentChapterID = (0..<chapterCount).contains(chapter) ? localChapterID(chapter) : ""
        switch ReadAloudFollowPolicy.decide(
            speechChapterID: position.chapterID,
            speechChapterIndex: position.chapterIndex,
            currentChapterID: currentChapterID,
            visibleChapterIndex: chapter,
            previousHandledSpeechChapterIndex: previousSpeechChapter,
            pendingSpeechChapterIndex: speechFollowTargetChapterIndex
        ) {
        case .awaitingChapter, .alreadyVisible:
            return
        case .enterBrowsing:
            enterSpeechBrowsing()
            return
        case .jumpToSpeech:
            break
        }
        guard let target = resolvedSpeechChapterIndex(for: position) else { return }
        speechFollowTask?.cancel()
        speechFollowTargetChapterIndex = position.chapterIndex
        speechFollowTask = Task { @MainActor in
            guard !Task.isCancelled else { return }
            goToChapter(target, offset: usesPDFImageLayout ? 0 : position.range.location)
            guard !Task.isCancelled else { return }
            speechFollowTargetChapterIndex = nil
            speechFollowTask = nil
        }
    }

    /// “原进度”：恢复跟随，并立刻回到正在朗读的位置（与在线 `returnToReadAloudPosition` 一致）。
    private func returnToSpeechPosition() {
        beginFollowingSpeech()
        handleSpeechPositionChange(localSpeechPosition)
    }

    /// 用户手动翻页/跳转：进入自由浏览，取消在途的跟随跳章（对齐在线 `handleUserPageNavigation`）。
    private func enterSpeechBrowsing() {
        followsSpeech = false
        speechFollowTask?.cancel()
        speechFollowTask = nil
        speechFollowTargetChapterIndex = nil
    }

    private func localChapterID(_ index: Int) -> String {
        LocalBookReadAloudSource.bookID(for: book) + "::" + (book.format == .pdf ? "pdf-page-\(index)" : book.chapters[index].path)
    }
    private func adjacentCandidates(around anchorChapter: Int) -> [ReaderAdjacentChapterPageCandidate] {
        [anchorChapter - 1, anchorChapter + 1].compactMap { index in
            guard let content = paging.chapters[index], (0..<chapterCount).contains(index) else { return nil }
            let item = ChapterItem(sourceID: "local", title: book.format == .pdf ? "第 \(index + 1) 页" : book.chapters[index].title,
                url: content.path, bookUrl: book.id, index: index)
            return .init(id: localChapterID(index), bookID: LocalBookReadAloudSource.bookID(for: book), chapter: item,
                chapterIndex: index, contentRevision: localChapterContentRevision(content),
                sourceID: "local", finalURL: nil, cleanContent: content.mediaHTML, nativeDisplayText: filteredLocalContent(for: content, chapterIndex: index).text, nativeChapterID: localChapterID(index))
        }
    }
    private func receivePage(
        _ selection: ReaderVisiblePageSelection,
        filtered: ReaderContentFilter.FilteredTextResult?
    ) {
        guard !usesOriginalEPUB, selection.bookID == LocalBookReadAloudSource.bookID(for: book),
              (0..<chapterCount).contains(selection.chapterIndex), selection.chapterID == localChapterID(selection.chapterIndex) else { return }
        guard LocalCatalogJumpDecision.shouldAcceptReflowPageSelection(
            expectedChapterIndex: activeLocalCatalogJump?.expectedChapterIndex,
            usesOriginalEPUB: activeLocalCatalogJump?.usesOriginalEPUB ?? false,
            selectionChapterIndex: selection.chapterIndex
        ) else { return }
        if book.format == .epub { legacyProgress = nil }
        chapter = selection.chapterIndex
        resourcePath = book.chapters[safeLocal: chapter]?.path
        visiblePage = selection.pageIndex; visiblePageCount = selection.totalPages
        let displayRange = NSRange(location: selection.location.textOffset, length: selection.location.pageText.utf16.count)
        let projection = filtered ?? paging.chapters[chapter].map { filteredLocalContent(for: $0, chapterIndex: chapter) }
        let sourceRange = projection?.sourceRange(forDisplayRange: displayRange) ?? displayRange
        textOffset = sourceRange.location
        currentPageUTF16Length = max(1, sourceRange.length)
        initialTextOffset = sourceRange.location
        if let targetPath, let fragment = try? LocalBookFiles.resource(targetPath, in: root).fragment,
           let projection,
           LocalBookFilteredContentResolver.shouldClearTargetPath(
               fragment: fragment,
               in: projection,
               visiblePageOffset: displayRange.location,
               visiblePageUTF16Length: displayRange.length
           ) {
            self.targetPath = nil
        }
        progression = Double(selection.pageIndex) / Double(max(selection.totalPages - 1, 1))
        lastVisibleLocalChapterIndex = selection.chapterIndex
        completeLocalCatalogJumpForReflow(chapterIndex: selection.chapterIndex)
        scheduleProgressSave()
        syncLocalBookmarkStatus()
    }

    private func restoredNativeOffset(
        in content: LocalBookPublicationChapter,
        chapterIndex: Int,
        filtered: ReaderContentFilter.FilteredTextResult? = nil
    ) -> Int? {
        let resolved = filtered ?? filteredLocalContent(for: content, chapterIndex: chapterIndex)
        guard book.format == .epub else { return initialTextOffset.map { resolved.displayOffset(forSourceOffset: $0) } }
        if let targetPath, let fragment = try? LocalBookFiles.resource(targetPath, in: root).fragment,
           let anchor = LocalBookFilteredContentResolver.anchorOffset(forFragment: fragment, in: resolved) {
            return anchor
        }
        if let legacyProgress {
            return Int((legacyProgress * Double(max(0, resolved.text.utf16.count - 1))).rounded())
        }
        return initialTextOffset.map { resolved.displayOffset(forSourceOffset: $0) }
    }
    @ViewBuilder private var originalEPUBContent: some View {
        if let loadingError {
            VStack(spacing: AppSpacing.compact) {
                Text(loadingError).multilineTextAlignment(.center)
                Button("重试", action: retryReading)
                Button("简洁阅读", action: switchEPUBMode)
                Button("返回书架", action: finish)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let url = originalEPUBURL {
            let layout = epubSpineLayout[url]
            let fixed = layout == .fixed
            LocalEPUBReader(url: url, root: root, initialProgression: progression,
                style: originalEPUBStyle(isFixedLayout: fixed),
                navigationRevision: navigationRevision,
                onTap: { setBars(!barsVisible) },
                onPosition: receiveOriginalPosition,
                onLink: followOriginalLink,
                onError: { loadingError = $0 },
                onFootnote: showOriginalFootnote,
                footnoteFocusRevision: footnoteFocusRevision,
                adaptsWideTables: layout == .reflowable,
                onImage: showOriginalImage,
                fixedPageBackground: fixed ? originalEPUBBackgroundUIColor : nil,
                onNavigationReady: receiveOriginalNavigationReady)
                .id("\(retryRevision):\(fixed)")
        } else {
            Button("返回书架", action: finish)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func receiveOriginalPosition(_ position: LocalEPUBScrollPosition) {
        guard usesOriginalEPUB, !originalPresented, originalFootnote == nil,
              originalImagePreview == nil, !isClosingEPUB else { return }
        if activeLocalCatalogJump?.usesOriginalEPUB == true, !position.restored {
            return
        }
        if showsFixedEPUBPage {
            if position.restored {
                progression = 0
                textOffset = nil
            }
            return
        }
        if !position.restored, progression != position.progression {
            // The native UTF-16 offset no longer describes the current WebKit position.
            textOffset = nil
            if !position.isAtAnchor { resourcePath = book.chapters[safeLocal: chapter]?.path }
        }
        progression = position.progression
        visiblePage = position.page
        visiblePageCount = position.totalPages
    }

    private func receiveOriginalNavigationReady(_ signal: LocalEPUBReadySignal) {
        guard usesOriginalEPUB, !originalPresented, !isClosingEPUB else { return }
        lastVisibleOriginalEPUBReady = signal
        completeLocalCatalogJumpForOriginalEPUB(signal)
    }

    private func resolveInlineMedia(
        action: String,
        chapterPath: String
    ) -> (item: LocalBookPublicationChapter.MediaData, url: URL)? {
        guard action.hasPrefix("local-epub-media:") else { return nil }
        let mediaID = String(action.dropFirst("local-epub-media:".count))
        guard let item = paging.chapters.values.first(where: { $0.path == chapterPath })?.mediaItems[mediaID],
              let mediaURL = try? LocalBookFiles.resource(item.relativePath, in: root) else {
            return nil
        }
        return (item, mediaURL)
    }

    private func openOriginalPage(path: String) {
        LocalEPUBPlaybackController.shared.stop()
        webError = nil
        originalResourcePath = path
        originalPresented = true
    }

    private func openOriginal() {
        if book.format == .epub { switchEPUBMode() }
        else { originalPresented = true }
    }

    private func switchEPUBMode() {
        guard book.format == .epub else { return }
        autoReadSession.end()
        speech.cancelPendingStart()
        LocalEPUBPlaybackController.shared.stop()
        enterSpeechBrowsing()
        originalLinkOrigin = nil
        if usesOriginalEPUB {
            targetPath = resourcePath
            initialTextOffset = textOffset
            legacyProgress = textOffset == nil && progression > 0 ? progression : nil
        } else {
            originalTargetPath = targetPath ?? resourcePath
        }
        visiblePage = 0
        visiblePageCount = 1
        jumpToLastPage = false
        loadingError = nil
        webError = nil
        navigationRevision += 1
        prefersOriginalEPUB = !usesOriginalEPUB
        closePanel()
        setBars(false)
    }

    @ViewBuilder private var originalContent: some View {
        if let webError {
            VStack(spacing: AppSpacing.standard) {
                Text(webError).multilineTextAlignment(.center)
                Button("重试") { self.webError = nil }
            }.padding()
        } else if book.format == .pdf, let pdf {
            LocalPDFReader(document: pdf, pageIndex: originalPDFPageIndex ?? chapter, background: UIColor(theme.fallbackBackgroundColor),
                onToggleChrome: {}) { _ in }
        } else if let item = book.chapters[safeLocal: chapter], let url = try? LocalBookFiles.resource(originalResourcePath ?? targetPath ?? item.path, in: root) {
            LocalEPUBReader(url: url, root: root, initialProgression: originalResourcePath == nil ? progression : 0,
                style: LocalPublicationStyle(preferences: preferences, theme: theme, isFixedLayout: epubSpineLayout[url] == .fixed), navigationRevision: navigationRevision,
                onTap: {},
                onPosition: { position in
                    if book.format != .epub && originalResourcePath == nil { progression = position.progression }
                },
                onLink: followOriginalLink,
                onError: { webError = $0 })
        }
    }
    /// 设置类面板走与在线阅读器相同的共用外壳（`ReaderPanelShell`）：高度预算、标题栏和进出场滑移一致。
    /// 返回回导航栈的上一层（通常是「设置」），切换带方向动画，与在线一致。
    private func settingsPanelShell(_ target: Panel, geometry: GeometryProxy) -> some View {
        let layout = ReaderBottomBarLayout()
        return ReaderPanelShell(
            title: panelTitle(target),
            backTitle: panelNavigation.parent.map { panelTitle($0) },
            onBack: panelNavigation.parent.map { parent in { open(parent, returningToParent: true) } },
            onClose: { closePanel() },
            trailingAccessory: target == .interaction
                ? AnyView(ReaderInteractionHelpMenu(chromeStyle: .readerChrome) {
                    closePanel()
                    tutorialPresented = true
                })
                : nil,
            idealContentHeight: panelIdealContentHeight(for: target),
            fitsContentHeight: target == .settings,
            isVisible: isPanelVisible,
            reduceMotion: reduceMotion,
            horizontalInsets: EdgeInsets(top: 0, leading: geometry.safeAreaInsets.leading,
                                          bottom: geometry.safeAreaInsets.bottom, trailing: geometry.safeAreaInsets.trailing),
            safeBottomInset: geometry.safeAreaInsets.bottom,
            toolbarHeight: layout.panelAnchorHeight,
            bottomOffset: layout.panelAnchorHeight + geometry.safeAreaInsets.bottom,
            cardAccessibilityIdentifier: "local.reader.panel",
            contentAccessibilityIdentifier: nil
        ) {
            panelContent(target)
                .id(target.id)
                .transition(panelContentTransition)
        }
    }

    private var panelContentTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        switch panelContentDirection {
        case .replace: return .opacity
        case .forward:
            return .asymmetric(insertion: .offset(x: 20).combined(with: .opacity),
                               removal: .offset(x: -20).combined(with: .opacity))
        case .backward:
            return .asymmetric(insertion: .offset(x: -20).combined(with: .opacity),
                               removal: .offset(x: 20).combined(with: .opacity))
        }
    }

    private func panelIdealContentHeight(for target: Panel) -> CGFloat {
        // 与在线统一外壳的理想内容高度对齐（不含 44pt 标题栏）。
        switch target {
        case .settings: return ReaderSettingsPanelMetrics.settingsIdealHeight
        case .fonts: return 348
        case .interaction: return usesOriginalEPUB ? 136 : 332
        case .more: return (usesPDFImageLayout ? 314 : 248) - 44
        case .speech: return 214
        case .contents, .paging: return 480 - 44
        case .theme: return ReaderChromeAppearanceKind.active.themePanelHeight
        }
    }

    private func panelTitle(_ target: Panel) -> String {
        switch target {
        case .contents: return "目录"
        case .settings: return "阅读设置"
        case .fonts: return "字体"
        case .theme: return "主题"
        case .paging: return "翻页方式"
        case .interaction: return "交互"
        case .more: return "更多功能"
        case .speech: return "听书"
        }
    }
    /// 与在线阅读器共用的快捷设置面板：参数与在线 `readerSettingsPanel` 对齐，
    /// 包含左右边距、行距两项本地原先没有的调节。
    private var quickSettingsPanel: some View {
        ReaderQuickSettingsPanel(fontSize: $preferences.fontSize, fontWeight: $preferences.fontWeight,
            horizontalPadding: Binding(get: { preferences.horizontalPadding }, set: { preferences.horizontalPadding = $0 }),
            lineSpacing: Binding(get: { preferences.lineSpacing }, set: { preferences.lineSpacing = $0 }),
            wordSpacing: Binding(get: { preferences.wordSpacing }, set: { preferences.wordSpacing = $0 }),
            paragraphSpacing: Binding(get: { preferences.paragraphSpacing }, set: { preferences.paragraphSpacing = $0 }),
            brightness: brightnessController.displayedBrightness,
            followsSystemBrightness: brightnessController.followsSystemBrightness,
            selectedTheme: theme, themeChoices: quickThemes,
            onThemeSelect: { choice in
                if choice.opensThemePanel { open(.theme) }
                else { selectTheme(choice.theme) }
            }, onOpenPageSettings: { open(.paging) }, onOpenLayoutSettings: { openTypographyEditor() },
            onOpenFontSettings: { open(.fonts) }, onOpenMoreSettings: { open(.interaction) },
            onBrightnessChange: { brightnessController.setManualBrightness($0) },
            onFollowsSystemBrightnessChange: { brightnessController.setFollowsSystemBrightness($0) },
            isBookAppearanceEnabled: preferences.isBookAppearanceEnabled,
            editingScopeNotice: preferences.activeEditingScopeNotice)
    }

    @ViewBuilder private func panelContent(_ target: Panel) -> some View {
        switch target {
        case .contents: EmptyView()
        case .settings:
            if book.format == .pdf {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("PDF 阅读模式")
                            .appChromeFont(size: 13, weight: .medium)
                            .foregroundStyle(ReadingChromeStyle.iconTint.opacity(0.8))
                        AppSegmentedControl(
                            options: LocalPDFDisplayMode.allCases.map { ($0.rawValue, $0.title) },
                            selection: $pdfDisplayModeRaw,
                            style: .readerChrome,
                            height: 34,
                            accessibilityIdentifier: "local.pdf.displayMode"
                        )
                    }
                    .padding(.horizontal, AppSpacing.large)
                    .padding(.vertical, 10)
                    ReaderSettingsDivider()
                    if usesPDFReflow {
                        quickSettingsPanel
                    } else {
                        Text(pdfDisplayMode == .trimmed ? "已自动裁剪页面四周留白，点按页面可缩放查看。" : "PDF 保留原书版面，点按页面可缩放查看。")
                            .appChromeFont(size: 13)
                            .foregroundStyle(ReadingChromeStyle.iconTint)
                            .padding()
                        ReaderSettingsDivider()
                        localBrightnessControl
                        ReaderSettingsDivider()
                        themePanel
                        settingsAction("翻页方式") { open(.paging) }
                        settingsAction("交互") { open(.interaction) }
                    }
                }
            } else if usesOriginalEPUB {
                VStack(spacing: 0) {
                    localBrightnessControl
                    ReaderSettingsDivider()
                    settingsAction("主题") { open(.theme) }
                    settingsAction("交互") { open(.interaction) }
                }
            } else {
                quickSettingsPanel
            }
        case .fonts:
            ReaderFontPanel(fontOptions: appearance.fontOptions,
                            selectedFontName: ReaderFontOption.normalizedFontName(preferences.fontName),
                            fontWeight: $preferences.fontWeight,
                            onSelectFont: { preferences.fontName = $0.fontName },
                            onOpenAppearanceManager: { appearanceManagerMode = .fonts })
        case .theme: themePanel
        case .paging:
            ReaderPagingPanel(progress: usesPageControls ? bookProgress : progression,
                totalPages: usesPageControls ? chapterCount : visiblePageCount,
                currentPage: usesPageControls ? chapter : visiblePage,
                turnPageType: $preferences.turnPageType,
                pageTurnAnimationEnabled: $preferences.pageTurnAnimationEnabled,
                followsSystemReduceMotion: $preferences.followsSystemReduceMotion,
                onProgressChange: seek, onPreviousChapter: { changeChapter(-1) }, onNextChapter: { changeChapter(1) },
                onShowTutorial: { tutorialPresented = true })
        case .interaction: interactionPanel
        case .speech: speechPanel
        case .more: moreTools
        }
    }
    private var localBrightnessControl: some View {
        ReaderSettingsBrightnessControl(
            brightness: brightnessController.displayedBrightness,
            followsSystemBrightness: brightnessController.followsSystemBrightness,
            onChange: { brightnessController.setManualBrightness($0) },
            onFollowsSystemBrightnessChange: { brightnessController.setFollowsSystemBrightness($0) }
        )
        .padding(.horizontal, AppSpacing.large)
        .padding(.vertical, 10)
    }
    private var interactionPanel: some View {
        ReaderInteractionPanelView(
            style: .readerChrome,
            allowsSourceSwitch: false,
            allowsBookmark: book.format != .pdf,
            supportedSelectionItems: supportedLocalSelectionMenuItems,
            isOriginalEPUB: usesOriginalEPUB,
            onOpenTapZoneEditor: {
                closePanel()
                showsTapZoneEditor = true
            },
            onOpenSelectionMenuEditor: {
                closePanel()
                showsSelectionMenuEditor = true
            },
            onShowTutorial: {
                closePanel()
                tutorialPresented = true
            }
        )
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .environment(\.colorScheme, AppSkinBehavior.active.readerFollowsThemeColorScheme ? (theme.isDark ? .dark : .light) : .dark)
    }
    private var moreTools: some View {
        let actionColumns = Array(repeating: GridItem(.flexible(), spacing: 0), count: (book.format != .pdf && !usesOriginalEPUB) ? 3 : 2)
        return VStack(spacing: 0) {
            if book.format == .txt {
                Button("重新识别目录", action: openChapterEditor)
                .frame(maxWidth: .infinity, minHeight: 44)
                .accessibilityIdentifier("local.catalog.edit")
                ReaderSettingsDivider()
            }
            LazyVGrid(columns: actionColumns, spacing: 0) {
                if book.format != .pdf && !usesOriginalEPUB {
                    ReaderToolbarActionButton(title: String(localized: "自动阅读"), systemImage: "play.circle", action: startAutoRead)
                        .accessibilityIdentifier("reader.autoRead.start")
                        .disabled(!canStartAutoRead)
                }
                ReaderToolbarActionButton(title: "刷新", systemImage: "arrow.clockwise") {
                    retryReading()
                    closePanel()
                    setBars(false)
                }
                .accessibilityIdentifier("local.reader.more.refresh")
                ReaderToolbarActionButton(title: usesOriginalEPUB ? "简洁阅读" : "原书", systemImage: "doc.text", action: openOriginal)
                    .accessibilityIdentifier("local.reader.original")
                if book.format == .txt {
                    ReaderToolbarActionButton(title: "全文搜索", systemImage: "text.magnifyingglass") {
                        closePanel()
                        showsBookSearch = true
                    }
                    .accessibilityIdentifier("local.reader.search")
                }
                ReaderToolbarActionButton(title: "繁简", systemImage: "character.book.closed") {
                    showsFanjianDialog = true
                }
                .accessibilityIdentifier("local.reader.more.fanjian")
            }.padding(.top, AppSpacing.small)
            ReaderSettingsDivider()
            ReaderMoreQuickToggleRow(
                preferences: preferences,
                showsAutoDarkMode: !usesPDFImageLayout,
                autoDarkAccessibilityIdentifier: "local.reader.more.autoDark"
            )
            if usesPDFImageLayout {
                ReaderSettingsDivider()
                HStack(spacing: 0) {
                    ReaderToolbarTextButton(title: "章名", isSelected: preferences.showChapterTitle) { preferences.setPageInfoModuleEnabled(.chapterTitle, !preferences.showChapterTitle) }
                    ReaderSettingsVerticalDivider()
                    ReaderToolbarTextButton(title: "进度", isSelected: preferences.showChapterProgress) { preferences.setPageInfoModuleEnabled(.chapterPage, !preferences.showChapterProgress) }
                    ReaderSettingsVerticalDivider()
                    ReaderToolbarTextButton(title: "百分比", isSelected: preferences.showBookProgress) { preferences.setPageInfoModuleEnabled(.bookProgress, !preferences.showBookProgress) }
                }.padding(.horizontal, 18).padding(.vertical, 10)
                ReaderSettingsDivider()
                HStack(spacing: 0) {
                    ReaderToolbarTextButton(title: "时间", isSelected: preferences.showTime) { preferences.setPageInfoModuleEnabled(.time, !preferences.showTime) }
                    ReaderSettingsVerticalDivider()
                    ReaderToolbarTextButton(title: "电池", isSelected: preferences.showBatteryView) { preferences.setPageInfoModuleEnabled(.batteryIcon, !preferences.showBatteryView) }
                    ReaderSettingsVerticalDivider()
                    ReaderToolbarTextButton(title: "电量", isSelected: preferences.showBatteryLabel) { preferences.setPageInfoModuleEnabled(.batteryLevel, !preferences.showBatteryLabel) }
                }.padding(.horizontal, 18).padding(.vertical, 10)
            }
        }.background(ReaderSettingsStyle.panelBackground)
    }
    private var quickThemes: [ReaderQuickThemeChoice] {
        ReaderQuickThemeChoice.shortcuts(current: theme)
    }

    private var themePanel: some View {
        ReaderThemePanel(
            selectedTheme: theme,
            themeOptions: appearance.themeOptions,
            scopeNotice: usesIsolatedOriginalLayout
                ? "原版版面背景与小说阅读方案独立，调整不会影响小说全局方案。"
                : preferences.activeEditingScopeNotice,
            onSelectTheme: selectTheme,
            onOpenBackgroundManager: { appearanceManagerMode = .backgrounds },
            onError: { message in appearanceMessage = message },
            onToggleDayNight: toggleNight,
            onOpenTypography: { openTypographyEditor() },
            onOpenMore: { open(.more) }
        )
    }
    private func settingsAction(_ title: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack { Text(title); Spacer(); if selected { Image(systemName: "checkmark") } }
                .foregroundStyle(selected ? ReadingChromeStyle.accent : ReadingChromeStyle.iconTint)
                .padding(.horizontal, AppSpacing.large).frame(minHeight: 48).contentShape(Rectangle())
        }.buttonStyle(.plain).overlay(alignment: .bottom) { ReaderSettingsDivider() }
    }
    private var resolvedCatalogChapterID: String? {
        CatalogReadingPosition.chapterID(
            visibleChapterID: currentCatalogChapterID, bookID: LocalBookReadAloudSource.bookID(for: book),
            sourceID: "", speech: speechSession.activeChapterPosition, followsSpeech: followsSpeech,
            chapters: catalogChapters)
    }
    private var catalog: some View {
        CatalogPageView(
            chapters: catalogChapters,
            currentChapterID: frozenCatalogChapterID ?? resolvedCatalogChapterID,
            cachedChapterIDs: catalogChapterIDSet,
            bookmarks: localBookmarks,
            showsBookmarks: supportsLocalBookmarks,
            isLoading: book.format == .pdf && pdf == nil,
            errorMessage: loadingError,
            isReversed: $catalogReversed,
            selectedSegment: $catalogSegment,
            searchText: $catalogSearch,
            onClose: closeCatalogToReading,
            onSelectChapter: { selectCatalogChapter($0) },
            onSelectBookmark: { jumpToLocalBookmark($0) },
            onRefresh: nil,
            onSwitchSource: nil,
            conversionMode: effectiveFanjianMode,
            annotations: annotationController.annotations,
            showsAnnotations: capabilities.showsAnnotations,
            onSelectAnnotation: { entry in jumpToAnnotation(entry) },
            onDeleteAnnotation: { entry in
                let targetID = entry.id
                let bookID = annotationBookID
                guard annotationController.annotations.contains(where: { $0.id == targetID && $0.bookID == bookID }) else {
                    showReaderToast("笔记已不存在")
                    return
                }
                Task {
                    await annotationController.delete(
                        id: targetID,
                        bookID: bookID,
                        repository: container.bookAnnotationRepository,
                        onToast: { showReaderToast($0) }
                    )
                }
            },
            onDeleteBookmark: supportsLocalBookmarks ? { bookmark in
                deleteLocalBookmark(bookmark)
            } : nil,
            onExportAnnotations: exportAnnotations,
            presentationContext: .readerFullscreen,
            isInteractiveDismissing: isCatalogInteractiveDismissing,
            closeButtonSystemImage: nil,
            onEditChapters: book.format == .txt ? openChapterEditor : nil,
            onEditAnnotation: { entry in
                editAnnotation(id: entry.id)
            },
            onExportAnnotation: { entry in
                exportAnnotation(id: entry.id)
            }
        )
    }

    private func editAnnotation(id: String) {
        annotationController.beginEditingExistingAnnotation(
            id: id,
            bookID: annotationBookID,
            bookTitle: book.title,
            onUnavailable: { showReaderToast($0) }
        )
    }

    private func exportAnnotations() {
        exportAnnotations(entries: annotationController.annotations)
    }

    private func exportAnnotation(id: String) {
        guard let entry = annotationController.annotations.first(where: {
            $0.id == id && $0.bookID == annotationBookID
        }) else {
            showReaderToast("笔记已不存在")
            return
        }
        exportAnnotations(entries: [entry])
    }

    private func exportAnnotations(entries: [BookAnnotationEntry]) {
        guard !isAnnotationExporterPresented else { return }
        guard let document = BookExportService.makeAnnotationDocument(
            bookTitle: book.title, author: book.author, entries: entries
        ) else {
            showReaderToast("暂无划线或笔记")
            return
        }
        annotationExportDocument = document
        isAnnotationExporterPresented = true
    }

    private func showReaderToast(_ message: String) {
        readerToast = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if readerToast == message {
                readerToast = nil
            }
        }
    }

    private func jumpToAnnotation(
        _ entry: BookAnnotationEntry,
        isExplicitRetry: Bool = false,
        preservedRollback: LocalReadingPositionSnapshot? = nil
    ) {
        let targetIndex: Int
        if (0..<chapterCount).contains(entry.chapterIndex),
           entry.chapterURL.isEmpty || book.chapters[safeLocal: entry.chapterIndex]?.path == entry.chapterURL {
            targetIndex = entry.chapterIndex
        } else if !entry.chapterURL.isEmpty,
                  let matched = book.chapters.firstIndex(where: { $0.path == entry.chapterURL }) {
            targetIndex = matched
        } else if (0..<chapterCount).contains(entry.chapterIndex) {
            targetIndex = entry.chapterIndex
        } else {
            if isExplicitRetry {
                localCatalogJumpPhase = .failed(title: entry.chapterTitle.isEmpty ? "笔记" : entry.chapterTitle, message: "笔记章节不存在")
            } else {
                showReaderToast("笔记章节不存在")
            }
            return
        }
        let shouldDismissCatalog = panel == .contents || renderedPanel == .contents
        let shouldEstablishWaitingSession = LocalCatalogJumpDecision.shouldEstablishWaitingSession(
            shouldDismissCatalog: shouldDismissCatalog,
            isExplicitRetry: isExplicitRetry
        )
        if shouldDismissCatalog {
            guard !catalogSession.isExiting else { return }
            let frozenID = resolvedCatalogChapterID
            guard closeCatalogToReadingForJump() else { return }
            frozenCatalogChapterID = frozenID
            AppHaptics.selection()
        }
        enterSpeechBrowsing()
        if !isExplicitRetry, targetIndex == chapter, isLocalChapterAlreadyVisible(index: targetIndex, path: nil) {
            cancelLocalCatalogJump()
            let chapterText = paging.chapters[targetIndex]?.text ?? ""
            let resolvedOffset = chapterText.isEmpty
                ? entry.utf16Location
                : (BookAnnotationAnchorResolver.resolveRange(for: entry, in: chapterText)?.location ?? entry.utf16Location)
            textOffset = resolvedOffset
            initialTextOffset = resolvedOffset
            navigationRevision += 1
        } else {
            let targetTitle = entry.chapterTitle.isEmpty
                ? (book.chapters[safeLocal: targetIndex]?.title ?? "第 \(targetIndex + 1) 章")
                : entry.chapterTitle
            let rollback = shouldEstablishWaitingSession
                ? (preservedRollback ?? activeLocalCatalogJump?.rollbackPosition ?? captureReadingPositionSnapshot())
                : nil
            goToChapter(targetIndex, offset: entry.utf16Location, deferProgressSave: shouldEstablishWaitingSession)
            if shouldEstablishWaitingSession {
                beginLocalCatalogJumpWaiting(
                    title: targetTitle,
                    expectedChapterIndex: targetIndex,
                    expectedPath: book.chapters[safeLocal: targetIndex]?.path,
                    retryAction: .annotation(entry),
                    initialShowsChrome: isExplicitRetry,
                    rollbackPosition: rollback
                )
            }
        }
    }
    private func openChapterEditor() {
        Task {
            await library.saveProgress(id: book.id, chapter: chapter, progression: progression, resourcePath: resourcePath, textOffset: textOffset)
            showsChapterEditor = true
        }
    }
    private var currentCatalogChapterID: String? {
        if book.format == .pdf {
            return catalogChapters.first(where: { $0.url == "pdf-page-\(chapter)" })?.id
        }
        let current = resourcePath ?? book.chapters[safeLocal: chapter]?.path
        if book.format == .txt, let item = catalogChapters[safeLocal: chapter], item.url == current {
            return item.id
        }
        let exact = catalogChapters.first(where: { $0.url == current || (!usesOriginalEPUB && $0.url == targetPath) })
        if let exact { return exact.id }
        guard let current else { return nil }
        let document = LocalBookFiles.documentPath(current)
        if let entry = catalogChapters.first(where: { LocalBookFiles.documentPath($0.url) == document }) {
            return entry.id
        }
        guard let path = try? LocalBookFiles.relativeURL(current, in: root).standardizedFileURL.path else { return nil }
        return catalogChapters.first(where: {
            (try? LocalBookFiles.relativeURL($0.url, in: root).standardizedFileURL.path) == path
        })?.id
    }
    private func reloadCatalogChapters() {
        let items = makeCatalogChapters()
        catalogChapters = items
        catalogChapterIDSet = Set(items.map(\.id))
    }

    private func makeCatalogChapters() -> [ChapterItem] {
        if book.format == .pdf {
            return Self.pdfChapters(bookID: book.id, pageCount: chapterCount, outline: pdfOutline)
        }
        return book.catalogEntries.enumerated().map { index, item in
            ChapterItem(sourceID: "local", title: item.title, url: item.path, bookUrl: book.id, index: index)
        }
    }

    private func followInlineBookLink(_ path: String) {
        enterSpeechBrowsing()
        _ = openBookResource(path)
    }

    private func isLocalChapterAlreadyVisible(index: Int, path: String?) -> Bool {
        guard loadingError == nil, paging.error == nil, webError == nil, chapter == index else {
            return false
        }
        if usesOriginalEPUB {
            guard let ready = lastVisibleOriginalEPUBReady,
                  ready.navigationRevision == navigationRevision,
                  LocalEPUBReadinessPolicy.evaluate(ready) == .ready else {
                return false
            }
            if let path, let targetURL = try? LocalBookFiles.resource(path, in: root) {
                var targetComponents = URLComponents(url: targetURL, resolvingAgainstBaseURL: true)
                let targetFragment = targetComponents?.fragment
                targetComponents?.fragment = nil
                targetComponents?.query = nil
                let targetDoc = targetComponents?.url?.standardizedFileURL.path ?? targetURL.standardizedFileURL.path
                return ready.documentURL.standardizedFileURL.path == targetDoc && ready.fragment == targetFragment
            }
            return true
        }
        guard let content = paging.chapters[index],
              content.pdfDisplayMode == pdfDisplayMode,
              lastVisibleLocalChapterIndex == index else {
            return false
        }
        if let path, path != targetPath, path != resourcePath {
            return false
        }
        return true
    }

    private func captureReadingPositionSnapshot() -> LocalReadingPositionSnapshot {
        let hasConfirmed: Bool
        if usesOriginalEPUB {
            hasConfirmed = loadingError == nil
                && webError == nil
                && lastVisibleOriginalEPUBReady.map { LocalEPUBReadinessPolicy.evaluate($0) == .ready } == true
        } else {
            hasConfirmed = loadingError == nil
                && paging.error == nil
                && paging.chapters[chapter]?.pdfDisplayMode == pdfDisplayMode
        }
        return LocalReadingPositionSnapshot(
            chapter: chapter,
            progression: progression,
            resourcePath: resourcePath,
            targetPath: targetPath,
            originalTargetPath: originalTargetPath,
            textOffset: textOffset,
            initialTextOffset: initialTextOffset,
            legacyProgress: legacyProgress,
            jumpToLastPage: jumpToLastPage,
            visiblePage: visiblePage,
            visiblePageCount: visiblePageCount,
            lastVisibleLocalChapterIndex: lastVisibleLocalChapterIndex,
            lastVisibleOriginalEPUBReady: lastVisibleOriginalEPUBReady,
            hasConfirmedContent: hasConfirmed,
            navigationRevision: navigationRevision
        )
    }

    private func restoreReadingPositionSnapshot(_ snapshot: LocalReadingPositionSnapshot) {
        progressSaveTask?.cancel()
        progressSaveTask = nil
        paging.cancelPendingLoad()
        chapter = snapshot.chapter
        progression = snapshot.progression
        resourcePath = snapshot.resourcePath
        targetPath = snapshot.targetPath
        originalTargetPath = snapshot.originalTargetPath
        textOffset = snapshot.textOffset
        initialTextOffset = snapshot.initialTextOffset
        legacyProgress = snapshot.legacyProgress
        jumpToLastPage = snapshot.jumpToLastPage
        visiblePage = snapshot.visiblePage
        visiblePageCount = snapshot.visiblePageCount
        lastVisibleLocalChapterIndex = snapshot.lastVisibleLocalChapterIndex
        lastVisibleOriginalEPUBReady = snapshot.lastVisibleOriginalEPUBReady
        loadingError = nil
        webError = nil
        navigationRevision += 1
        lastScheduledProgressKey = progressSaveKey
    }

    private func beginLocalCatalogJumpWaiting(
        title: String,
        expectedChapterIndex: Int,
        expectedPath: String?,
        retryAction: LocalCatalogJumpTarget.RetryAction,
        initialShowsChrome: Bool = false,
        rollbackPosition: LocalReadingPositionSnapshot? = nil
    ) {
        cancelLocalCatalogJump(restoreRollback: false)
        let generation = localCatalogJumpGeneration
        let expectedDocPath: String? = {
            guard usesOriginalEPUB else { return nil }
            let rawPath = expectedPath ?? book.chapters[safeLocal: expectedChapterIndex]?.path
            guard let rawPath, let resolved = try? LocalBookFiles.resource(rawPath, in: root) else { return nil }
            var comps = URLComponents(url: resolved, resolvingAgainstBaseURL: true)
            comps?.fragment = nil
            comps?.query = nil
            return (comps?.url ?? resolved).standardizedFileURL.path
        }()
        let target = LocalCatalogJumpTarget(
            generation: generation,
            title: title,
            expectedChapterIndex: expectedChapterIndex,
            expectedNavigationRevision: navigationRevision,
            expectedOriginalDocumentPath: expectedDocPath,
            usesOriginalEPUB: usesOriginalEPUB,
            retryAction: retryAction,
            rollbackPosition: rollbackPosition
        )
        activeLocalCatalogJump = target
        localCatalogJumpPhase = .waiting(title: title, showsChrome: initialShowsChrome)

        if !initialShowsChrome {
            localCatalogJumpChromeRevealTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, activeLocalCatalogJump?.generation == generation else { return }
                if case .waiting(let currentTitle, false) = localCatalogJumpPhase {
                    localCatalogJumpPhase = .waiting(title: currentTitle, showsChrome: true)
                }
            }
        }
        let timeoutNanoseconds: UInt64 = usesOriginalEPUB ? 6_000_000_000 : 5_000_000_000
        localCatalogJumpSafetyTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled, activeLocalCatalogJump?.generation == generation else { return }
            if !target.usesOriginalEPUB,
               loadingError == nil,
               paging.error == nil,
               chapter == target.expectedChapterIndex,
               paging.chapters[chapter]?.pdfDisplayMode == pdfDisplayMode {
                lastVisibleLocalChapterIndex = chapter
                finishLocalCatalogJumpReveal(generation: generation)
                return
            }
            let message = loadingError ?? paging.error ?? webError ?? "章节加载超时，请重试或返回目录"
            handleLocalCatalogJumpErrorIfNeeded(message)
        }
    }

    private func completeLocalCatalogJumpForReflow(chapterIndex: Int) {
        guard let target = activeLocalCatalogJump,
              !target.usesOriginalEPUB,
              target.expectedChapterIndex == chapterIndex,
              chapter == chapterIndex,
              loadingError == nil,
              paging.error == nil else {
            return
        }
        finishLocalCatalogJumpReveal(generation: target.generation)
    }

    private func completeLocalCatalogJumpForOriginalEPUB(_ signal: LocalEPUBReadySignal) {
        guard let target = activeLocalCatalogJump,
              target.usesOriginalEPUB,
              signal.navigationRevision == target.expectedNavigationRevision,
              loadingError == nil,
              webError == nil else {
            return
        }
        if let expectedDoc = target.expectedOriginalDocumentPath,
           signal.documentURL.standardizedFileURL.path != expectedDoc {
            return
        }
        switch LocalEPUBReadinessPolicy.evaluate(signal) {
        case .ready:
            finishLocalCatalogJumpReveal(generation: target.generation)
        case .failed(let message):
            handleLocalCatalogJumpErrorIfNeeded(message)
        }
    }

    private func handleLocalCatalogJumpErrorIfNeeded(_ message: String) {
        guard let target = activeLocalCatalogJump else { return }
        localCatalogJumpChromeRevealTask?.cancel()
        localCatalogJumpChromeRevealTask = nil
        localCatalogJumpSafetyTask?.cancel()
        localCatalogJumpSafetyTask = nil
        container.logger.log(
            "localCatalogJump failed bookID=\(book.id) format=\(book.format.rawValue) originalEPUB=\(usesOriginalEPUB) chapter=\(chapter) target=\(target.expectedChapterIndex) rev=\(navigationRevision) reason=\(message)",
            category: "reader",
            storeInMemory: true
        )
        localCatalogJumpPhase = .failed(title: target.title, message: message)
    }

    private func finishLocalCatalogJumpReveal(generation: Int) {
        guard activeLocalCatalogJump?.generation == generation else { return }
        localCatalogJumpChromeRevealTask?.cancel()
        localCatalogJumpChromeRevealTask = nil
        localCatalogJumpSafetyTask?.cancel()
        localCatalogJumpSafetyTask = nil
        activeLocalCatalogJump = nil
        localCatalogJumpPhase = nil
        // 目标真正落页后再确认保存新进度，避免加载中断或失败污染书架进度。
        scheduleProgressSave()
    }

    private func cancelLocalCatalogJump(restoreRollback: Bool = false) {
        let rollback = restoreRollback ? activeLocalCatalogJump?.rollbackPosition : nil
        localCatalogJumpGeneration += 1
        localCatalogJumpChromeRevealTask?.cancel()
        localCatalogJumpChromeRevealTask = nil
        localCatalogJumpSafetyTask?.cancel()
        localCatalogJumpSafetyTask = nil
        activeLocalCatalogJump = nil
        localCatalogJumpPhase = nil
        if let rollback {
            restoreReadingPositionSnapshot(rollback)
        }
    }

    private func cancelLocalCatalogJumpByUser() {
        let hadConfirmedRollback = activeLocalCatalogJump?.rollbackPosition?.hasConfirmedContent == true
        cancelLocalCatalogJump(restoreRollback: true)
        if !hadConfirmedRollback {
            open(.contents)
        }
    }

    private func retryLocalCatalogJump() {
        guard let target = activeLocalCatalogJump else { return }
        let rollback = target.rollbackPosition
        loadingError = nil
        webError = nil
        paging.cancelPendingLoad()
        retryRevision += 1
        switch target.retryAction {
        case .chapter(let item):
            selectCatalogChapter(item, isExplicitRetry: true, preservedRollback: rollback)
        case .bookmark(let bookmark):
            jumpToLocalBookmark(bookmark, isExplicitRetry: true, preservedRollback: rollback)
        case .annotation(let entry):
            jumpToAnnotation(entry, isExplicitRetry: true, preservedRollback: rollback)
        }
    }

    private func returnToCatalogFromLocalJumpFailure() {
        cancelLocalCatalogJump(restoreRollback: true)
        open(.contents)
    }

    private func selectCatalogChapter(
        _ item: ChapterItem,
        isExplicitRetry: Bool = false,
        preservedRollback: LocalReadingPositionSnapshot? = nil
    ) {
        let shouldDismissCatalog = panel == .contents || renderedPanel == .contents
        let shouldEstablishWaitingSession = LocalCatalogJumpDecision.shouldEstablishWaitingSession(
            shouldDismissCatalog: shouldDismissCatalog,
            isExplicitRetry: isExplicitRetry
        )
        if shouldDismissCatalog && catalogSession.isExiting { return }
        if book.format == .pdf || book.format == .txt {
            guard (0..<chapterCount).contains(item.index) else {
                if isExplicitRetry {
                    localCatalogJumpPhase = .failed(title: item.title, message: "章节不存在")
                } else {
                    showReaderToast("章节不存在")
                }
                return
            }
            if shouldDismissCatalog {
                let frozenID = resolvedCatalogChapterID
                guard closeCatalogToReadingForJump() else { return }
                frozenCatalogChapterID = frozenID
                AppHaptics.selection()
            }
            enterSpeechBrowsing()
            if !isExplicitRetry, isLocalChapterAlreadyVisible(index: item.index, path: nil) {
                cancelLocalCatalogJump()
            } else {
                let rollback = shouldEstablishWaitingSession
                    ? (preservedRollback ?? activeLocalCatalogJump?.rollbackPosition ?? captureReadingPositionSnapshot())
                    : nil
                goToChapter(item.index, deferProgressSave: shouldEstablishWaitingSession)
                if shouldEstablishWaitingSession {
                    beginLocalCatalogJumpWaiting(
                        title: item.title,
                        expectedChapterIndex: item.index,
                        expectedPath: nil,
                        retryAction: .chapter(item),
                        initialShowsChrome: isExplicitRetry,
                        rollbackPosition: rollback
                    )
                }
            }
            return
        }

        // EPUB 先解析 spine、片段、独立资源或原始 WebView；无效锚点留在目录提示。
        do {
            let resolved = try LocalBookNavigationTarget.resolve(item.url, book: book, root: root)
            if shouldDismissCatalog {
                let frozenID = resolvedCatalogChapterID
                guard closeCatalogToReadingForJump() else { return }
                frozenCatalogChapterID = frozenID
                AppHaptics.selection()
            }
            enterSpeechBrowsing()
            switch resolved {
            case .chapter(let index):
                if !isExplicitRetry, isLocalChapterAlreadyVisible(index: index, path: item.url) {
                    cancelLocalCatalogJump()
                } else {
                    let rollback = shouldEstablishWaitingSession
                        ? (preservedRollback ?? activeLocalCatalogJump?.rollbackPosition ?? captureReadingPositionSnapshot())
                        : nil
                    goToChapter(index, path: item.url, deferProgressSave: shouldEstablishWaitingSession)
                    if shouldEstablishWaitingSession {
                        beginLocalCatalogJumpWaiting(
                            title: item.title,
                            expectedChapterIndex: index,
                            expectedPath: item.url,
                            retryAction: .chapter(item),
                            initialShowsChrome: isExplicitRetry,
                            rollbackPosition: rollback
                        )
                    }
                }
            case .resource:
                cancelLocalCatalogJump()
                webError = nil
                originalResourcePath = item.url
                originalPresented = true
            }
        } catch {
            frozenCatalogChapterID = nil
            webError = error.localizedDescription
            if isExplicitRetry {
                localCatalogJumpPhase = .failed(title: item.title, message: error.localizedDescription)
            } else {
                showReaderToast(error.localizedDescription)
            }
        }
    }

    private func followOriginalLink(_ path: String) {
        enterSpeechBrowsing()
        let origin = usesOriginalEPUB && !originalPresented
            ? OriginalLinkOrigin(chapter: chapter, progression: progression, resourcePath: resourcePath, textOffset: textOffset)
            : nil
        if openBookResource(path), usesOriginalEPUB && originalResourcePath == nil {
            originalPresented = false
            originalLinkOrigin = origin
        }
    }

    private func returnFromOriginalLink() {
        guard let origin = originalLinkOrigin else { return }
        goToChapter(origin.chapter, path: origin.resourcePath)
        progression = origin.progression
        textOffset = origin.textOffset
    }

    private func showOriginalFootnote(_ path: String) {
        guard usesOriginalEPUB, originalFootnote == nil, originalImagePreview == nil,
              !originalPresented, !isClosingEPUB else { return }
        if let url = try? LocalBookFiles.resource(path, in: root), url.fragment?.isEmpty == false,
           FileManager.default.isReadableFile(atPath: url.path) {
            originalFootnote = LocalEPUBFootnote(path: path, url: url)
        } else {
            followOriginalLink(path)
        }
    }

    private func finishOriginalFootnote() {
        if let deferredFootnoteLink {
            self.deferredFootnoteLink = nil
            followOriginalLink(deferredFootnoteLink)
        } else {
            footnoteFocusRevision += 1
        }
    }

    private func showOriginalImage(_ image: LocalEPUBImageReference?, fillsViewport: Bool) {
        guard usesOriginalEPUB, panel == nil, !originalPresented, originalFootnote == nil,
              originalImagePreview == nil, !isClosingEPUB else { return }
        if fillsViewport || image == nil {
            originalImageInToolbar = image
            setBars(true)
        } else {
            setBars(false)
            originalImagePreview = image
        }
    }

    private func openBookResource(_ path: String) -> Bool {
        do {
            switch try LocalBookNavigationTarget.resolve(path, book: book, root: root) {
            case .chapter(let index):
                goToChapter(index, path: path)
            case .resource:
                webError = nil
                originalResourcePath = path
                originalPresented = true
            }
            return true
        } catch {
            webError = error.localizedDescription
            return false
        }
    }

    private var canStartAutoRead: Bool {
        book.format != .pdf && !usesOriginalEPUB && paging.chapters[chapter] != nil && paging.error == nil && loadingError == nil
    }

    private func startAutoRead() {
        guard canStartAutoRead, scenePhase == .active else { return }
        enterSpeechBrowsing()
        closePanel()
        setBars(false)
        autoReadSession.start()
    }

    private func openAutoReadChapter(_ index: Int) async -> Bool {
        let transform = ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
        guard (0..<chapterCount).contains(index), await paging.prepareChapter(index, transform: transform, pdfDisplayMode: pdfDisplayMode),
              !Task.isCancelled else { return false }
        goToChapter(index, fromAutoRead: true)
        return true
    }

    private func goToChapter(
        _ index: Int,
        path: String? = nil,
        offset: Int? = 0,
        pageIndex: Int = 0,
        lastPage: Bool = false,
        fromAutoRead: Bool = false,
        deferProgressSave: Bool = false
    ) {
        guard (0..<chapterCount).contains(index) else { return }
        slideLoad.pending = nil
        if !fromAutoRead { autoReadSession.pause() }
        if !deferProgressSave && activeLocalCatalogJump == nil && book.format != .epub { save() }
        if deferProgressSave {
            progressSaveTask?.cancel()
            progressSaveTask = nil
        }
        let isSameChapter = (chapter == index)
        let targetPage = lastPage ? 0 : max(pageIndex, 0)
        let targetOffset = lastPage ? nil : offset.map { max($0, 0) }
        chapter = index
        targetPath = path
        originalTargetPath = path
        originalResourcePath = nil
        originalLinkOrigin = nil
        resourcePath = path ?? book.chapters[safeLocal: index]?.path
        textOffset = usesOriginalEPUB ? nil : targetOffset
        initialTextOffset = targetOffset
        legacyProgress = nil
        jumpToLastPage = lastPage
        progression = 0
        visiblePage = usesOriginalEPUB ? 0 : targetPage
        if !isSameChapter {
            visiblePageCount = 1
        }
        navigationRevision += 1
        webError = nil
        if usesOriginalEPUB { loadingError = nil }
        if !deferProgressSave {
            scheduleProgressSave()
        }
    }
    private var originalSheetTitle: String {
        if originalResourcePath == nil, let currentTitle = book.chapters[safeLocal: chapter]?.title, !currentTitle.isEmpty {
            return currentTitle
        }
        return "原书页面"
    }
    private func stepOriginalChapter(_ delta: Int) {
        originalResourcePath = nil
        if (0..<chapterCount).contains(chapter + delta) {
            changeChapter(delta)
        } else if delta < 0 {
            goToChapter(0)
        } else {
            goToChapter(max(0, chapterCount - 1))
        }
    }
    private func turnAtEdge(_ step: Int) {
        let request = slideLoad.pending
        let target = chapter + step
        guard (0..<chapterCount).contains(target) else { slideLoad.pending = nil; return }
        request?.target = target
        changeChapter(step, lastPage: step < 0)
        // 本地书没有独立网络回调，加载失败会进入错误页，成功仍须等目标页落定。
        if let request {
            slideLoad.pending = request
            slideLoad.finish(request, success: true)
        }
    }

    private func changeChapter(_ delta: Int, lastPage: Bool = false) {
        guard (0..<chapterCount).contains(chapter + delta) else { return }
        enterSpeechBrowsing()
        goToChapter(chapter + delta, lastPage: lastPage)
    }

    private func retryReading() {
        if usesOriginalEPUB { originalTargetPath = resourcePath }
        loadingError = nil
        webError = nil
        retryRevision += 1
        syncLocalReadingSession()
    }

    private var progressSaveKey: String {
        "\(chapter)|\(textOffset ?? -1)|\(progression)|\(resourcePath ?? "")|\(pdf != nil)"
    }

    /// 进度延时合并写：800ms 内有新位置就重新计时，只有停稳后才写一次（与在线节奏一致）。
    /// 目录跳转尚未真正落页前挂起写入，避免失败或取消污染书架进度。
    private func scheduleProgressSave() {
        guard !catalogWasRebuilt, activeLocalCatalogJump == nil else { return }
        guard book.format != .pdf || pdf != nil else { return }
        let key = progressSaveKey
        guard key != lastScheduledProgressKey else { return }
        lastScheduledProgressKey = key
        let savedChapter = chapter, savedProgress = progression, savedPath = resourcePath, savedOffset = textOffset
        progressSaveTask?.cancel()
        progressSaveTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await library.saveProgress(id: book.id, chapter: savedChapter, progression: savedProgress, resourcePath: savedPath, textOffset: savedOffset)
        }
    }

    /// 立即落盘：离场、切后台和退出阅读器时用（取消等待中的合并写，写完刷新书架进度）。
    /// 若存在未确认落页的目录跳转，写入跳转前的回滚位置，绝不保存未确认目标章。
    private func save() {
        guard !catalogWasRebuilt else { return }
        guard book.format != .pdf || pdf != nil else { return }
        progressSaveTask?.cancel()
        progressSaveTask = nil
        let rollback = activeLocalCatalogJump?.rollbackPosition
        let savedChapter = rollback?.chapter ?? chapter
        let savedProgress = rollback?.progression ?? progression
        let savedPath = rollback?.resourcePath ?? resourcePath
        let savedOffset = rollback?.textOffset ?? textOffset
        if rollback == nil {
            lastScheduledProgressKey = progressSaveKey
        }
        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
        func finishBackgroundTask() {
            guard backgroundTask != .invalid else { return }
            let task = backgroundTask
            backgroundTask = .invalid
            UIApplication.shared.endBackgroundTask(task)
        }
        if UIApplication.shared.applicationState != .active {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "mtsk.localreader.flush") {
                finishBackgroundTask()
            }
        }
        Task {
            await library.saveProgress(id: book.id, chapter: savedChapter, progression: savedProgress, resourcePath: savedPath, textOffset: savedOffset, refreshShelf: true)
            finishBackgroundTask()
        }
    }
    private var supportedLocalCustomSwipeActions: Set<ReaderSwipeGestureAction> {
        ReaderSwipeGestureConfiguration.localSupportedActions(supportsBookmarks: supportsLocalBookmarks)
    }

    private var currentLocalBookmarkChapterURL: String {
        paging.chapters[chapter]?.path
            ?? book.chapters[safeLocal: chapter]?.path
            ?? "local-chapter-\(chapter)"
    }

    private func loadLocalBookmarks() async {
        guard book.format != .pdf, !isWritingLocalBookmark else { return }
        let revision = localBookmarkRevision
        let bookID = annotationBookID
        guard let entries = try? await container.bookmarkRepository.fetch(bookID: bookID),
              !Task.isCancelled, revision == localBookmarkRevision, bookID == annotationBookID else { return }
        localBookmarks = entries
        loadedLocalBookmarksBookID = bookID
        syncLocalBookmarkStatus()
    }

    private var currentLocalPageRange: ReaderPageRange? {
        guard !usesOriginalEPUB, let start = textOffset ?? initialTextOffset else { return nil }
        return ReaderPageRange(location: max(start, 0), length: max(currentPageUTF16Length, 1))
    }

    private var currentLocalBookmarkEntry: BookmarkEntry? {
        guard supportsLocalBookmarks else { return nil }
        let currentURL = currentLocalBookmarkChapterURL
        return ReaderBookmarkController.entry(
            in: localBookmarks,
            chapterURL: currentURL,
            pageIndex: visiblePage,
            pageRange: currentLocalPageRange,
            currentChapterURL: currentURL
        )
    }

    private func syncLocalBookmarkStatus() {
        isBookmarked = currentLocalBookmarkEntry != nil
    }

    private func toggleLocalBookmark() {
        guard supportsLocalBookmarks, !isWritingLocalBookmark else { return }
        guard loadedLocalBookmarksBookID == annotationBookID else {
            showReaderToast("书签尚未加载，请稍后重试")
            Task { await loadLocalBookmarks() }
            return
        }
        if let existing = currentLocalBookmarkEntry {
            deleteLocalBookmark(existing)
            return
        }

        let offset = usesOriginalEPUB ? nil : textOffset ?? initialTextOffset
        let chapterText = paging.chapters[chapter]?.text ?? ""
        let anchor: BookmarkContentAnchor
        if let offset {
            anchor = chapterText.isEmpty
                ? BookmarkContentAnchor(utf16Offset: offset, quote: "", prefix: "", suffix: "")
                : BookmarkAnchorResolver.capture(in: chapterText, utf16Offset: offset)
        } else {
            anchor = .empty
        }
        let entry = ReaderBookmarkController.makeEntry(
            bookID: annotationBookID, bookTitle: book.title, chapterURL: currentLocalBookmarkChapterURL,
            chapterTitle: title, pageIndex: max(visiblePage, 0), anchor: anchor
        )
        isWritingLocalBookmark = true
        localBookmarkRevision += 1
        Task {
            defer { isWritingLocalBookmark = false }
            do {
                try await container.bookmarkRepository.save(entry)
                guard entry.bookID == annotationBookID else { return }
                localBookmarks.removeAll { $0.id == entry.id }
                localBookmarks.insert(entry, at: 0)
                syncLocalBookmarkStatus()
                showReaderToast("已添加书签")
            } catch {
                showReaderToast("书签保存失败：\(error.localizedDescription)")
            }
        }
    }

    private func deleteLocalBookmark(_ bookmark: BookmarkEntry) {
        guard !isWritingLocalBookmark, bookmark.bookID == annotationBookID else { return }
        isWritingLocalBookmark = true
        localBookmarkRevision += 1
        Task {
            defer { isWritingLocalBookmark = false }
            do {
                try await container.bookmarkRepository.remove(
                    bookID: bookmark.bookID,
                    chapterURL: bookmark.chapterURL,
                    pageIndex: bookmark.pageIndex,
                    utf16Offset: bookmark.anchor.utf16Offset
                )
                guard bookmark.bookID == annotationBookID else { return }
                localBookmarks.removeAll { $0.id == bookmark.id }
                syncLocalBookmarkStatus()
                showReaderToast("已移除书签")
            } catch {
                showReaderToast("书签删除失败：\(error.localizedDescription)")
            }
        }
    }

    private func jumpToLocalBookmark(
        _ bookmark: BookmarkEntry,
        isExplicitRetry: Bool = false,
        preservedRollback: LocalReadingPositionSnapshot? = nil
    ) {
        let shouldDismissCatalog = panel == .contents || renderedPanel == .contents
        let shouldEstablishWaitingSession = LocalCatalogJumpDecision.shouldEstablishWaitingSession(
            shouldDismissCatalog: shouldDismissCatalog,
            isExplicitRetry: isExplicitRetry
        )
        if shouldDismissCatalog && catalogSession.isExiting { return }
        let targetIndex: Int? = LocalBookBookmarkController.chapterIndex(for: bookmark, in: book) ?? {
            if bookmark.chapterURL.hasPrefix("local-chapter-"),
               let parsed = Int(bookmark.chapterURL.dropFirst("local-chapter-".count)),
               (0..<chapterCount).contains(parsed) {
                return parsed
            }
            if let item = catalogChapters.first(where: { $0.url == bookmark.chapterURL }),
               (0..<chapterCount).contains(item.index) {
                return item.index
            }
            return nil
        }()
        guard let targetIndex else {
            if isExplicitRetry {
                localCatalogJumpPhase = .failed(title: bookmark.chapterTitle.isEmpty ? "书签" : bookmark.chapterTitle, message: "书签章节不存在")
            } else {
                showReaderToast("书签章节不存在")
            }
            return
        }
        let target = LocalBookmarkNavigationTarget.resolve(
            bookmark: bookmark,
            chapterIndex: targetIndex,
            chapterText: paging.chapters[targetIndex]?.text,
            usesOriginalEPUB: usesOriginalEPUB
        )
        if shouldDismissCatalog {
            let frozenID = resolvedCatalogChapterID
            guard closeCatalogToReadingForJump() else { return }
            frozenCatalogChapterID = frozenID
            AppHaptics.selection()
        }
        enterSpeechBrowsing()
        let alreadyVisible = !isExplicitRetry && isLocalChapterAlreadyVisible(index: target.chapterIndex, path: nil)
        if shouldEstablishWaitingSession && alreadyVisible {
            cancelLocalCatalogJump()
            goToChapter(
                target.chapterIndex,
                offset: target.initialTextOffset,
                pageIndex: target.pageIndex
            )
            return
        }
        let rollback = shouldEstablishWaitingSession
            ? (preservedRollback ?? activeLocalCatalogJump?.rollbackPosition ?? captureReadingPositionSnapshot())
            : nil
        goToChapter(
            target.chapterIndex,
            offset: target.initialTextOffset,
            pageIndex: target.pageIndex,
            deferProgressSave: shouldEstablishWaitingSession
        )
        if shouldEstablishWaitingSession {
            let targetTitle = bookmark.chapterTitle.isEmpty
                ? (book.chapters[safeLocal: target.chapterIndex]?.title ?? "第 \(target.chapterIndex + 1) 章")
                : bookmark.chapterTitle
            beginLocalCatalogJumpWaiting(
                title: targetTitle,
                expectedChapterIndex: target.chapterIndex,
                expectedPath: book.chapters[safeLocal: target.chapterIndex]?.path,
                retryAction: .bookmark(bookmark),
                initialShowsChrome: isExplicitRetry,
                rollbackPosition: rollback
            )
        }
    }

    private var localFilterBookScope: ReaderFilterBookScope? {
        guard book.format != .pdf else { return nil }
        return ReaderFilterBookScope(
            sourceID: "local",
            context: [
                "bookName": book.title,
                "author": book.author ?? "",
                "bookUrl": book.id
            ]
        )
    }

    private func deduplicatingLeadingTitle(for chapterIndex: Int) -> String? {
        guard book.format != .pdf, !usesPageControls else { return nil }
        let raw = chapterTitle(at: chapterIndex)
        let transform = ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
        return transform == .original ? raw : ReadAloudTextConverter.convert(raw, mode: transform)
    }

    private func filteredLocalContent(
        for content: LocalBookPublicationChapter,
        chapterIndex: Int
    ) -> ReaderContentFilter.FilteredTextResult {
        filteredLocalContent(text: content.text, anchors: content.anchors, chapterIndex: chapterIndex)
    }

    private func filteredLocalContent(
        text: String,
        anchors: [String: Int],
        chapterIndex: Int,
        filter: ReaderContentFilter? = nil
    ) -> ReaderContentFilter.FilteredTextResult {
        LocalBookFilteredContentResolver.resolve(
            text: text,
            anchors: anchors,
            filter: filter ?? ReaderContentFilterSnapshot.shared.snapshot.filter.forBook(localFilterBookScope),
            allowsFilter: book.format != .pdf,
            deduplicatingLeadingTitle: deduplicatingLeadingTitle(for: chapterIndex)
        )
    }

    private func localChapterContentRevision(_ content: LocalBookPublicationChapter) -> String {
        let base = content.contentRevision(
            bookID: book.id,
            textTransform: preferences.fanjianMode,
            retry: retryRevision
        )
        guard book.format != .pdf else { return base }
        return "\(base)-f\(contentFilterRevision)"
    }

    private var supportedLocalSelectionMenuItems: Set<ReaderSelectionMenuItem> {
        var items = Set(ReaderSelectionMenuItem.allCases)
        if book.format != .txt {
            items.remove(.searchInBook)
        }
        if book.format == .pdf {
            items.remove(.filterContent)
        }
        return items
    }

    private var allowsCustomLocalSwipeGestures: Bool {
        !barsVisible && panel == nil && !usesOriginalEPUB && !isClosingEPUB
    }

    private var currentSwipeActionContext: ReaderSwipeActionContext {
        ReaderSwipeActionContext(
            isBookmarked: isBookmarked,
            isDarkMode: theme.isDark,
            isMenuVisible: barsVisible,
            willPauseReadAloud: false,
            isReadAloudActive: isPlayingCurrentBook
        )
    }

    private func updateSwipeGestureHint(_ state: ReaderSwipeGestureHintState?) {
        swipeGestureFeedback.updateHint(state)
    }

    private func handleChromeRightSwipeExit() {
        guard let decision = swipeGestureFeedback.resolveChromeRightSwipeExit(
            isAllowed: barsVisible && panel == nil && !isClosingEPUB
        ) else { return }
        if decision.shouldEmitHaptic {
            AppHaptics.light()
        }
        finish()
    }

    private func handleCustomSwipeGesture(_ direction: ReaderSwipeDirection, action: ReaderSwipeGestureAction) {
        guard let decision = swipeGestureFeedback.resolveExecution(
            action: action,
            isAllowed: allowsCustomLocalSwipeGestures,
            supportedActions: supportedLocalCustomSwipeActions
        ) else { return }
        if decision.shouldEmitHaptic {
            AppHaptics.light()
        }
        switch decision.action {
        case .exitReader:
            finish()
        case .toggleBookmark:
            toggleLocalBookmark()
        case .openCatalog:
            open(.contents)
        case .toggleNightMode:
            toggleNight()
        case .toggleReadAloud:
            if isPlayingCurrentBook {
                open(.speech)
            } else {
                chooseListeningMode { startListening(); open(.speech) }
            }
        case .toggleMenu:
            setBars(!barsVisible)
        case .none, .openSourceSwitch:
            break
        }
    }

    private var isCurrentNativeContentReady: Bool {
        paging.chapters[chapter]?.pdfDisplayMode == pdfDisplayMode
    }

    private func canTrackLocalReadingSession(phase: ScenePhase? = nil) -> Bool {
        let isSceneActive = (phase ?? scenePhase) == .active
        let isViewVisible = isReaderVisible && typographyEditorSession == nil
        if usesOriginalEPUB {
            return ReadingSessionPolicy.canTrack(
                isSceneActive: isSceneActive,
                isViewVisible: isViewVisible,
                isClosing: isClosingEPUB,
                hasBlockingError: loadingError != nil || webError != nil,
                hasReadableContent: originalEPUBURL != nil
            )
        }
        return ReadingSessionPolicy.canTrack(
            isSceneActive: isSceneActive,
            isViewVisible: isViewVisible,
            isClosing: isClosingEPUB,
            hasBlockingError: loadingError != nil || paging.error != nil,
            hasReadableContent: (book.format != .pdf || pdf != nil) && isCurrentNativeContentReady
        )
    }

    private func syncLocalReadingSession(phase: ScenePhase? = nil) {
        readingSession.sync(
            bookID: annotationBookID,
            bookTitle: book.title,
            canTrack: canTrackLocalReadingSession(phase: phase)
        )
    }

    private func finish() {
        isReaderVisible = false
        readingSession.end()
        autoReadSession.end()
        if book.format == .epub {
            guard !isClosingEPUB else { return }
            isClosingEPUB = true
            progressSaveTask?.cancel()
            Task {
                await library.saveProgress(id: book.id, chapter: chapter, progression: progression,
                    resourcePath: resourcePath, textOffset: textOffset, refreshShelf: true)
                closeReader()
            }
            return
        }
        save()
        closeReader()
    }

    private func closeReader() {
        // 从书架翻书进来的先合上封面再收起。
        if bookCloseAction?() == true { return }
        dismiss()
    }
    private var readerAlignment: NSTextAlignment {
        switch preferences.alignmentRaw {
        case 1: return .center
        case 2: return .right
        case 3: return .justified
        default: return .left
        }
    }
    private struct PDFOutlineRow: Identifiable {
        let id: String
        let title: String
        let page: Int
        let depth: Int
    }
    nonisolated static func pdfCatalog(for book: LocalBook, in directory: URL? = nil) -> [ChapterItem]? {
        guard book.format == .pdf else { return nil }
        let url = (directory ?? LocalBookFiles.directory(book.id)).appendingPathComponent("original.pdf")
        guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0 else { return nil }
        return pdfChapters(bookID: book.id, pageCount: document.pageCount, outline: outlineRows(document))
    }

    nonisolated private static func pdfChapters(bookID: String, pageCount: Int, outline: [PDFOutlineRow]) -> [ChapterItem] {
        let titles = Dictionary(outline.map { ($0.page, $0.title) }, uniquingKeysWith: { first, _ in first })
        return (0..<pageCount).map { page in
            ChapterItem(sourceID: "local", title: titles[page] ?? "第 \(page + 1) 页", url: "pdf-page-\(page)", bookUrl: bookID, index: page)
        }
    }

    nonisolated private static func outlineRows(_ document: PDFDocument) -> [PDFOutlineRow] {
        var result: [PDFOutlineRow] = []
        func visit(_ node: PDFOutline, depth: Int, path: String) {
            guard depth < 32, result.count < 10_000 else { return }
            if let destination = node.destination, let page = destination.page {
                let index = document.index(for: page)
                if index >= 0, index < document.pageCount {
                    result.append(PDFOutlineRow(id: path, title: node.label ?? "第 \(index + 1) 页", page: index, depth: max(depth - 1, 0)))
                }
            }
            for index in 0..<min(node.numberOfChildren, 10_000) {
                if let child = node.child(at: index) { visit(child, depth: depth + 1, path: path + ".\(index)") }
            }
        }
        if let outline = document.outlineRoot { visit(outline, depth: 0, path: "root") }
        return result
    }
}

private extension Array {
    subscript(safeLocal index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

private struct LocalPDFReader: UIViewRepresentable {
    let document: PDFDocument
    let pageIndex: Int
    let background: UIColor
    let onToggleChrome: () -> Void
    let onPage: (Int) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPage: onPage, onToggleChrome: onToggleChrome) }
    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = background
        view.document = document
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        view.addGestureRecognizer(tap)
        context.coordinator.token = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak view, weak coordinator = context.coordinator] _ in
            guard let view, let page = view.currentPage, let document = view.document else { return }
            coordinator?.onPage(document.index(for: page))
        }
        return view
    }
    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.onPage = onPage
        context.coordinator.onToggleChrome = onToggleChrome
        view.backgroundColor = background
        if let current = view.currentPage, document.index(for: current) == pageIndex { return }
        if let page = document.page(at: pageIndex) { view.go(to: page) }
    }
    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        if let token = coordinator.token { NotificationCenter.default.removeObserver(token) }
    }
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onToggleChrome: () -> Void
        var onPage: (Int) -> Void
        var token: NSObjectProtocol?
        init(onPage: @escaping (Int) -> Void, onToggleChrome: @escaping () -> Void) {
            self.onPage = onPage; self.onToggleChrome = onToggleChrome
        }
        @objc func tap(_ recognizer: UITapGestureRecognizer) {
            guard let view = recognizer.view else { return }
            let x = recognizer.location(in: view).x / max(view.bounds.width, 1)
            if x >= 0.3 && x <= 0.7 { onToggleChrome() }
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

/// A value snapshot keeps WebKit updates independent of scrolling and chrome changes.
struct LocalPublicationStyle: Equatable {
    struct TypographyParameters: Equatable {
        let fontFace: String
        let family: String
        let size: CGFloat
        let cssWeight: Int
        let lineHeight: CGFloat
        let horizontalPadding: CGFloat
        let align: String
        let wordSpacing: CGFloat
        let paragraphSpacing: CGFloat
        let headIndentCharacters: CGFloat
        let titleAlign: String
        let titleSize: CGFloat
        let titleLineHeight: CGFloat
        let titleTopSpacing: CGFloat
        let titleBottomSpacing: CGFloat
    }

    let css: String

    init(css: String) {
        self.css = css
    }

    @MainActor init(
        preferences: ReaderPreferencesStore,
        theme: ReaderThemeOption,
        preservesPublisherStyles: Bool = false,
        isFixedLayout: Bool = false
    ) {
        let color = UIColor(theme.textColor)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let ink = "rgba(\(Int(r * 255)),\(Int(g * 255)),\(Int(b * 255)),\(a))"
        if preservesPublisherStyles || isFixedLayout {
            css = Self.makeCSS(
                ink: ink,
                isDark: theme.isDark,
                preservesPublisherStyles: preservesPublisherStyles,
                isFixedLayout: isFixedLayout
            )
            return
        }
        let size = min(max(preferences.fontSize, 14), 32)
        let fontName = ReaderFontOption.normalizedFontName(preferences.fontName)
        let font = UIFont(name: fontName, size: size) ?? UIFont.systemFont(ofSize: size)
        let imported = ReaderAppearanceLibrary.shared.fonts.first { $0.postScriptName == fontName }
        let safeName = fontName.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let family = imported != nil ? "'MTSKImportedFont'" : (fontName.isEmpty ? "-apple-system" : "'\(safeName)'")
        let fontFace = imported.map {
            "@font-face{font-family:'MTSKImportedFont';src:url('mtsk-reader-font://resource/\($0.id.uuidString)');font-weight:normal;font-style:normal;}"
        } ?? ""
        let align = ["left", "center", "right", "justify"][min(max(preferences.alignmentRaw, 0), 3)]
        let cssWeight = max(100, min(900, 400 + Int(preferences.fontWeight.rounded() * 100)))
        let safeTitleSpacings = ReaderTypographyLimits.safeTitleSpacings(
            top: preferences.titleTopSpacing,
            bottom: preferences.titleBottomSpacing
        )
        let typography = TypographyParameters(
            fontFace: fontFace,
            family: family,
            size: size,
            cssWeight: cssWeight,
            lineHeight: font.lineHeight + preferences.lineSpacing,
            horizontalPadding: preferences.horizontalPadding,
            align: align,
            wordSpacing: preferences.wordSpacing,
            paragraphSpacing: preferences.paragraphSpacing,
            headIndentCharacters: preferences.headIndentCharacters,
            titleAlign: preferences.titleAlignmentRaw == 1 ? "center" : (preferences.titleAlignmentRaw == 2 ? "right" : "left"),
            titleSize: size + preferences.titleFontSizeOffset,
            titleLineHeight: font.lineHeight + preferences.titleLineSpacing,
            titleTopSpacing: safeTitleSpacings.top,
            titleBottomSpacing: safeTitleSpacings.bottom
        )
        css = Self.makeCSS(
            ink: ink,
            isDark: theme.isDark,
            preservesPublisherStyles: false,
            isFixedLayout: false,
            typography: typography
        )
    }

    static func makeCSS(
        ink: String,
        isDark: Bool,
        preservesPublisherStyles: Bool,
        isFixedLayout: Bool = false,
        typography: TypographyParameters? = nil
    ) -> String {
        let scheme = isDark ? "dark" : "light"
        if isFixedLayout {
            return ":where(html){color-scheme:\(scheme);}:where(body){color:\(ink);}"
        }
        let link = isDark ? "#7AB7FF" : "#1B66C9"
        let border = isDark ? "rgba(255,255,255,0.22)" : "rgba(0,0,0,0.16)"
        let surface = isDark ? "rgba(255,255,255,0.06)" : "rgba(0,0,0,0.04)"
        let codeSurface = isDark ? "rgba(255,255,255,0.09)" : "rgba(0,0,0,0.05)"
        let markSurface = isDark ? "rgba(255,214,10,0.28)" : "rgba(255,214,10,0.38)"
        let mediaRules = "img,svg,video,canvas{max-width:100%;}img{height:auto;}"
        let clearBackgrounds = "section,article,aside,header,footer,main,nav,div,p,span,ul,ol,li,dl,dt,dd,table,thead,tbody,tfoot,tr,td,th,figure,figcaption,h1,h2,h3,h4,h5,h6{background-color:transparent!important;background-image:none!important;}"
        let sharedAccentRules = """
        mark{background:\(markSurface)!important;color:\(ink)!important;}
        body a,body a *{color:\(link)!important;}
        pre,code{color:\(ink)!important;background:\(codeSurface)!important;border-color:\(border)!important;}
        pre{overflow-x:auto;}pre code{background:transparent!important;}
        th{background:\(surface)!important;}
        hr{border-color:\(border)!important;}
        \(mediaRules)
        """
        if preservesPublisherStyles {
            if !isDark {
                return """
                :where(html){color-scheme:light;}
                :where(body){color:\(ink);}
                \(mediaRules)
                """
            }
            return """
            html{color-scheme:dark;background:transparent!important;}
            body{background:transparent!important;color:\(ink)!important;}
            \(clearBackgrounds)
            p,div,span,li,ul,ol,dl,dt,dd,section,article,aside,header,footer,main,nav,blockquote,table,thead,tbody,tfoot,tr,td,th,caption,figure,figcaption,pre,code,em,strong,b,i,u,s,small,sub,sup,cite,q,abbr,ruby,rt,rp,h1,h2,h3,h4,h5,h6{color:inherit!important;border-color:\(border)!important;}
            blockquote{background:\(surface)!important;border-left:3px solid \(border)!important;}
            \(sharedAccentRules)
            """
        }
        guard let typography else {
            return ":where(html){color-scheme:\(scheme);}:where(body){color:\(ink);}"
        }
        return """
        \(typography.fontFace)
        html,body{color-scheme:\(scheme);background:transparent!important;color:\(ink)!important;-webkit-text-size-adjust:100%!important;}
        body{margin:0!important;padding:0 \(typography.horizontalPadding)px!important;font-family:\(typography.family)!important;font-size:\(typography.size)px!important;font-weight:\(typography.cssWeight)!important;line-height:\(typography.lineHeight)px!important;overflow-wrap:break-word;text-align:\(typography.align)!important;}
        \(clearBackgrounds)
        p,div,span,li,blockquote,td,th,caption,dt,dd,figcaption{color:inherit!important;font-size:inherit!important;font-family:inherit!important;line-height:inherit!important;letter-spacing:\(typography.wordSpacing)px!important;}
        p,div,span,li{font-weight:inherit!important;}
        em,strong,b,i,u,s,small,sub,sup,cite,q,abbr,ruby,rt,rp{color:inherit!important;}
        p{margin:0 0 \(typography.paragraphSpacing)px!important;text-indent:\(typography.headIndentCharacters)em!important;}
        h1,h2,h3{text-align:\(typography.titleAlign)!important;color:\(ink)!important;font-family:\(typography.family)!important;font-size:\(typography.titleSize)px!important;line-height:\(typography.titleLineHeight)px!important;margin:\(typography.titleTopSpacing)px 0 \(typography.titleBottomSpacing)px!important;}
        h4,h5,h6{color:\(ink)!important;font-family:\(typography.family)!important;font-size:\(typography.size)px!important;line-height:\(typography.lineHeight)px!important;}
        blockquote{background:\(surface)!important;border-left:3px solid \(border)!important;padding:0.5em 0.9em!important;margin:0.8em 0!important;}
        table{border-collapse:collapse;max-width:100%;}
        td,th{border-color:\(border)!important;}
        \(sharedAccentRules)
        """
    }
}

private struct LocalEPUBFootnote: Identifiable {
    let path: String
    let url: URL
    var id: String { path }
}

private struct LocalEPUBFootnoteSheet: View {
    let footnote: LocalEPUBFootnote
    let root: URL
    let style: LocalPublicationStyle
    let background: Color
    let onClose: () -> Void
    let onOpenLink: (String) -> Void
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        if #available(iOS 16, *) {
            content.presentationDetents([.medium, .large])
        } else {
            content
        }
    }

    private var content: some View {
        CompatibleNavigationRoot {
            ZStack {
                background.ignoresSafeArea()
                if let error {
                    VStack(spacing: AppSpacing.compact) {
                        Text(error).multilineTextAlignment(.center)
                        Button("打开原页") { onOpenLink(footnote.path) }
                    }
                    .padding()
                } else {
                    LocalEPUBReader(url: footnote.url, root: root, initialProgression: 0, style: style, navigationRevision: 0,
                        onTap: {}, onPosition: { _ in loaded = true }, onLink: onOpenLink,
                        onError: { error = $0 }, isolatesFootnote: true)
                        .accessibilityHidden(!loaded)
                        .allowsHitTesting(loaded)
                    if !loaded { background.overlay { ProgressView("正在打开脚注…") } }
                }
            }
            .navigationTitle("脚注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭", action: onClose)
                        .accessibilityIdentifier("local.reader.footnote.close")
                }
            }
        }
    }
}

private struct LocalEPUBScrollPosition {
    let progression: Double
    let page: Int
    let totalPages: Int
    let restored: Bool
    let isAtAnchor: Bool
}

private struct LocalEPUBReader: UIViewRepresentable {
    let url: URL
    let root: URL
    let initialProgression: Double
    let style: LocalPublicationStyle
    let navigationRevision: Int
    let onTap: () -> Void
    let onPosition: (LocalEPUBScrollPosition) -> Void
    let onLink: (String) -> Void
    let onError: (String) -> Void
    var onFootnote: ((String) -> Void)? = nil
    var footnoteFocusRevision = 0
    var isolatesFootnote = false
    var adaptsWideTables = false
    var onImage: ((LocalEPUBImageReference?, Bool) -> Void)? = nil
    var fixedPageBackground: UIColor? = nil
    var onNavigationReady: ((LocalEPUBReadySignal) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.setURLSchemeHandler(ReaderFontURLSchemeHandler(), forURLScheme: "mtsk-reader-font")
        config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localProgress")
        config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localTap")
        config.userContentController.addUserScript(WKUserScript(source: Self.observationScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        if onFootnote != nil {
            config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localBookLink")
            config.userContentController.addUserScript(WKUserScript(source: Self.bookLinkScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            config.userContentController.addUserScript(WKUserScript(source: Self.wideTableScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        if onImage != nil {
            config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localBookImage")
            config.userContentController.addUserScript(WKUserScript(source: Self.bookImageScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        if fixedPageBackground != nil {
            config.userContentController.addUserScript(WKUserScript(source: Self.fixedPageScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        let fixedSurface = fixedPageBackground.map { LocalEPUBFixedPageSurface(webView: view, loadingBackground: $0) }
        context.coordinator.fixedSurface = fixedSurface
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "mtsk-local-publication-offline",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#) {
                [weak view, weak coordinator = context.coordinator] list, error in
                guard let view, let coordinator, view.navigationDelegate === coordinator else { return }
                guard let list else {
                    coordinator.parent.onError("离线阅读配置失败：\(error?.localizedDescription ?? "未知错误")")
                    return
                }
                view.configuration.userContentController.add(list)
                coordinator.isReady = true
                coordinator.loadIfNeeded(view)
            }
        return fixedSurface.map { $0 as UIView } ?? view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        guard let webView = coordinator.fixedSurface?.webView ?? view as? WKWebView else { return }
        if let fixedPageBackground { coordinator.fixedSurface?.loadingBackground = fixedPageBackground }
        let refocus = coordinator.parent.footnoteFocusRevision != footnoteFocusRevision
        coordinator.parent = self
        coordinator.loadIfNeeded(webView)
        if refocus {
            webView.evaluateJavaScript("globalThis.mtskLocalReading?.footnoteReference?.focus({preventScroll: true})",
                in: nil, in: .defaultClient) { _ in }
        }
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.isReady = false
        guard let view = coordinator.fixedSurface?.webView ?? view as? WKWebView else { return }
        view.navigationDelegate = nil
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "localProgress", contentWorld: .defaultClient)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "localTap", contentWorld: .defaultClient)
        if coordinator.parent.onFootnote != nil {
            view.configuration.userContentController.removeScriptMessageHandler(forName: "localBookLink", contentWorld: .defaultClient)
        }
        if coordinator.parent.onImage != nil {
            view.configuration.userContentController.removeScriptMessageHandler(forName: "localBookImage", contentWorld: .defaultClient)
        }
    }

    fileprivate static let observationScript = #"""
    (() => {
        if (document.head && !document.querySelector('meta[name=viewport]')) {
            const viewport = document.createElementNS('http://www.w3.org/1999/xhtml', 'meta');
            viewport.name = 'viewport';
            viewport.content = 'width=device-width,initial-scale=1';
            document.head.appendChild(viewport);
        }
        // Some publications leave their media controls to scripts that are
        // disabled for offline reading. Expose WebKit's built-in controls.
        for (const media of document.querySelectorAll('audio, video')) {
            media.removeAttribute('autoplay');
            media.setAttribute('controls', '');
            if (media.localName === 'video') media.setAttribute('playsinline', '');
        }
        function epubTypes(element) {
            const value = element.getAttributeNS('http://www.idpf.org/2007/ops', 'type')
                ?? element.getAttribute('epub:type') ?? '';
            return value.split(/\s+/);
        }
        function roles(element) {
            return (element.getAttribute('role') ?? '').split(/\s+/);
        }
        const reading = {
            revision: 0,
            isNoteReference(link) {
                return epubTypes(link).includes('noteref') || roles(link).includes('doc-noteref');
            },
            isolateFootnote(anchor) {
                const body = document.body;
                if (!anchor || !body?.contains(anchor) || anchor === body) return false;
                let note = anchor.matches('a:empty') ? anchor.closest('p,li,dd,aside') ?? anchor : anchor;
                for (let target = anchor; target !== body; target = target.parentElement) {
                    if (epubTypes(target).some(type => type === 'footnote' || type === 'endnote' || type === 'rearnote') ||
                        roles(target).some(role => role === 'doc-footnote' || role === 'doc-endnote')) {
                        note = target;
                        break;
                    }
                }
                // Leave the note in its author-styled ancestors and keep its original base URL.
                for (let branch = note; branch !== body; branch = branch.parentElement) {
                    for (const sibling of Array.from(branch.parentElement.childNodes)) {
                        if (sibling === branch) continue;
                        if (sibling.style) sibling.style.setProperty('display', 'none', 'important');
                        else if (sibling.nodeType === Node.TEXT_NODE) sibling.remove();
                    }
                    branch.removeAttribute('hidden');
                    if (branch.getAttribute('aria-hidden') === 'true') branch.removeAttribute('aria-hidden');
                    if (getComputedStyle(branch).display === 'none')
                        branch.style.setProperty('display', 'block', 'important');
                    if (getComputedStyle(branch).visibility === 'hidden')
                        branch.style.setProperty('visibility', 'visible', 'important');
                }
                this.noteIsolated = true;
                return true;
            },
            metrics() {
                if (this.fixedLayout) {
                    return { revision: this.revision, progress: 0, total: 1, page: 0, isAtAnchor: !!this.anchor };
                }
                const surface = document.scrollingElement || document.documentElement;
                const height = Math.max(0, surface.scrollHeight - innerHeight);
                const total = Math.max(1, Math.ceil(surface.scrollHeight / Math.max(1, innerHeight)));
                const progress = height > 0 ? Math.min(1, Math.max(0, scrollY / height)) : 0;
                const isAtAnchor = !!this.anchor?.isConnected &&
                    Math.abs(this.anchor.getBoundingClientRect().top - this.anchorTop) <= 2;
                return { revision: this.revision, progress, total, isAtAnchor, page: Math.round(progress * (total - 1)) };
            }
        };
        globalThis.mtskLocalReading = reading;
        function report() {
            if (!reading.revision || reading.restoring || reading.fixedLayout) return;
            const metrics = reading.metrics();
            reading.lastReportedAtAnchor = metrics.isAtAnchor;
            window.webkit.messageHandlers.localProgress.postMessage(metrics);
        }
        reading.report = report;
        function reportLayout() {
            reading.resizeWideTables?.();
            report();
        }
        let start;
        addEventListener('touchstart', event => {
            const touch = event.touches[0];
            start = touch ? { x: touch.clientX, y: touch.clientY, time: Date.now() } : null;
        }, { passive: true });
        addEventListener('touchend', event => {
            const touch = event.changedTouches[0], origin = start;
            start = null;
            report();
            if (!origin || !touch || Date.now() - origin.time > 350 ||
                Math.hypot(touch.clientX - origin.x, touch.clientY - origin.y) > 12) return;
            if (event.target.closest?.('a,button,input,textarea,select,video,audio') || reading.previewImageForTarget?.(event.target) ||
                String(getSelection()).length) return;
            if (touch.clientX >= innerWidth * 0.2 && touch.clientX <= innerWidth * 0.8)
                window.webkit.messageHandlers.localTap.postMessage(true);
        }, { passive: true });
        let timer;
        addEventListener('scroll', () => {
            clearTimeout(timer);
            timer = setTimeout(report, 150);
        }, { passive: true });
        addEventListener('resize', reportLayout);
        new ResizeObserver(reportLayout).observe(document.documentElement);
    })();
    """#

    private static let fixedPageScript = #"""
    globalThis.mtskLocalReading.prepareFixedCanvas = () => {
        function size(width, height) {
            // WebKit caps numeric viewport dimensions at 10,000 CSS pixels.
            return Number.isFinite(width) && Number.isFinite(height) &&
                width > 0 && height > 0 && width <= 10000 && height <= 10000 ? { width, height } : null;
        }
        const root = document.documentElement;
        if (root.localName === 'svg' && root.namespaceURI === 'http://www.w3.org/2000/svg') {
            const box = root.getAttribute('viewBox')?.trim().split(/[\s,]+/).map(Number);
            const canvas = box?.length === 4 && box.every(Number.isFinite) ? size(box[2], box[3]) : null;
            if (canvas) {
                root.setAttribute('width', '100%');
                root.setAttribute('height', '100%');
            }
            return canvas ?? {};
        }
        if (!document.head) return {};
        const [viewport, ...additionalViewports] = document.head.querySelectorAll('meta[name="viewport" i]');
        if (!viewport) return {};
        const dimensions = {};
        for (const match of viewport.content.matchAll(/(?:^|[,\s;])(width|height)\s*=\s*([^,\s;]+)/gi)) {
            dimensions[match[1].toLowerCase()] ??= Number(match[2]);
        }
        const canvas = size(dimensions.width, dimensions.height);
        const width = canvas?.width ?? 'device-width';
        const height = canvas?.height ?? 'device-height';
        for (const additional of additionalViewports) additional.remove();
        viewport.content = "width=" + width + ",height=" + height + ",initial-scale=1,minimum-scale=1,maximum-scale=1";
        return canvas ?? {};
    };
    """#

    private static let bookLinkScript = """
    document.addEventListener('click', event => {
        if (event.defaultPrevented || event.button > 0) return;
        const link = event.target.closest?.('a');
        const reading = globalThis.mtskLocalReading;
        if (!link || !reading) return;
        const href = link.getAttribute('href') ?? link.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
        if (href === null) return;
        let destination;
        try { destination = new URL(href, link.baseURI); }
        catch { return; }
        if (destination.protocol !== 'file:') return;
        event.preventDefault();
        const isFootnote = !!destination.hash && reading.isNoteReference(link);
        if (isFootnote) reading.footnoteReference = link;
        window.webkit.messageHandlers.localBookLink.postMessage({
            url: destination.href, isFootnote, position: reading.metrics()
        });
    }, true);
    """

    private static let bookImageScript = """
    (() => {
        const reading = globalThis.mtskLocalReading;
        function previewImageForTarget(target) {
            const image = target.closest?.('img,image');
            if (!image || image.closest('a,button,input,textarea,select,video,audio,[contenteditable=true]')) return null;
            const svg = image.namespaceURI === 'http://www.w3.org/2000/svg';
            const href = svg ? image.getAttribute('href') || image.getAttributeNS('http://www.w3.org/1999/xlink', 'href')
                : image.currentSrc || image.getAttribute('src');
            if (!href) return null;
            try {
                const url = new URL(href, image.baseURI);
                return url.protocol === 'file:' ? { image, url } : null;
            } catch {
                return null;
            }
        }
        reading.previewImageForTarget = previewImageForTarget;
        document.addEventListener('click', event => {
            if (event.defaultPrevented || event.button > 0 || reading.restoring ||
                !reading.revision || String(getSelection()).length) return;
            const target = previewImageForTarget(event.target);
            if (!target) return;
            const { image, url } = target;
            const bounds = image.getBoundingClientRect();
            const visibleWidth = Math.min(innerWidth, bounds.right) - Math.max(0, bounds.left);
            const visibleHeight = Math.min(innerHeight, bounds.bottom) - Math.max(0, bounds.top);
            const alt = image.getAttribute('alt') || image.getAttribute('aria-label') ||
                image.closest('figure')?.querySelector('figcaption')?.textContent || '';
            event.preventDefault();
            window.webkit.messageHandlers.localBookImage.postMessage({
                url: url.href, alt: alt.trim(), fillsViewport: visibleWidth >= innerWidth * 0.8 && visibleHeight >= innerHeight * 0.8,
                position: reading.metrics()
            });
        }, true);
    })();
    """

    private static let wideTableScript = #"""
    (() => {
        const reading = globalThis.mtskLocalReading;
        const html = 'http://www.w3.org/1999/xhtml';
        let refreshTables;
        reading.prepareWideTables = label => {
            if (refreshTables) {
                refreshTables();
                return;
            }
            const tables = Array.from(document.getElementsByTagNameNS(html, 'table'))
                .filter(table => !table.parentElement.closest('table'));
            if (!tables.length) return;
            const wrappers = new Map();
            let viewportWidth, viewportHeight;
            const pixels = value => parseFloat(value) || 0;

            function measure(table) {
                const parent = table.parentElement;
                const style = getComputedStyle(parent);
                const bounds = parent.getBoundingClientRect();
                const left = pixels(style.paddingLeft), right = pixels(style.paddingRight);
                const contentWidth = parent.clientWidth - left - right;
                const viewportSpace = style.direction === 'rtl'
                    ? bounds.right - right - pixels(style.borderRightWidth)
                    : viewportWidth - bounds.left - left - pixels(style.borderLeftWidth);
                const available = Math.floor(Math.min(contentWidth, viewportSpace));
                const width = table.getBoundingClientRect().width;
                const margins = getComputedStyle(table);
                const occupied = width + Math.max(0, pixels(margins.marginLeft)) + Math.max(0, pixels(margins.marginRight));
                if (width <= 0 || available <= 0 || occupied <= available + 1) return null;
                for (let ancestor = parent; ancestor && ancestor !== document.body; ancestor = ancestor.parentElement) {
                    if (/^(auto|scroll)$/.test(getComputedStyle(ancestor).overflowX)
                        && ancestor.scrollWidth > ancestor.clientWidth + 1) return null;
                }
                return { table, width, available };
            }

            const sizing = document.createElementNS(html, 'style');
            sizing.textContent = 'mtsk-table-scroll > table { min-width:var(--mtsk-author-table-width)!important; }';
            document.head?.appendChild(sizing);
            refreshTables = () => {
                viewportWidth = document.documentElement.clientWidth;
                viewportHeight = innerHeight;
                if (viewportWidth <= 0) return;
                const anchor = !reading.restoring && reading.lastReportedAtAnchor ? reading.anchor : null;
                const focused = document.activeElement;
                const offsets = new Map();
                // Measure in the publisher's original hierarchy before deciding which tables need scrolling.
                for (const [table, wrapper] of wrappers) {
                    offsets.set(table, wrapper.scrollLeft);
                    wrapper.replaceWith(table);
                }
                wrappers.clear();
                const wideTables = tables.map(measure).filter(Boolean);
                for (const { table, width, available } of wideTables) {
                    const wrapper = document.createElementNS(html, 'mtsk-table-scroll');
                    wrapper.style.cssText = 'display:block;box-sizing:border-box;min-width:0;width:100%;overflow-x:auto';
                    wrapper.style.maxWidth = `${available}px`;
                    wrapper.style.setProperty('--mtsk-author-table-width', `${width}px`);
                    wrapper.setAttribute('role', 'region');
                    wrapper.setAttribute('aria-label', table.caption?.textContent.trim() || label);
                    wrapper.tabIndex = 0;
                    table.replaceWith(wrapper);
                    wrapper.appendChild(table);
                    wrappers.set(table, wrapper);
                }
                for (const [table, wrapper] of wrappers) wrapper.scrollLeft = offsets.get(table) ?? 0;
                if (focused !== document.activeElement) focused?.focus({ preventScroll: true });
                if (anchor?.isConnected) {
                    scrollTo(scrollX, scrollY + anchor.getBoundingClientRect().top - reading.anchorTop);
                    reading.anchorTop = anchor.getBoundingClientRect().top;
                }
            };
            reading.resizeWideTables = () => {
                if (document.documentElement.clientWidth !== viewportWidth || innerHeight !== viewportHeight) refreshTables();
            };
            let scheduled = false;
            function refreshAfterLoad() {
                if (scheduled) return;
                scheduled = true;
                requestAnimationFrame(() => {
                    scheduled = false;
                    refreshTables();
                    reading.report();
                });
            }
            document.fonts?.addEventListener('loadingdone', refreshAfterLoad);
            document.addEventListener('load', event => {
                if (event.target.closest?.('table')) refreshAfterLoad();
            }, true);
            refreshTables();
        };
    })();
    """#

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private struct Request: Equatable {
            let document: URL
            let fragment: String?
            let revision: Int

            init(url: URL, revision: Int) {
                var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
                fragment = components?.fragment
                components?.fragment = nil
                components?.query = nil
                document = components?.url ?? url
                self.revision = revision
            }
        }

        var parent: LocalEPUBReader
        var isReady = false
        weak var fixedSurface: LocalEPUBFixedPageSurface?
        private var request: Request?
        private var navigation: WKNavigation?
        private var appliedStyle: LocalPublicationStyle?
        private var positionRevision = 0
        private var restoredRevision: Int?

        init(_ parent: LocalEPUBReader) { self.parent = parent }

        func loadIfNeeded(_ view: WKWebView) {
            guard isReady else { return }
            let next = Request(url: parent.url, revision: parent.navigationRevision)
            let previous = request
            request = next
            if previous?.document != next.document {
                positionRevision += 1
                restoredRevision = nil
                appliedStyle = nil
                view.stopLoading()
                fixedSurface?.beginPageLoad()
                navigation = view.loadFileURL(next.document, allowingReadAccessTo: parent.root)
            } else if navigation == nil, previous != next || appliedStyle != parent.style {
                applyPosition(view, request: next, preservePosition: previous == next)
            }
        }

        private func applyPosition(_ view: WKWebView, request: Request, preservePosition: Bool) {
            positionRevision += 1
            let revision = positionRevision
            restoredRevision = nil
            appliedStyle = parent.style
            let arguments: [String: Any] = [
                "revision": revision, "fragment": request.fragment ?? "", "css": parent.style.css,
                "progression": parent.initialProgression, "preservePosition": preservePosition,
                "isolatesFootnote": parent.isolatesFootnote, "adaptsWideTables": parent.adaptsWideTables,
                "fixedLayout": fixedSurface != nil,
                "tableScrollLabel": String(localized: "可横向滚动的表格")
            ]
            view.callAsyncJavaScript(LocalEPUBReadinessBridge.applyPositionScript, arguments: arguments, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.isReady, self.positionRevision == revision else { return }
                switch result {
                case .success(let metrics):
                    if self.parent.isolatesFootnote && !(metrics is [String: Any]) {
                        self.parent.onError("书中找不到这条脚注。")
                        return
                    }
                    let payload = metrics as? [String: Any]
                    let signal = LocalEPUBReadinessBridge.makeReadySignal(
                        from: payload,
                        navigationRevision: request.revision,
                        documentURL: request.document,
                        fragment: request.fragment
                    )
                    if let fixedSurface = self.fixedSurface,
                       LocalEPUBReadinessPolicy.evaluate(signal) == .ready {
                        let coordinates = payload?["canvas"] as? [String: Any]
                        let size: CGSize?
                        if let width = coordinates?["width"] as? Double, let height = coordinates?["height"] as? Double,
                           width.isFinite, height.isFinite, width > 0, height > 0 {
                            size = CGSize(width: width, height: height)
                        } else { size = nil }
                        fixedSurface.showPage(canvas: size, resetZoom: !preservePosition)
                    }
                    self.restoredRevision = revision
                    self.publishPosition(metrics, restored: true)
                    self.parent.onNavigationReady?(signal)
                case .failure(let error):
                    self.parent.onError("阅读位置无法恢复：\(error.localizedDescription)")
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard isReady, message.frameInfo.isMainFrame else { return }
            if message.name == "localTap" {
                parent.onTap()
            } else if message.name == "localProgress" {
                publishPosition(message.body, restored: false)
            } else if message.name == "localBookImage", let onImage = parent.onImage,
                      let data = message.body as? [String: Any], let position = data["position"] as? [String: Any],
                      let restoredRevision, position["revision"] as? Int == restoredRevision,
                      let value = data["url"] as? String, let url = URL(string: value) {
                let image = relativeBookLink(url).flatMap {
                    LocalEPUBImageReference(path: $0, root: parent.root, alternativeText: data["alt"] as? String ?? "")
                }
                publishPosition(position, restored: false)
                onImage(image, data["fillsViewport"] as? Bool == true)
            } else if message.name == "localBookLink", let link = message.body as? [String: Any],
                      let value = link["url"] as? String, let url = URL(string: value), let path = relativeBookLink(url) {
                if let position = link["position"] { publishPosition(position, restored: false) }
                if link["isFootnote"] as? Bool == true { parent.onFootnote?(path) }
                else { parent.onLink(path) }
            }
        }

        private func publishPosition(_ value: Any, restored: Bool) {
            guard let restoredRevision, let metrics = value as? [String: Any],
                  metrics["revision"] as? Int == restoredRevision,
                  let progress = metrics["progress"] as? Double, progress.isFinite,
                  let page = metrics["page"] as? Int, let total = metrics["total"] as? Int, total > 0 else { return }
            parent.onPosition(LocalEPUBScrollPosition(progression: min(max(progress, 0), 1),
                page: min(max(page, 0), total - 1), totalPages: total,
                restored: restored, isAtAnchor: metrics["isAtAnchor"] as? Bool == true))
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation, let request else { return }
            self.navigation = nil
            applyPosition(webView, request: request, preservePosition: false)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, let path = relativeBookLink(url) else {
                decisionHandler(.cancel)
                return
            }
            if action.navigationType == .linkActivated, action.targetFrame?.isMainFrame != false {
                decisionHandler(.cancel)
                parent.onLink(path)
            } else {
                decisionHandler(.allow)
            }
        }

        private func relativeBookLink(_ url: URL) -> String? {
            guard url.isFileURL else { return nil }
            let prefix = parent.root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(prefix) else { return nil }
            let relative = String(path.dropFirst(prefix.count))
            let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "%#?"))) ?? relative
            let fragment = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedFragment
            return encoded + (fragment.map { "#" + $0 } ?? "")
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard navigation === self.navigation else { return }
            self.navigation = nil
            let failure = error as NSError
            guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
            parent.onError("章节打开失败：\(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            self.webView(webView, didFail: navigation, withError: error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.onError("阅读页面已释放，轻点重试。")
        }
    }
}

enum LocalEPUBReadinessBridge {
    static var observationScript: String { LocalEPUBReader.observationScript }

    static let applyPositionScript = #"""
        const reading = globalThis.mtskLocalReading;
        reading.revision = revision;
        reading.restoring = true;
        reading.fixedLayout = fixedLayout;
        const html = 'http://www.w3.org/1999/xhtml';
        if (document.head) {
            if (!reading.style) {
                reading.style = document.createElementNS(html, 'style');
                document.head.appendChild(reading.style);
            }
            reading.style.textContent = css;
        }
        const target = fragment ? document.getElementById(fragment) || document.getElementsByName?.(fragment)?.[0] : null;
        function isElementVisible(el) {
            if (!el) return false;
            let current = el;
            while (current && current.nodeType === 1) {
                const style = getComputedStyle(current);
                if (style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) === 0) return false;
                if (current === document.documentElement) break;
                current = current.parentElement;
            }
            return true;
        }
        function isExternalBlockedImageURL(raw) {
            if (!raw) return false;
            try {
                const resolved = new URL(raw, document.baseURI);
                return resolved.protocol === 'http:' || resolved.protocol === 'https:';
            } catch (_) {
                return false;
            }
        }
        function measureDocumentVisibleTextLength() {
            const body = document.body;
            if (!body) return 0;
            if (typeof body.innerText === 'string') {
                return body.innerText.replace(/\s+/g, '').length;
            }
            let count = 0;
            const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
            let node;
            while ((node = walker.nextNode())) {
                const parent = node.parentElement;
                if (!parent) continue;
                const tag = parent.localName?.toLowerCase() || '';
                if (tag === 'style' || tag === 'script' || tag === 'title' || tag === 'noscript' || tag === 'template') continue;
                if (!isElementVisible(parent)) continue;
                count += (node.nodeValue || '').replace(/\s+/g, '').length;
                if (count > 0) break;
            }
            return count;
        }
        function rectIntersectsViewport(rect, viewportWidth, viewportHeight) {
            if (!rect || rect.width <= 0 || rect.height <= 0) return false;
            return rect.bottom > 0 && rect.top < viewportHeight && rect.right > 0 && rect.left < viewportWidth;
        }
        function measureViewportVisibleTextLength() {
            const body = document.body;
            if (!body) return 0;
            const viewportWidth = innerWidth || document.documentElement?.clientWidth || 0;
            const viewportHeight = innerHeight || document.documentElement?.clientHeight || 0;
            if (viewportWidth <= 0 || viewportHeight <= 0) return 0;
            let count = 0;
            const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
            const range = document.createRange();
            let node;
            while ((node = walker.nextNode())) {
                const text = (node.nodeValue || '').replace(/\s+/g, '');
                if (!text.length) continue;
                const parent = node.parentElement;
                if (!parent) continue;
                const tag = parent.localName?.toLowerCase() || '';
                if (tag === 'style' || tag === 'script' || tag === 'title' || tag === 'noscript' || tag === 'template') continue;
                if (!isElementVisible(parent)) continue;
                range.selectNodeContents(node);
                const rects = range.getClientRects();
                let visibleInViewport = false;
                for (let i = 0; i < rects.length; i += 1) {
                    if (rectIntersectsViewport(rects[i], viewportWidth, viewportHeight)) {
                        visibleInViewport = true;
                        break;
                    }
                }
                if (!visibleInViewport && rects.length === 0) {
                    visibleInViewport = rectIntersectsViewport(range.getBoundingClientRect(), viewportWidth, viewportHeight);
                }
                if (visibleInViewport) {
                    count += text.length;
                    break;
                }
            }
            return count;
        }
        function collectAllVisibleImages() {
            const seen = new Set();
            const list = [];
            const htmlImgs = document.querySelectorAll('img');
            for (const el of htmlImgs) {
                const src = el.getAttribute('src') || el.currentSrc || '';
                if (isExternalBlockedImageURL(src)) continue;
                if (!seen.has(el) && isElementVisible(el)) {
                    seen.add(el);
                    list.push({ el, kind: 'html' });
                }
            }
            const svgNS = document.getElementsByTagNameNS ? Array.from(document.getElementsByTagNameNS('http://www.w3.org/2000/svg', 'image')) : [];
            const svgQuery = Array.from(document.querySelectorAll('image'));
            for (const el of svgNS.concat(svgQuery)) {
                const rawHref = el.getAttribute('href')
                    || el.getAttributeNS?.('http://www.w3.org/1999/xlink', 'href')
                    || el.getAttribute('xlink:href')
                    || '';
                if (isExternalBlockedImageURL(rawHref)) continue;
                if (!seen.has(el) && isElementVisible(el)) {
                    seen.add(el);
                    list.push({ el, kind: 'svg' });
                }
            }
            return list;
        }
        function waitForSingleImage(entry) {
            if (entry.kind === 'html') {
                const img = entry.el;
                if (img.complete) {
                    if (img.naturalWidth > 0 && img.naturalHeight > 0) {
                        return (img.decode ? img.decode().catch(() => {}) : Promise.resolve()).then(() => img.naturalWidth > 0 && img.naturalHeight > 0);
                    }
                    return Promise.resolve(false);
                }
                return new Promise(resolve => {
                    const finish = () => {
                        img.removeEventListener('load', finish);
                        img.removeEventListener('error', finish);
                        const ok = img.complete && img.naturalWidth > 0 && img.naturalHeight > 0;
                        if (ok && img.decode) {
                            img.decode().catch(() => {}).finally(() => resolve(img.naturalWidth > 0 && img.naturalHeight > 0));
                        } else {
                            resolve(ok);
                        }
                    };
                    img.addEventListener('load', finish, { once: true });
                    img.addEventListener('error', finish, { once: true });
                });
            }
            const svgImg = entry.el;
            const rawHref = svgImg.getAttribute('href')
                || svgImg.getAttributeNS?.('http://www.w3.org/1999/xlink', 'href')
                || svgImg.getAttribute('xlink:href')
                || '';
            if (!rawHref) {
                const rect = svgImg.getBoundingClientRect();
                return Promise.resolve(rect.width > 0 && rect.height > 0);
            }
            let resolvedURL = rawHref;
            try { resolvedURL = new URL(rawHref, document.baseURI).href; } catch (_) {}
            return new Promise(resolve => {
                const probe = new Image();
                let settled = false;
                const done = ok => {
                    if (settled) return;
                    settled = true;
                    probe.onload = null;
                    probe.onerror = null;
                    resolve(ok);
                };
                probe.onload = () => {
                    const ok = probe.naturalWidth > 0 && probe.naturalHeight > 0;
                    if (ok && probe.decode) {
                        probe.decode().catch(() => {}).finally(() => done(probe.naturalWidth > 0 && probe.naturalHeight > 0));
                    } else {
                        done(ok);
                    }
                };
                probe.onerror = () => done(false);
                probe.src = resolvedURL;
                if (probe.complete && probe.naturalWidth > 0 && probe.naturalHeight > 0) {
                    if (probe.decode) {
                        probe.decode().catch(() => {}).finally(() => done(probe.naturalWidth > 0 && probe.naturalHeight > 0));
                    } else {
                        done(true);
                    }
                }
            });
        }
        async function settleTargetImages(entries) {
            if (entries.length === 0) {
                return { totalCount: 0, loadedCount: 0, failedCount: 0, pendingCount: 0, timedOut: false };
            }
            let settledCount = 0;
            let loadedCount = 0;
            let failedCount = 0;
            let timedOut = false;
            const checks = entries.map(entry =>
                waitForSingleImage(entry).then(ok => {
                    settledCount += 1;
                    if (ok) loadedCount += 1;
                    else failedCount += 1;
                }, () => {
                    settledCount += 1;
                    failedCount += 1;
                })
            );
            let timer = null;
            await Promise.race([
                Promise.all(checks),
                new Promise(resolve => {
                    timer = setTimeout(() => {
                        timedOut = true;
                        resolve();
                    }, 4000);
                })
            ]);
            if (timer !== null) clearTimeout(timer);
            const pendingCount = Math.max(0, entries.length - settledCount);
            return { totalCount: entries.length, loadedCount, failedCount, pendingCount, timedOut };
        }
        function evaluateReadiness(imageState, visibleTextLength) {
            const hasViewportText = visibleTextLength > 0;
            const contentKind = imageState.totalCount === 0
                ? 'textOnly'
                : (hasViewportText ? 'mixed' : 'imageOnly');
            const hasVisibleImage = imageState.loadedCount > 0;
            const targetImagesReady = imageState.totalCount === 0
                ? true
                : (imageState.timedOut
                    ? false
                    : (hasViewportText ? imageState.pendingCount === 0 : hasVisibleImage));
            let failureReason = null;
            if (imageState.timedOut) {
                failureReason = '页面图片加载超时，请重试或返回目录';
            } else if (imageState.totalCount > 0 && !hasViewportText && !hasVisibleImage) {
                failureReason = '图片加载失败或已损坏，请重试或返回目录';
            }
            return {
                contentKind,
                hasViewportText,
                hasVisibleImage,
                targetImagesReady,
                timedOut: imageState.timedOut,
                failedImageCount: imageState.failedCount,
                failureReason
            };
        }
        const documentTextLength = measureDocumentVisibleTextLength();
        const allImages = collectAllVisibleImages();
        if (fixedLayout) {
            const imageState = await settleTargetImages(allImages);
            if (reading.revision !== revision) return null;
            reading.pageCanvas = reading.prepareFixedCanvas();
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            if (reading.revision !== revision) return null;
            const readiness = evaluateReadiness(imageState, documentTextLength);
            reading.anchor = target;
            reading.restoring = false;
            return { ...reading.metrics(), canvas: reading.pageCanvas, ...readiness };
        }
        const ratio = preservePosition ? reading.metrics().progress : progression;
        if (isolatesFootnote && !reading.noteIsolated && !reading.isolateFootnote(target)) return null;
        await document.fonts?.ready;
        if (reading.revision !== revision) return null;
        if (adaptsWideTables) reading.prepareWideTables(tableScrollLabel);
        const anchor = !preservePosition && !isolatesFootnote ? target : null;
        if (anchor) {
            anchor.scrollIntoView();
        } else {
            const surface = document.scrollingElement || document.documentElement;
            scrollTo(0, Math.max(0, surface.scrollHeight - innerHeight) * Math.min(1, Math.max(0, ratio)));
        }
        await new Promise(resolve => requestAnimationFrame(resolve));
        if (reading.revision !== revision) return null;
        let targetImages = allImages.filter(entry => {
            if (anchor && anchor.contains(entry.el)) return true;
            const rect = entry.el.getBoundingClientRect();
            if (entry.el.loading === 'lazy' && rect.top >= innerHeight) return false;
            return rect.bottom >= -innerHeight * 0.1 && rect.top <= innerHeight * 1.05;
        });
        if (documentTextLength === 0 && targetImages.length === 0 && allImages.length > 0) {
            targetImages = allImages;
        }
        const imageState = await settleTargetImages(targetImages.length > 0 ? targetImages : (documentTextLength === 0 ? allImages : []));
        if (reading.revision !== revision) return null;
        if (anchor) {
            anchor.scrollIntoView();
        } else if (!preservePosition && ratio > 0) {
            const surface = document.scrollingElement || document.documentElement;
            scrollTo(0, Math.max(0, surface.scrollHeight - innerHeight) * Math.min(1, Math.max(0, ratio)));
        }
        await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
        if (reading.revision !== revision) return null;
        const viewportTextLength = measureViewportVisibleTextLength();
        const readiness = evaluateReadiness(imageState, viewportTextLength);
        if (!preservePosition) {
            reading.anchor = anchor;
            reading.anchorTop = anchor?.getBoundingClientRect().top;
        }
        const metrics = reading.metrics();
        reading.lastReportedAtAnchor = metrics.isAtAnchor;
        reading.restoring = false;
        return { ...metrics, ...readiness };
        """#

    static func makeReadySignal(
        from payload: [String: Any]?,
        navigationRevision: Int,
        documentURL: URL,
        fragment: String?
    ) -> LocalEPUBReadySignal {
        let kindRaw = payload?["contentKind"] as? String ?? "textOnly"
        let contentKind = LocalEPUBChapterContentKind(rawValue: kindRaw) ?? .textOnly
        let hasViewportText = payload?["hasViewportText"] as? Bool
        let hasVisibleImage = payload?["hasVisibleImage"] as? Bool == true
        let targetImagesReady = payload?["targetImagesReady"] as? Bool ?? true
        let timedOut = payload?["timedOut"] as? Bool == true
        let failedImageCount = payload?["failedImageCount"] as? Int ?? 0
        let failureReason = payload?["failureReason"] as? String
        return LocalEPUBReadySignal(
            navigationRevision: navigationRevision,
            documentURL: documentURL,
            fragment: fragment,
            contentKind: contentKind,
            hasVisibleImage: hasVisibleImage,
            targetImagesReady: targetImagesReady,
            timedOut: timedOut,
            failedImageCount: failedImageCount,
            failureReason: failureReason,
            hasViewportText: hasViewportText
        )
    }
}

enum LocalEPUBChapterContentKind: String, Equatable {
    case textOnly
    case mixed
    case imageOnly
}

struct LocalEPUBReadySignal: Equatable {
    let navigationRevision: Int
    let documentURL: URL
    let fragment: String?
    let contentKind: LocalEPUBChapterContentKind
    let hasViewportText: Bool
    let hasVisibleImage: Bool
    let targetImagesReady: Bool
    let timedOut: Bool
    let failedImageCount: Int
    let failureReason: String?

    init(
        navigationRevision: Int,
        documentURL: URL,
        fragment: String?,
        contentKind: LocalEPUBChapterContentKind = .textOnly,
        hasVisibleImage: Bool,
        targetImagesReady: Bool = true,
        timedOut: Bool = false,
        failedImageCount: Int = 0,
        failureReason: String? = nil,
        hasViewportText: Bool? = nil
    ) {
        self.navigationRevision = navigationRevision
        self.documentURL = documentURL
        self.fragment = fragment
        self.contentKind = contentKind
        self.hasViewportText = hasViewportText ?? (contentKind != .imageOnly)
        self.hasVisibleImage = hasVisibleImage
        self.targetImagesReady = targetImagesReady
        self.timedOut = timedOut
        self.failedImageCount = failedImageCount
        self.failureReason = failureReason
    }
}

enum LocalEPUBReadinessPolicy {
    enum Outcome: Equatable {
        case ready
        case failed(String)
    }

    static func evaluate(_ signal: LocalEPUBReadySignal) -> Outcome {
        if signal.timedOut {
            return .failed(signal.failureReason ?? "页面内容加载超时，请重试或返回目录")
        }
        if !signal.hasViewportText, signal.failedImageCount > 0, !signal.hasVisibleImage {
            return .failed(signal.failureReason ?? "图片内容未能正常显示，请重试或返回目录")
        }
        switch signal.contentKind {
        case .textOnly:
            return .ready
        case .imageOnly:
            guard signal.hasVisibleImage, signal.targetImagesReady else {
                return .failed(signal.failureReason ?? "图片内容未能正常显示，请重试或返回目录")
            }
            return .ready
        case .mixed:
            guard signal.targetImagesReady else {
                return .failed(signal.failureReason ?? "图文内容加载未完成，请重试或返回目录")
            }
            return .ready
        }
    }
}

enum LocalCatalogJumpDecision {
    static func shouldEstablishWaitingSession(
        shouldDismissCatalog: Bool,
        isExplicitRetry: Bool
    ) -> Bool {
        shouldDismissCatalog || isExplicitRetry
    }

    static func shouldAcceptReflowPageSelection(
        expectedChapterIndex: Int?,
        usesOriginalEPUB: Bool,
        selectionChapterIndex: Int
    ) -> Bool {
        guard let expectedChapterIndex, !usesOriginalEPUB else { return true }
        return selectionChapterIndex == expectedChapterIndex
    }
}

struct LocalReadingPositionSnapshot: Equatable {
    let chapter: Int
    let progression: Double
    let resourcePath: String?
    let targetPath: String?
    let originalTargetPath: String?
    let textOffset: Int?
    let initialTextOffset: Int?
    let legacyProgress: Double?
    let jumpToLastPage: Bool
    let visiblePage: Int
    let visiblePageCount: Int
    let lastVisibleLocalChapterIndex: Int?
    let lastVisibleOriginalEPUBReady: LocalEPUBReadySignal?
    let hasConfirmedContent: Bool
    let navigationRevision: Int
}

private struct LocalCatalogJumpTarget: Equatable {
    enum RetryAction: Equatable {
        case chapter(ChapterItem)
        case bookmark(BookmarkEntry)
        case annotation(BookAnnotationEntry)
    }

    let generation: Int
    let title: String
    let expectedChapterIndex: Int
    let expectedNavigationRevision: Int
    let expectedOriginalDocumentPath: String?
    let usesOriginalEPUB: Bool
    let retryAction: RetryAction
    let rollbackPosition: LocalReadingPositionSnapshot?
}

private enum LocalCatalogJumpOverlayPhase: Equatable {
    case waiting(title: String, showsChrome: Bool)
    case failed(title: String, message: String)
}

/// 本地阅读器目录跳转等待与失败恢复页：不提供换源，仅提供取消、重试与返回目录。
private struct LocalCatalogJumpLoadingPage: View {
    let phase: LocalCatalogJumpOverlayPhase
    let theme: ReaderThemeOption
    let textColor: Color
    let backgroundColor: Color
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onBackToCatalog: () -> Void

    var body: some View {
        ReaderCatalogJumpSurface(theme: theme, backgroundColor: backgroundColor) {
            switch phase {
            case .waiting(let title, let showsChrome):
                if showsChrome {
                    ReaderCatalogJumpWaitingView(
                        message: "正在打开《\(title)》",
                        textColor: textColor,
                        accessibilityIdentifier: "local.catalog.jump.loading"
                    ) {
                        ReaderCatalogJumpActionButton(
                            title: "取消",
                            textColor: textColor,
                            identifier: "local.catalog.jump.cancel",
                            action: onCancel
                        )
                    }
                }

            case .failed(let title, let message):
                VStack(spacing: AppSpacing.standard) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(textColor.opacity(0.85))
                    Text("《\(title)》打开失败")
                        .appChromeFont(size: 15, weight: .semibold)
                        .foregroundStyle(textColor)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                    Text(message)
                        .appChromeFont(size: 13, weight: .regular)
                        .foregroundStyle(textColor.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    HStack(spacing: 12) {
                        ReaderCatalogJumpActionButton(
                            title: "重试",
                            textColor: textColor,
                            identifier: "local.catalog.jump.retry",
                            action: onRetry
                        )
                        ReaderCatalogJumpActionButton(
                            title: "返回目录",
                            textColor: textColor,
                            identifier: "local.catalog.jump.backToCatalog",
                            action: onBackToCatalog
                        )
                    }
                }
                .padding(.horizontal, AppSpacing.large)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("local.catalog.jump.loading")
            }
        }
    }
}
