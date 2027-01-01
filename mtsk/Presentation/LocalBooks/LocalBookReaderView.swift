import SwiftUI
import PDFKit
import UniformTypeIdentifiers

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
    @State private var showsLocalBookDetail = false
    /// 本书繁简覆盖值（nil 跟随全局）。`book` 是传入的快照，改动先落这里再写回书库。
    @State private var bookFanjianMode: Int?
    @State private var listeningRequest: SpeechListeningRequest?
    @StateObject private var paging: LocalBookPagingStore
    @AppStorage private var prefersOriginalEPUB: Bool?
    @AppStorage private var pdfDisplayModeRaw: Int
    @AppStorage(ReaderTimedKeepScreenOn.storageKey) private var keepScreenOnMinutes = 0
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
    @StateObject private var preferences: ReaderPreferencesStore
    @State private var viewportReader = ReaderViewportReader()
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
    @State private var awaitsInitialTargetConfirmation = false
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
    @State private var restoredSublineSnapshot: LocalReaderSublineSnapshot? = nil
    @State private var currentLineOffsetFraction: Double? = nil
    @State private var currentChapterHeaderOffset: Double? = nil
    @State private var currentSublineScreenWidth: Double = 0
    @State private var isRestoringClampedScrollPosition = false
    @State private var actualReadingGate = ActualReadingSessionGate()
    private struct LocalTypographyEditorSession: Identifiable {
        let id = UUID()
        let context: ReaderLivePreviewContext
        let anchorChapter: Int
        let anchorTextOffset: Int?
    }

    @State private var typographyEditorSession: LocalTypographyEditorSession?
    private enum Panel: String, Identifiable {
        case contents, settings, fonts, theme, paging, interaction, more, speech, dialogueHighlight

        var id: String { rawValue }

        /// 是否是设置页的子面板（钻进子面板时入栈，返回回上一层）。
        var isSettingsDetail: Bool {
            switch self {
            case .fonts, .theme, .paging, .interaction, .more: return true
            case .contents, .settings, .speech, .dialogueHighlight: return false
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
        preferences.sessionAppearanceOverride
            ?? readerSystemColorScheme
            ?? ReaderSystemAppearanceResolver.currentDisplayColorScheme()
    }

    static func initialAppearanceBookID(
        for book: LocalBook,
        epubSpineLayout: EPUBPublicationParser.SpineLayout
    ) -> String? {
        let initialOriginalEPUB = book.format == .epub
            && ((UserDefaults.standard.object(forKey: book.originalEPUBPreferenceKey) as? Bool) ?? epubSpineLayout.isEntirelyFixed)
        let initialPDFMode = book.format == .pdf
            ? (LocalPDFDisplayMode(rawValue: UserDefaults.standard.integer(forKey: book.pdfDisplayModePreferenceKey)) ?? .original)
            : .original
        let usesIsolated = (book.format == .pdf && initialPDFMode != .reflow) || initialOriginalEPUB
        return usesIsolated ? nil : LocalBookReadAloudSource.bookID(for: book)
    }

    init(book: LocalBook, library: LocalBookLibrary, epubSpineLayout: EPUBPublicationParser.SpineLayout,
         preloadedPaging: LocalBookPagingStore? = nil,
         initialChapter: Int? = nil, initialChapterPath: String? = nil) {
        self.book = book
        self.library = library
        self.epubSpineLayout = epubSpineLayout
        _prefersOriginalEPUB = AppStorage(book.originalEPUBPreferenceKey)
        _pdfDisplayModeRaw = AppStorage(wrappedValue: LocalPDFDisplayMode.original.rawValue, book.pdfDisplayModePreferenceKey)
        let initialAppearanceScope = Self.initialAppearanceBookID(for: book, epubSpineLayout: epubSpineLayout).map {
            ReaderBookAppearanceScope(
                bookID: $0,
                systemIsDark: ReaderSystemAppearanceResolver.currentDisplayColorScheme() == .dark
            )
        }
        _preferences = StateObject(wrappedValue: ReaderPreferencesStore(initialBookAppearanceScope: initialAppearanceScope))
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
        _awaitsInitialTargetConfirmation = State(initialValue: LocalCatalogJumpDecision.awaitsInitialTargetConfirmation(
            hasInitialChapter: requestedChapter != nil,
            isEPUB: book.format == .epub,
            hasInitialChapterPath: initialChapterPath != nil
        ))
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
        _targetPath = State(initialValue: startsAtRequestedChapter ? requestedPath : (offset != nil ? nil : path))
        _resourcePath = State(initialValue: startsAtRequestedChapter ? requestedResourcePath : path)
        _originalTargetPath = State(initialValue: startsAtRequestedChapter ? requestedPath : epubResume?.path)
        _restoredSublineSnapshot = State(initialValue: startsAtRequestedChapter ? nil : LocalReaderSublineProgressStore.load(bookID: book.id))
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

    @State private var previewingThemeSlotDark: Bool? = nil

    private var actualTheme: ReaderThemeOption {
        appearance.readingTheme(for: preferences, systemScheme: usesPDFImageLayout ? nil : effectiveReaderColorScheme)
    }

    private var theme: ReaderThemeOption {
        resolvedLocalAppearance.option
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
            let bottomBarVisible = chromeVisible && !usesSingleLayerSettingsDrawer(for: panel) && !usesSingleLayerSettingsDrawer(for: renderedPanel)
            let floatingVisible = barsVisible && panel == nil
            let topBarHeight = safeTop + ReadingChromeStyle.topBarHeight
            let bottomLayout = ReaderBottomBarLayout()
            let bottomBarHeight = safeBottom + bottomLayout.height
            let chromeAnimation = ReaderChromePolicy.animation(reduceMotion: reduceMotion)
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
                        let bookPageText: String? = usesPageControls
                            ? ReaderBookPageNumber.text(
                                chapterIndex: chapter,
                                pageIndex: 0,
                                knownChapterPageCounts: [chapter: 1],
                                totalChapterCount: max(chapterCount, 1)
                            )
                            : ReaderBookPageNumber.text(
                                chapterIndex: chapter,
                                pageIndex: visiblePage,
                                knownChapterPageCounts: [chapter: max(visiblePageCount, 1)],
                                totalChapterCount: max(chapterCount, 1)
                            )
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
                            bookPageText: bookPageText,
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
                        .readerChromeBarVisibility(chromeVisible, hiddenOffset: -topBarHeight, reduceMotion: reduceMotion, animation: chromeAnimation)
                    Spacer()
                    ReaderBottomControls(
                        layout: bottomLayout,
                        stepper: readerChapterStepper,
                        items: bottomBarItems,
                        animation: chromeAnimation,
                        showsProgress: showsProgress
                    )
                    .padding(.leading, geometry.safeAreaInsets.leading)
                    .padding(.trailing, geometry.safeAreaInsets.trailing)
                    .padding(.bottom, safeBottom)
                    .readerBottomBarBackground(bottomLayout, safeBottomInset: safeBottom)
                    .readerChromeBarVisibility(bottomBarVisible, hiddenOffset: bottomBarHeight, reduceMotion: reduceMotion, animation: chromeAnimation)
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
                if !usesOriginalEPUB,
                   let adjacentStatus = paging.adjacentLoadStatus,
                   localCatalogJumpPhase == nil,
                   panel == nil {
                    localAdjacentLoadOverlay(adjacentStatus, floatingVisible: floatingVisible, bottomBarHeight: bottomBarHeight)
                        .zIndex(12)
                }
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
                                .appContainerEnvironment(container)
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
            backgroundColor: (barsVisible || panel != nil) ? ReadingChromeStyle.background : theme.fallbackBackgroundColor,
            resolvedColorScheme: theme.isDark ? .dark : .light
        )
        .readerPersistentOverlaysHidden(preferences.autoHideHomeIndicator && !barsVisible && panel == nil)
        .appToast(message: readerToast, bottomPadding: 36)
        .onReceive(PremiumGate.observedAccess(for: .readerBookAppearance)) { _ in
            if !usesIsolatedOriginalLayout {
                preferences.migrateEnabledGlobalAppearanceToStandardIfNeeded(using: appearance)
            }
        }
        .task(id: bookAppearanceScope) {
            preferences.bindBookAppearance(to: bookAppearanceScope)
            if !usesIsolatedOriginalLayout {
                preferences.migrateEnabledGlobalAppearanceToStandardIfNeeded(using: appearance)
            }
        }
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
            actualReadingGate.reset(active: true)
            brightnessController.activate(scenePhase: scenePhase)
            LocalReaderPresentationState.shared.begin()
            syncLocalReadingSession()
        }
        .onChangeCompat(of: book.id) { _ in
            slideLoad.pending = nil
            actualReadingGate.reset(active: true)
            awaitsInitialTargetConfirmation = false
            syncLocalReadingSession()
        }
        .onChangeCompat(of: loadingError) { error in
            if error != nil { slideLoad.pending = nil }
            syncLocalReadingSession()
        }
        .onChangeCompat(of: webError) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: paging.error) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: isCurrentNativeContentReady) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: effectiveFanjianMode) { _ in paging.cancelAdjacentLoad() }
        .onChangeCompat(of: pdfDisplayModeRaw) { _ in paging.cancelAdjacentLoad() }
        .onChangeCompat(of: preferences.turnPageType) { _ in paging.cancelAdjacentLoad() }
        .onChangeCompat(of: usesOriginalEPUB) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: isClosingEPUB) { _ in syncLocalReadingSession() }
        .onChangeCompat(of: typographyEditorSession != nil) { _ in syncLocalReadingSession() }
        .readerAutoReadLifecycle(
            session: autoReadSession,
            keepScreenOn: preferences.keepScreenOn,
            keepScreenOnMinutes: keepScreenOnMinutes,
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
            if activeCatalogBook.format == .epub {
                await library.refreshEPUBCatalogIfNeeded(id: book.id)
            }
        }
        .onChangeCompat(of: activeCatalogBook.navigation) { _ in
            reloadCatalogChapters()
        }
        .onChangeCompat(of: activeCatalogBook.epubCatalogVersion) { _ in
            reloadCatalogChapters()
        }
        .onChangeCompat(of: chapter) { _ in
            syncLocalBookmarkStatus()
        }
        .onChangeCompat(of: visiblePage) { _ in
            syncLocalBookmarkStatus()
        }
        .onChangeCompat(of: panel == .contents) { isCatalogOpen in
            if isCatalogOpen && book.format != .pdf {
                Task {
                    await loadLocalBookmarks()
                    if activeCatalogBook.format == .epub {
                        await library.refreshEPUBCatalogIfNeeded(id: book.id)
                    }
                }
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
                confirmLocalActualReadingIfVisible()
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
        .premiumPaywallSheet(feature: $wallpaperPaywallFeature) { feature in
            if feature == .readerBookAppearance {
                setPerBookAppearanceEnabled(true)
            }
        }
        .sheet(item: $appearanceManagerMode) { mode in
            ReaderAppearanceManager(fontName: $preferences.fontName, preferences: preferences,
                                    isDark: theme.isDark, mode: mode)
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
        } message: { Text("轻触中间显示工具栏，展开时可点左上角返回或直接右滑退出。正文四向滑动可在「设置 → 手势」中自定义。") }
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
                    syncContentFilterRevision()
                    showReaderToast("已添加净化规则")
                } else {
                    showReaderToast("规则数量已达上限")
                }
            }
            .preferredColorScheme(theme.isDark ? .dark : .light)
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
            .preferredColorScheme(theme.isDark ? .dark : .light)
        }
        .sheet(isPresented: $showsLocalBookDetail) {
            CompatibleNavigationRoot {
                LocalBookDetailRoute(book: book, library: library) { _, chapter in
                    showsLocalBookDetail = false
                    if let chapter {
                        selectCatalogChapter(chapter)
                    }
                }
            }
            .appContainerEnvironment(container)
            .preferredColorScheme(theme.isDark ? .dark : .light)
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
            let updateSource = actualReadingGate.invalidateCapturingProgressSaveSource()
            LocalReaderPresentationState.shared.end()
            readingSession.end()
            autoReadSession.end()
            paging.cancelAdjacentLoad()
            if !isClosingEPUB { save(readingUpdateSource: updateSource) }
            cancelLocalCatalogJump()
            catalogSession.invalidate()
            isCatalogInteractiveDismissing = false
            wallpaperActionTask?.cancel()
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
        .onReceive(ReaderContentFilterStore.shared.$config) { _ in
            syncContentFilterRevision()
        }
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
            AudioBookPlayerModalView(sessionStore: speechSession).appContainerEnvironment(container)
        }
        .fullScreenCover(isPresented: $audioBookSession.isFullPlayerPresented) {
            if let activeAudioVM = audioBookSession.activeViewModel {
                CompatibleNavigationRoot {
                    AudioBookPlayerView(viewModel: activeAudioVM)
                }
                .appContainerEnvironment(container)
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
                .fullScreenCover(item: $typographyEditorSession) { editor in
                    ReaderUnifiedTypographyEditorView(
                        preferences: preferences,
                        presetStore: .shared,
                        appearance: appearance,
                        previewContext: editor.context,
                        forceStandardScope: false,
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
                let transform = localTextTransform
                let result = await paging.prepareChapter(
                    descriptor.index,
                    count: chapterCount,
                    transform: transform,
                    pdfDisplayMode: pdfDisplayMode
                )
                guard !Task.isCancelled, bookID == annotationBookID else { return }
                guard case .ready = result else {
                    showReaderToast("暂时无法打开听书进度所在章节")
                    return
                }
                goToChapter(descriptor.index, offset: saved.textOffset)
                guard chapter == descriptor.index, let content = paging.chapters[descriptor.index] else {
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
                speechSession.setPlaybackRate(Float(rate))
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
        case .contents, .more, .speech, .dialogueHighlight, nil: return false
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
            bookTitle: book.title,
            chapterIndex: chapter,
            chapterCount: max(chapterCount, 1)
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
        withAnimation(ReaderChromePolicy.animation(reduceMotion: reduceMotion)) { barsVisible = visible }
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
            || showsLocalBookDetail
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
        if target == .contents { paging.cancelAdjacentLoad() }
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
        previewingThemeSlotDark = nil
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
        // 兼容入口：按索引归类到「壁纸（纸张/图片）」或「纯色配色主题」，两者都不改明暗模式，仅写入当前明暗槽位。
        if let wallpaper = appearance.wallpapers.first(where: { $0.storageIndex == selected.storageIndex }) {
            selectWallpaper(wallpaper, targetIsDark: actualTheme.isDark)
        } else if let palette = appearance.colorTheme(forAnyBrightness: selected.storageIndex) {
            selectColorTheme(palette, targetIsDark: actualTheme.isDark)
        }
    }

    private func selectColorTheme(_ theme: ReaderColorTheme, targetIsDark: Bool? = nil) {
        performAppearanceAction {
            _ = try await appearance.selectColorTheme(
                theme,
                for: preferences,
                systemScheme: usesPDFImageLayout ? nil : effectiveReaderColorScheme,
                targetIsDark: targetIsDark
            )
        }
    }

    private func selectWallpaper(_ wallpaper: ReaderWallpaper, targetIsDark: Bool? = nil) {
        performAppearanceAction {
            _ = try await appearance.selectWallpaper(wallpaper, for: preferences, targetIsDark: targetIsDark)
        }
    }

    private func setPerBookAppearanceEnabled(_ enabled: Bool) {
        performAppearanceAction {
            try await preferences.setPerBookAppearanceEnabled(enabled, using: appearance)
        }
    }

    private func performAppearanceAction(_ action: @escaping @MainActor () async throws -> Void) {
        wallpaperActionTask?.cancel()
        wallpaperActionTask = Task {
            do {
                try await action()
            } catch is CancellationError {
            } catch let required as PremiumRequiredError {
                wallpaperPaywallFeature = required.feature
            } catch {
                appearanceMessage = error.localizedDescription
            }
        }
    }

    private var localTextTransform: ReadAloudTextTransform {
        ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
    }

    private var displayedLocalChapter: (index: Int, content: LocalBookPublicationChapter, isHoldingFallback: Bool)? {
        let expectedTransform = localTextTransform
        let expectedMode = pdfDisplayMode
        if paging.loadedTransform == expectedTransform,
           paging.loadedPDFDisplayMode == expectedMode,
           let current = paging.chapters[chapter],
           current.pdfDisplayMode == expectedMode {
            return (index: chapter, content: current, isHoldingFallback: false)
        }
        if activeLocalCatalogJump != nil,
           paging.loadedTransform == expectedTransform,
           paging.loadedPDFDisplayMode == expectedMode,
           let fallbackIndex = lastVisibleLocalChapterIndex ?? activeLocalCatalogJump?.rollbackPosition?.chapter,
           let fallback = paging.chapters[fallbackIndex],
           fallback.pdfDisplayMode == expectedMode {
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
        let contentRevision = localChapterContentRevision(content)
        let sublineRestore = isHoldingFallback ? (nil as Double?, nil as Double?) : resolvedInitialLocalSublineRestore(
            chapterIndex: index,
            resourcePath: content.path,
            sourceTextOffset: initialTextOffset,
            contentRevision: contentRevision
        )
        let shouldRestoreOffset = isHoldingFallback
            ? false
            : (resolvedInitialTextOffset != nil
                || (preferences.turnPageType == 3 && (sublineRestore.0 != nil || sublineRestore.1 != nil)))
        let effectiveCurrentPage: Binding<Int> = isHoldingFallback
            ? .constant(rollback?.visiblePage ?? visiblePage)
            : $visiblePage
        let effectiveTotalPages: Binding<Int> = isHoldingFallback
            ? .constant(rollback?.visiblePageCount ?? visiblePageCount)
            : $visiblePageCount
        return ReaderRendererHost(
            bookID: LocalBookReadAloudSource.bookID(for: book),
            environment: container.environment,
            chapterID: localChapterID(index),
            chapterIndex: index, chapterURL: content.path, chapterSourceID: "local",
            bookTitle: book.title, chapterTitle: chapterTitle(at: index),
            text: filtered.text,
            contentRevision: contentRevision,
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
                completeLocalCatalogJumpForReflow(chapterIndex: index, fromConfirmedSelection: false)
            },
            isChromeVisible: barsVisible || panel != nil, onCenterTap: {
                if !barsVisible, panel == nil, autoReadSession.revealCollapsedControls() { return }
                setBars(!barsVisible)
            },
            onReachLeadingEdge: { turnAtEdge(-1) }, onReachTrailingEdge: { turnAtEdge(1) },
            slideLoad: slideLoad,
            speechPosition: usesPDFImageLayout || isHoldingFallback ? nil : displaySpeechPosition(in: filtered),
            speechFollowMode: followsSpeech ? .following : .browsing,
            onUserPageNavigation: {
                if preferences.turnPageType == 3 {
                    progressSaveTask?.cancel()
                    progressSaveTask = nil
                }
                enterSpeechBrowsing()
            },
            restoreTextOffset: shouldRestoreOffset,
            initialLineOffsetFraction: sublineRestore.0,
            initialHeaderOffset: sublineRestore.1,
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
            viewportReader: viewportReader,
            autoReadNavigation: book.format == .pdf ? nil : ReaderAutoReadNavigation(
                session: autoReadSession,
                chapterID: { index in book.chapters.indices.contains(index) ? localChapterID(index) : nil },
                chapterIndex: { id in book.chapters.indices.first { localChapterID($0) == id } },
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
    private struct LocalReaderSublineSnapshot: Codable, Equatable {
        let chapterIndex: Int
        let resourcePath: String?
        let sourceTextOffset: Int
        let lineOffsetFraction: Double?
        let layoutSignature: String
        var chapterHeaderOffset: Double? = nil
    }

    private enum LocalReaderSublineProgressStore {
        private static let keyPrefix = "local.reader.subline."

        static func load(bookID: String) -> LocalReaderSublineSnapshot? {
            guard let data = UserDefaults.standard.data(forKey: keyPrefix + bookID) else { return nil }
            return try? JSONDecoder().decode(LocalReaderSublineSnapshot.self, from: data)
        }

        static func save(bookID: String, snapshot: LocalReaderSublineSnapshot) {
            guard let normalized = ReaderScrollSublinePosition.normalized(
                lineOffsetFraction: snapshot.lineOffsetFraction,
                chapterHeaderOffset: snapshot.chapterHeaderOffset,
                layoutSignature: snapshot.layoutSignature
            ), let signature = normalized.layoutSignature else {
                clear(bookID: bookID)
                return
            }
            let clamped = LocalReaderSublineSnapshot(
                chapterIndex: snapshot.chapterIndex,
                resourcePath: snapshot.resourcePath,
                sourceTextOffset: max(0, snapshot.sourceTextOffset),
                lineOffsetFraction: normalized.lineOffsetFraction,
                layoutSignature: signature,
                chapterHeaderOffset: normalized.chapterHeaderOffset
            )
            guard let data = try? JSONEncoder().encode(clamped) else { return }
            UserDefaults.standard.set(data, forKey: keyPrefix + bookID)
        }

        static func clear(bookID: String) {
            UserDefaults.standard.removeObject(forKey: keyPrefix + bookID)
        }
    }

    private func currentLocalSublineLayoutSignature(forChapter chapterIndex: Int) -> String? {
        paging.chapters[chapterIndex].map {
            preferences.scrollSublineLayoutSignature(
                screenWidth: currentSublineScreenWidth > 0 ? currentSublineScreenWidth : Double(windowMetrics.size.width),
                contentRevision: localChapterContentRevision($0)
            )
        }
    }

    private func resolvedInitialLocalSublineRestore(
        chapterIndex: Int,
        resourcePath: String?,
        sourceTextOffset: Int?,
        contentRevision: String
    ) -> (Double?, Double?) {
        guard preferences.turnPageType == 3,
              !usesOriginalEPUB,
              book.format != .pdf,
              let saved = restoredSublineSnapshot,
              saved.chapterIndex == chapterIndex,
              (saved.resourcePath ?? "") == (resourcePath ?? ""),
              saved.sourceTextOffset == max(0, sourceTextOffset ?? 0) else {
            return (nil, nil)
        }
        let screenWidth = currentSublineScreenWidth > 0 ? currentSublineScreenWidth : Double(windowMetrics.size.width)
        guard screenWidth > 0 else { return (nil, nil) }
        let position = ReaderScrollSublinePosition(
            lineOffsetFraction: saved.lineOffsetFraction,
            chapterHeaderOffset: saved.chapterHeaderOffset,
            layoutSignature: saved.layoutSignature
        )
        return position.resolved(
            matching: preferences.scrollSublineLayoutSignature(
                screenWidth: screenWidth,
                contentRevision: contentRevision
            )
        )
    }

    private func persistLocalSublineSnapshot(
        chapter: Int,
        resourcePath: String?,
        textOffset: Int?,
        lineOffsetFraction: Double?,
        chapterHeaderOffset: Double?,
        layoutSignature: String?
    ) {
        if preferences.turnPageType == 3, !usesOriginalEPUB, book.format != .pdf,
           let offset = textOffset,
           let signature = layoutSignature,
           lineOffsetFraction != nil || chapterHeaderOffset != nil {
            LocalReaderSublineProgressStore.save(
                bookID: book.id,
                snapshot: LocalReaderSublineSnapshot(
                    chapterIndex: chapter,
                    resourcePath: resourcePath,
                    sourceTextOffset: offset,
                    lineOffsetFraction: lineOffsetFraction,
                    layoutSignature: signature,
                    chapterHeaderOffset: chapterHeaderOffset
                )
            )
        } else {
            LocalReaderSublineProgressStore.clear(bookID: book.id)
        }
    }

    private func receivePage(
        _ selection: ReaderVisiblePageSelection,
        filtered: ReaderContentFilter.FilteredTextResult?
    ) {
        guard !usesOriginalEPUB, selection.bookID == LocalBookReadAloudSource.bookID(for: book),
              (0..<chapterCount).contains(selection.chapterIndex), selection.chapterID == localChapterID(selection.chapterIndex) else { return }
        let displayRange = NSRange(location: selection.location.textOffset, length: selection.location.pageText.utf16.count)
        let projection = filtered ?? paging.chapters[selection.chapterIndex].map { filteredLocalContent(for: $0, chapterIndex: selection.chapterIndex) }
        let activeJump = activeLocalCatalogJump
        let resolvedExpectedAnchor: Int? = {
            guard let activeJump else { return nil }
            if let explicit = activeJump.expectedAnchorOffset {
                return explicit
            }
            if let fragment = activeJump.expectedFragment, let projection {
                return LocalBookFilteredContentResolver.anchorOffset(forFragment: fragment, in: projection)
            }
            return nil
        }()
        guard LocalCatalogJumpDecision.shouldAcceptReflowPageSelection(
            expectedChapterIndex: activeJump?.expectedChapterIndex,
            usesOriginalEPUB: activeJump?.usesOriginalEPUB ?? false,
            selectionChapterIndex: selection.chapterIndex,
            expectedAnchorOffset: resolvedExpectedAnchor,
            selectionVisibleStartOffset: displayRange.location,
            selectionVisibleLength: displayRange.length,
            currentNavigationRevision: navigationRevision,
            expectedNavigationRevision: activeJump?.expectedNavigationRevision
        ) else { return }
        if book.format == .epub { legacyProgress = nil }
        isRestoringClampedScrollPosition = selection.isRestoringClampedPosition
        if selection.isRestoringClampedPosition {
            visiblePage = selection.pageIndex
            visiblePageCount = selection.totalPages
            completeLocalCatalogJumpForReflow(
                chapterIndex: selection.chapterIndex,
                fromConfirmedSelection: false,
                isRestoringClampedPosition: true
            )
            return
        }
        restoredSublineSnapshot = nil
        chapter = selection.chapterIndex
        let baseChapterPath = book.chapters[safeLocal: chapter]?.path
        let pendingTargetBeforeClear = targetPath
        if let pendingTargetBeforeClear,
           let fragment = try? LocalBookFiles.resource(pendingTargetBeforeClear, in: root).fragment,
           let projection {
            if LocalBookFilteredContentResolver.shouldClearTargetPath(
                   fragment: fragment,
                   in: projection,
                   visiblePageOffset: displayRange.location,
                   visiblePageUTF16Length: max(1, displayRange.length)
               ) || LocalBookFilteredContentResolver.anchorOffset(forFragment: fragment, in: projection) == nil {
                self.targetPath = nil
            }
        } else if let pendingTargetBeforeClear,
                  let baseChapterPath,
                  let targetDocPath = try? LocalBookFiles.relativeURL(pendingTargetBeforeClear, in: root).standardizedFileURL.path,
                  let baseDocPath = try? LocalBookFiles.relativeURL(baseChapterPath, in: root).standardizedFileURL.path,
                  targetDocPath != baseDocPath {
            self.targetPath = nil
        }
        resourcePath = LocalBookFilteredContentResolver.resolveVisibleResourcePath(
            baseChapterPath: baseChapterPath,
            catalogPaths: activeCatalogBook.catalogEntries.map(\.path),
            in: projection,
            visiblePageOffset: displayRange.location,
            visiblePageUTF16Length: max(1, displayRange.length),
            pendingTargetPath: pendingTargetBeforeClear,
            currentResourcePath: resourcePath
        )
        visiblePage = selection.pageIndex; visiblePageCount = selection.totalPages
        if selection.location.screenSize.width > 0 {
            currentSublineScreenWidth = selection.location.screenSize.width
        }
        viewportReader.confirm(selection.viewportIdentity, layoutSignature: preferences.turnPageType == 3
            ? preferences.scrollSublineLayoutSignature(screenWidth: currentSublineScreenWidth,
                                                       contentRevision: selection.displayedRevision) : nil)
        currentLineOffsetFraction = preferences.turnPageType == 3 ? selection.location.lineOffsetFraction : nil
        currentChapterHeaderOffset = preferences.turnPageType == 3 ? selection.location.chapterHeaderOffset : nil
        let sourceRange = projection?.sourceRange(forDisplayRange: displayRange) ?? displayRange
        textOffset = sourceRange.location
        currentPageUTF16Length = max(1, sourceRange.length)
        initialTextOffset = sourceRange.location
        progression = Double(selection.pageIndex) / Double(max(selection.totalPages - 1, 1))
        lastVisibleLocalChapterIndex = selection.chapterIndex
        completeLocalCatalogJumpForReflow(
            chapterIndex: selection.chapterIndex,
            fromConfirmedSelection: true,
            isRestoringClampedPosition: false
        )
        confirmLocalActualReadingIfVisible(deferTimestampRefresh: selection.isActivelyScrolling)
        if !selection.isActivelyScrolling {
            scheduleProgressSave()
        }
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
        if LocalEPUBReadinessPolicy.evaluate(signal) == .ready {
            confirmLocalActualReadingIfVisible()
        }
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
    /// 设置与子面板共用贴底抽屉，展开期间隐藏底栏。
    private func usesSingleLayerSettingsDrawer(for target: Panel?) -> Bool {
        guard let target else { return false }
        return target == .settings || target == .fonts || target == .theme || target == .paging || target == .interaction || target == .dialogueHighlight
    }

    /// PDF 和原书 EPUB 保留模式专用标题栏。
    private var usesGrabberOnlyQuickSettingsHeader: Bool {
        book.format != .pdf && !usesOriginalEPUB
    }

    /// 设置类面板走与在线阅读器相同的共用外壳（`ReaderPanelShell`）：高度预算、标题栏和进出场滑移一致。
    /// 返回回导航栈的上一层（通常是「设置」），切换带方向动画，与在线一致。
    private func settingsPanelShell(_ target: Panel, geometry: GeometryProxy) -> some View {
        let layout = ReaderBottomBarLayout()
        let singleLayer = usesSingleLayerSettingsDrawer(for: target)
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
            fitsContentHeight: target == .settings || target == .more,
            isVisible: isPanelVisible,
            reduceMotion: reduceMotion,
            horizontalInsets: EdgeInsets(top: 0, leading: geometry.safeAreaInsets.leading,
                                          bottom: geometry.safeAreaInsets.bottom, trailing: geometry.safeAreaInsets.trailing),
            safeBottomInset: geometry.safeAreaInsets.bottom,
            toolbarHeight: singleLayer ? 0 : layout.panelAnchorHeight,
            bottomOffset: singleLayer ? 0 : layout.panelAnchorHeight + geometry.safeAreaInsets.bottom,
            showsHeader: !(target == .settings && usesGrabberOnlyQuickSettingsHeader),
            includesSafeBottomPadding: singleLayer,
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
        case .more:
            if usesPDFImageLayout { return 258 }
            return book.format == .txt ? 193 : 148
        case .speech: return 214
        case .dialogueHighlight: return 360
        case .contents, .paging: return 480 - 44
        case .theme: return ReaderChromeAppearanceKind.active.themePanelHeight
        }
    }

    private func panelTitle(_ target: Panel) -> String {
        switch target {
        case .contents: return "目录"
        case .settings: return "阅读设置"
        case .fonts: return "字体"
        case .theme: return "阅读背景"
        case .paging: return "翻页方式"
        case .interaction: return "手势"
        case .more: return "更多功能"
        case .speech: return "听书"
        case .dialogueHighlight: return "对话高亮"
        }
    }
    /// 与在线阅读器共用的快捷设置面板。
    private var quickSettingsPanel: some View {
        let normalizedFontName = ReaderFontOption.normalizedFontName(preferences.fontName)
        return ReaderQuickSettingsPanel(fontSize: $preferences.fontSize,
            brightness: brightnessController.displayedBrightness,
            followsSystemBrightness: brightnessController.followsSystemBrightness,
            selectedTheme: theme,
            selectedThemeIndex: resolvedLocalAppearance.activeBackgroundStorageIndex,
            themeChoices: quickThemes,
            onThemeSelect: { choice in
                if choice.opensThemePanel { open(.theme) }
                else { selectTheme(choice.theme) }
            }, onOpenPageSettings: { open(.paging) }, onOpenLayoutSettings: { openTypographyEditor() },
            onOpenFontSettings: { open(.fonts) }, onOpenMoreSettings: { open(.interaction) },
            onBrightnessChange: { brightnessController.setManualBrightness($0) },
            onFollowsSystemBrightnessChange: { brightnessController.setFollowsSystemBrightness($0) },
            isBookAppearanceEnabled: preferences.isBookAppearanceEnabled,
            editingScopeNotice: preferences.isBookAppearanceEnabled ? preferences.activeEditingScopeLabel : nil,
            currentFontTitle: ReaderSettingsSummary.fontTitle(for: normalizedFontName, in: appearance.fontOptions),
            appearanceMode: preferences.activeAppearanceMode,
            allowsFollowSystemAppearance: !usesPDFImageLayout,
            onSelectAppearanceMode: { mode in
                wallpaperActionTask?.cancel()
                preferences.setAppearanceMode(mode)
            },
            typesetStyle: preferences.typesetStyle,
            onSelectTypesetStyle: { preferences.typesetStyle = $0 },
            layoutSummary: ReaderSettingsSummary.typesetSummary(for: preferences.typesetStyle),
            pagingSummary: ReaderSettingsSummary.pagingTitle(for: preferences.turnPageType),
            gestureSummary: ReaderSettingsSummary.gestureSummary(),
            onClose: usesGrabberOnlyQuickSettingsHeader ? { closePanel() } : nil)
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
                        settingsAction("手势") { open(.interaction) }
                    }
                }
            } else if usesOriginalEPUB {
                VStack(spacing: 0) {
                    localBrightnessControl
                    ReaderSettingsDivider()
                    settingsAction("主题") { open(.theme) }
                    settingsAction("手势") { open(.interaction) }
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
            ReaderPagingPanel(
                turnPageType: $preferences.turnPageType,
                pageTurnAnimationEnabled: $preferences.pageTurnAnimationEnabled,
                followsSystemReduceMotion: $preferences.followsSystemReduceMotion
            )
        case .interaction: interactionPanel
        case .speech: speechPanel
        case .more: moreTools
        case .dialogueHighlight: dialogueHighlightPanel
        }
    }

    private var dialogueHighlightPanel: some View {
        ReaderDialogueHighlightDrawerContent(
            preferences: preferences,
            bookID: annotationBookID,
            theme: theme,
            allowsDialogueHighlight: allowsDialogueHighlight
        )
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
        let actionColumns = Array(repeating: GridItem(.flexible(), spacing: 0), count: (!usesPDFImageLayout && !usesOriginalEPUB) ? 3 : 2)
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
                if !usesPDFImageLayout && !usesOriginalEPUB {
                    ReaderToolbarActionButton(title: String(localized: "对话高亮"), systemImage: "text.quote") {
                        open(.dialogueHighlight)
                    }
                    .accessibilityIdentifier("local.reader.more.dialogueHighlight")
                }
                ReaderToolbarActionButton(title: String(localized: "书籍详情"), systemImage: "book.closed") {
                    closePanel()
                    showsLocalBookDetail = true
                }
                .accessibilityIdentifier("local.reader.more.bookDetail")
            }.padding(.vertical, AppSpacing.small)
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
    private var resolvedLocalAppearance: ReaderResolvedAppearance {
        if let previewDark = previewingThemeSlotDark {
            return appearance.resolvedAppearance(for: preferences.activeAppearanceSelection, isDark: previewDark)
        }
        return appearance.readingAppearance(for: preferences, systemScheme: usesPDFImageLayout ? nil : effectiveReaderColorScheme)
    }

    private var quickThemes: [ReaderQuickThemeChoice] {
        appearance.quickBackgroundChoices(for: resolvedLocalAppearance)
    }

    private var themePanel: some View {
        ReaderThemePanel(
            appearance: appearance,
            preferences: preferences,
            isDark: actualTheme.isDark,
            scopeNotice: usesIsolatedOriginalLayout
                ? "原版版面背景独立，不影响小说方案。"
                : (preferences.isGlobalAppearanceEnabled ? preferences.activeEditingScopeLabel : nil),
            allowsFollowSystem: !usesPDFImageLayout,
            onSelectColorTheme: { selectColorTheme($0, targetIsDark: $1) },
            onSelectWallpaper: { selectWallpaper($0, targetIsDark: $1) },
            onSelectMode: usesIsolatedOriginalLayout ? { mode in
                wallpaperActionTask?.cancel()
                preferences.setAppearanceMode(mode)
            } : nil,
            onTogglePerBookAppearance: (!usesIsolatedOriginalLayout && preferences.isBookAppearanceAvailable) ? { enabled in
                setPerBookAppearanceEnabled(enabled)
            } : nil,
            onPreviewSlotChange: { previewingThemeSlotDark = $0 },
            onError: { message in appearanceMessage = message },
            onOpenBackgroundManager: { appearanceManagerMode = .backgrounds }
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
            onEditChapters: book.format == .txt ? openChapterEditor : (book.format == .epub ? rebuildEPUBCatalogFromReader : nil),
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
        let eventTime = Date()
        let updateSource = actualReadingGate.progressSaveUpdateSource
        Task {
            await library.saveProgress(
                id: book.id,
                chapter: chapter,
                progression: progression,
                resourcePath: resourcePath,
                textOffset: textOffset,
                eventTime: eventTime,
                readingUpdateSource: updateSource
            )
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

    private var activeCatalogBook: LocalBook {
        library.books.first(where: { $0.id == book.id }) ?? book
    }

    private func rebuildEPUBCatalogFromReader() {
        Task {
            do {
                let refreshed = try await library.rebuildEPUBCatalog(id: book.id)
                reloadCatalogChapters()
                showReaderToast(refreshed ? "目录已刷新" : "目录已是最新")
            } catch {
                showReaderToast(error.localizedDescription)
            }
        }
    }

    private func makeCatalogChapters() -> [ChapterItem] {
        if book.format == .pdf {
            return Self.pdfChapters(bookID: book.id, pageCount: chapterCount, outline: pdfOutline)
        }
        return activeCatalogBook.catalogEntries.enumerated().map { index, item in
            ChapterItem(sourceID: "local", title: item.title, url: item.path, bookUrl: book.id, index: index, volumeTitle: item.volumeTitle)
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
        let expectedFragment: String? = {
            guard let expectedPath else { return nil }
            return try? LocalBookFiles.resource(expectedPath, in: root).fragment
        }()
        let expectedAnchorOffset: Int? = {
            guard !usesOriginalEPUB, let expectedFragment,
                  let content = paging.chapters[expectedChapterIndex] else { return nil }
            let resolved = filteredLocalContent(for: content, chapterIndex: expectedChapterIndex)
            return LocalBookFilteredContentResolver.anchorOffset(forFragment: expectedFragment, in: resolved)
        }()
        let target = LocalCatalogJumpTarget(
            generation: generation,
            title: title,
            expectedChapterIndex: expectedChapterIndex,
            expectedNavigationRevision: navigationRevision,
            expectedOriginalDocumentPath: expectedDocPath,
            expectedFragment: expectedFragment,
            expectedAnchorOffset: expectedAnchorOffset,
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
            if LocalCatalogJumpDecision.canAutoCompleteOnSafetyTimeout(
                target: target,
                hasBlockingError: loadingError != nil || paging.error != nil,
                currentChapterIndex: chapter,
                isChapterContentLoaded: paging.chapters[chapter]?.pdfDisplayMode == pdfDisplayMode
            ) {
                lastVisibleLocalChapterIndex = chapter
                finishLocalCatalogJumpReveal(generation: generation)
                return
            }
            let message = loadingError ?? paging.error ?? webError ?? "章节加载超时，请重试或返回目录"
            handleLocalCatalogJumpErrorIfNeeded(message)
        }
    }

    private func completeLocalCatalogJumpForReflow(
        chapterIndex: Int,
        fromConfirmedSelection: Bool,
        isRestoringClampedPosition: Bool = false
    ) {
        guard let target = activeLocalCatalogJump,
              LocalCatalogJumpDecision.canCompleteReflowCatalogJump(
                  target: target,
                  chapterIndex: chapterIndex,
                  currentChapterIndex: chapter,
                  hasBlockingError: loadingError != nil || paging.error != nil,
                  fromConfirmedSelection: fromConfirmedSelection,
                  isRestoringClampedPosition: isRestoringClampedPosition
              ) else {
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
        let transform = localTextTransform
        guard (0..<chapterCount).contains(index),
              case .ready = await paging.prepareChapter(
                index,
                count: chapterCount,
                transform: transform,
                pdfDisplayMode: pdfDisplayMode
              ),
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
        paging.cancelAdjacentLoad()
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
        restoredSublineSnapshot = nil
        currentLineOffsetFraction = nil
        currentChapterHeaderOffset = nil
        isRestoringClampedScrollPosition = false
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
    @ViewBuilder
    private func localAdjacentLoadOverlay(
        _ status: LocalAdjacentLoadStatus,
        floatingVisible: Bool,
        bottomBarHeight: CGFloat
    ) -> some View {
        VStack {
            Spacer()
            switch status {
            case let .loading(direction, _):
                HStack(spacing: AppSpacing.small) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                    Text(direction == .previous ? "正在加载上一章…" : "正在加载下一章…")
                        .appChromeFont(size: 13, weight: .medium)
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, AppSpacing.compact)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.68), in: Capsule())
                .padding(.bottom, floatingVisible ? bottomBarHeight + 18 : 36)
            case let .failed(direction, targetIndex, message):
                ReaderMessageCard(
                    iconName: "exclamationmark.triangle.fill",
                    title: direction == .previous ? "上一章加载失败" : "下一章加载失败",
                    message: message,
                    suggestion: "可继续阅读当前章，或稍后重试。",
                    actions: [
                        ReaderActionDescriptor(
                            title: "重试",
                            systemImage: "arrow.clockwise",
                            prominence: .primary,
                            accessibilityIdentifier: "local.reader.adjacent.retry"
                        ) {
                            requestLocalAdjacentEdge(direction: direction, targetIndex: targetIndex)
                        },
                        ReaderActionDescriptor(
                            title: "关闭",
                            role: .cancel,
                            prominence: .secondary,
                            accessibilityIdentifier: "local.reader.adjacent.dismiss"
                        ) {
                            paging.dismissAdjacentLoadError()
                        }
                    ],
                    compact: true
                )
                .padding(.horizontal, AppSpacing.standard)
                .padding(.bottom, floatingVisible ? bottomBarHeight + 18 : 36)
            }
        }
        .transition(.appMoveFade(edge: .bottom))
    }

    private func requestLocalAdjacentEdge(direction: LocalAdjacentDirection, targetIndex: Int) {
        let transform = localTextTransform
        let mode = pdfDisplayMode
        let count = chapterCount
        Task { @MainActor in
            _ = await paging.prepareAdjacentEdge(
                direction: direction,
                targetIndex: targetIndex,
                count: count,
                transform: transform,
                pdfDisplayMode: mode
            )
        }
    }

    private func turnAtEdge(_ step: Int) {
        let request = slideLoad.pending
        let baseChapter = (preferences.turnPageType == 3 && request == nil)
            ? (lastVisibleLocalChapterIndex ?? chapter)
            : chapter
        let target = baseChapter + step
        guard (0..<chapterCount).contains(target) else { slideLoad.pending = nil; return }
        if preferences.turnPageType == 3, request == nil {
            let direction: LocalAdjacentDirection = step < 0 ? .previous : .next
            requestLocalAdjacentEdge(direction: direction, targetIndex: target)
            return
        }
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
        let sublineKey = preferences.turnPageType == 3
            ? "\(ReaderScrollSublinePosition.quantizedLineOffsetFraction(currentLineOffsetFraction) ?? -1)|\(ReaderScrollSublinePosition.quantizedChapterHeaderOffset(currentChapterHeaderOffset) ?? -1)"
            : "-1|-1"
        return "\(chapter)|\(textOffset ?? -1)|\(progression)|\(resourcePath ?? "")|\(pdf != nil)|\(sublineKey)"
    }

    private var canPersistCurrentLocalProgress: Bool {
        LocalCatalogJumpDecision.canPersistProgress(
            awaitsInitialTargetConfirmation: awaitsInitialTargetConfirmation,
            catalogWasRebuilt: catalogWasRebuilt,
            hasActiveCatalogJump: activeLocalCatalogJump != nil,
            hasBlockingError: loadingError != nil || paging.error != nil || webError != nil
        ) && !isRestoringClampedScrollPosition && (book.format != .pdf || pdf != nil)
    }

    /// 进度延时合并写：800ms 内有新位置就重新计时，只有停稳后才写一次（与在线节奏一致）。
    /// 目录跳转尚未真正落页或处于章末截断恢复保护期间挂起写入，避免失败、取消或临时位置污染书架进度。
    private func scheduleProgressSave() {
        guard canPersistCurrentLocalProgress else { return }
        let key = progressSaveKey
        guard key != lastScheduledProgressKey else { return }
        lastScheduledProgressKey = key
        let savedChapter = chapter, savedProgress = progression, savedPath = resourcePath, savedOffset = textOffset
        let savedLineFraction = preferences.turnPageType == 3 ? currentLineOffsetFraction : nil
        let savedHeaderOffset = preferences.turnPageType == 3 ? currentChapterHeaderOffset : nil
        let savedSignature = viewportReader.layoutSignature
        let eventTime = Date()
        let updateSource = actualReadingGate.progressSaveUpdateSource
        progressSaveTask?.cancel()
        progressSaveTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            let saved = await library.saveProgress(
                id: book.id,
                chapter: savedChapter,
                progression: savedProgress,
                resourcePath: savedPath,
                textOffset: savedOffset,
                eventTime: eventTime,
                readingUpdateSource: updateSource
            )
            if saved && !Task.isCancelled {
                persistLocalSublineSnapshot(
                    chapter: savedChapter,
                    resourcePath: savedPath,
                    textOffset: savedOffset,
                    lineOffsetFraction: savedLineFraction,
                    chapterHeaderOffset: savedHeaderOffset,
                    layoutSignature: savedSignature
                )
            }
        }
    }

    private struct ImmediateProgressSavePayload {
        let chapter: Int
        let progression: Double
        let resourcePath: String?
        let textOffset: Int?
        let shouldPersistSubline: Bool
        let lineOffsetFraction: Double?
        let chapterHeaderOffset: Double?
        let layoutSignature: String?
        let eventTime: Date
        let updateSource: LastActualReadingUpdateSource
    }

    private func makeImmediateProgressSavePayload(
        readingUpdateSource: LastActualReadingUpdateSource?
    ) -> ImmediateProgressSavePayload? {
        let rollback = activeLocalCatalogJump?.rollbackPosition
        if rollback != nil {
            guard !catalogWasRebuilt, !awaitsInitialTargetConfirmation, (book.format != .pdf || pdf != nil) else {
                return nil
            }
        } else {
            guard canPersistCurrentLocalProgress else { return nil }
        }
        progressSaveTask?.cancel()
        progressSaveTask = nil
        let savedChapter = rollback?.chapter ?? chapter
        let savedProgress = rollback?.progression ?? progression
        var savedPath = rollback?.resourcePath ?? resourcePath
        let shouldPersistSubline = rollback == nil
        var savedOffset = rollback?.textOffset ?? textOffset
        var savedLineFraction = (shouldPersistSubline && preferences.turnPageType == 3) ? currentLineOffsetFraction : nil
        var savedHeaderOffset = (shouldPersistSubline && preferences.turnPageType == 3) ? currentChapterHeaderOffset : nil
        if shouldPersistSubline, preferences.turnPageType == 3, book.format != .pdf,
           book.chapters.indices.contains(savedChapter), let content = paging.chapters[savedChapter],
           let sample = viewportReader.sample(chapterID: localChapterID(savedChapter), pageIndex: visiblePage,
                                              signature: currentLocalSublineLayoutSignature(forChapter: savedChapter)) {
            let projection = filteredLocalContent(for: content, chapterIndex: savedChapter)
            let position = LocalBookFilteredContentResolver.immediatePosition(
                baseChapterPath: book.chapters[savedChapter].path, catalogPaths: activeCatalogBook.catalogEntries.map(\.path),
                in: projection, displayOffset: sample.textOffset
            )
            savedPath = position.resourcePath
            savedOffset = position.sourceOffset
            savedLineFraction = sample.lineOffsetFraction.map(Double.init)
            savedHeaderOffset = sample.headerOffset.map(Double.init)
        }
        let savedSignature = shouldPersistSubline ? viewportReader.layoutSignature : nil
        let eventTime = Date()
        let updateSource = readingUpdateSource ?? actualReadingGate.progressSaveUpdateSource
        if shouldPersistSubline {
            lastScheduledProgressKey = progressSaveKey
        }
        return ImmediateProgressSavePayload(
            chapter: savedChapter,
            progression: savedProgress,
            resourcePath: savedPath,
            textOffset: savedOffset,
            shouldPersistSubline: shouldPersistSubline,
            lineOffsetFraction: savedLineFraction,
            chapterHeaderOffset: savedHeaderOffset,
            layoutSignature: savedSignature,
            eventTime: eventTime,
            updateSource: updateSource
        )
    }

    private func persistImmediateProgress(_ payload: ImmediateProgressSavePayload) async {
        let saved = await library.saveProgress(
            id: book.id,
            chapter: payload.chapter,
            progression: payload.progression,
            resourcePath: payload.resourcePath,
            textOffset: payload.textOffset,
            refreshShelf: true,
            eventTime: payload.eventTime,
            readingUpdateSource: payload.updateSource
        )
        if saved && payload.shouldPersistSubline {
            persistLocalSublineSnapshot(
                chapter: payload.chapter,
                resourcePath: payload.resourcePath,
                textOffset: payload.textOffset,
                lineOffsetFraction: payload.lineOffsetFraction,
                chapterHeaderOffset: payload.chapterHeaderOffset,
                layoutSignature: payload.layoutSignature
            )
        }
    }

    /// 立即落盘：离场、切后台和退出阅读器时用（取消等待中的合并写，写完刷新书架进度）。
    /// 若存在未确认落页的目录跳转，写入跳转前的回滚位置，绝不保存未确认目标章。
    private func save(readingUpdateSource: LastActualReadingUpdateSource? = nil) {
        guard let payload = makeImmediateProgressSavePayload(readingUpdateSource: readingUpdateSource) else {
            return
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
            await persistImmediateProgress(payload)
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

    private func syncContentFilterRevision() {
        let latestRevision = ReaderContentFilterSnapshot.shared.currentRevision
        guard contentFilterRevision != latestRevision else { return }
        contentFilterRevision = latestRevision
        LocalBookFilteredContentResolver.clearCache()
    }

    private func filteredLocalContent(
        for content: LocalBookPublicationChapter,
        chapterIndex: Int
    ) -> ReaderContentFilter.FilteredTextResult {
        let leadingTitle = deduplicatingLeadingTitle(for: chapterIndex)
        let key = "\(localChapterContentRevision(content))|\(book.title)|\(book.author)|\(chapterIndex)|\(leadingTitle ?? "")"
        return LocalBookFilteredContentResolver.resolveCached(
            cacheKey: key,
            text: content.text,
            anchors: content.anchors,
            filter: ReaderContentFilterSnapshot.shared.snapshot.filter.forBook(localFilterBookScope),
            allowsFilter: book.format != .pdf,
            deduplicatingLeadingTitle: leadingTitle
        )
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
            textTransform: effectiveFanjianMode,
            retry: retryRevision
        )
        guard book.format != .pdf else { return base }
        return "\(base)-f\(ReaderContentFilterSnapshot.shared.currentRevision)-s\(contentFilterRevision)"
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

    private func confirmLocalActualReadingIfVisible(eventTime: Date = Date(), deferTimestampRefresh: Bool = false) {
        guard isReaderVisible, loadingError == nil, webError == nil else { return }
        if book.format == .pdf {
            guard let pdf, pdf.pageCount > 0 else { return }
        }
        awaitsInitialTargetConfirmation = false
        guard let confirmedAt = actualReadingGate.confirmActualReading(eventTime: eventTime) else {
            return
        }
        LastActualReadingStore.shared.record(
            bookID: book.id,
            sourceID: "",
            mediaKind: "text",
            isLocal: true,
            lastReadAt: confirmedAt,
            source: .actualReading,
            skipIfSameBook: deferTimestampRefresh
        )
    }

    private func finish() {
        isReaderVisible = false
        let updateSource = actualReadingGate.invalidateCapturingProgressSaveSource()
        readingSession.end()
        autoReadSession.end()
        if book.format == .epub {
            guard !isClosingEPUB else { return }
            isClosingEPUB = true
            guard let payload = makeImmediateProgressSavePayload(readingUpdateSource: updateSource) else {
                progressSaveTask?.cancel()
                progressSaveTask = nil
                closeReader()
                return
            }
            Task {
                await persistImmediateProgress(payload)
                closeReader()
            }
            return
        }
        save(readingUpdateSource: updateSource)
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
