//
//  ReaderView.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif

struct ReaderView: View {
    let viewModel: ReaderViewModel

    var body: some View {
        ReaderScreen(viewModel: viewModel)
    }
}

enum ReaderColorSchemeResolver {
    static func preferredScheme(
        isReaderChromeVisible: Bool,
        activePanel: ReaderPanel?,
        renderedPanel: ReaderPanel?,
        statusBarStatus: Int,
        autoDarkMode: Bool,
        readerThemeIsDark: Bool
    ) -> ColorScheme? {
        if activePanel == .catalog || renderedPanel == .catalog {
            // 目录跟随阅读主题的日夜：白天读书打开目录不再突然变黑，夜间也不会刺眼。
            return readerThemeIsDark ? .dark : .light
        }
        // 遵循阅读主题的日夜状态，杜绝工具栏弹出时界面全局暗黑闪烁割裂
        return readerThemeIsDark ? .dark : .light
    }
}

private struct ReaderPageState: Equatable {
    let page: Int
    let total: Int
}

/// 书签状态关心的「正在显示哪一页」：章节 ID / URL、页码，以及这一页的内容区间。
/// 内容区间也参与比较：重新分页后即使页码没变，页首偏移变了，图标也要重新判定。
private struct ReaderBookmarkAnchor: Equatable {
    let chapterID: String
    let chapterURL: String
    let page: Int
    let pageStart: Int
    let pageEnd: Int
}
@MainActor
private final class ReaderUIStore: ObservableObject {
    @Published var barsHidden = true
    @Published var cacheToast: String?
    @Published var tutorialStep = 0
    @Published var showTutorialNudge = false
    @Published var didOfferTutorialHint = false
}

struct ReaderPageID: Hashable, Identifiable {
    let chapterID: String
    let pageIndex: Int

    var id: String {
        "\(chapterID)#\(pageIndex)"
    }
}

struct ReaderVisiblePageSelection: Equatable {
    let id: ReaderPageID
    let bookID: String
    let chapterID: String
    let chapterURL: String
    let chapterTitle: String
    let chapterIndex: Int
    let sourceID: String
    let pageIndex: Int
    let totalPages: Int
    let location: ReaderPageLocation
    var isRestoringClampedPosition: Bool = false
    var isActivelyScrolling: Bool = false
    var displayedRevision: String = ""
    var viewportIdentity: ReaderViewportIdentity? = nil
}

struct ReaderProgressCommitStateMachine: Equatable {
    enum Decision: Equatable {
        case suppress
        case deferWhileScrolling(ReaderVisiblePageSelection)
        case commit(ReaderVisiblePageSelection)
    }

    private(set) var confirmedSelection: ReaderVisiblePageSelection?
    private(set) var isRestoringClampedPosition = false

    mutating func receive(_ selection: ReaderVisiblePageSelection) -> Decision {
        isRestoringClampedPosition = selection.isRestoringClampedPosition
        if selection.isRestoringClampedPosition || confirmedSelection == selection {
            return .suppress
        }
        confirmedSelection = selection
        return selection.isActivelyScrolling
            ? .deferWhileScrolling(selection)
            : .commit(selection)
    }

    func selectionForFlush() -> ReaderVisiblePageSelection? {
        confirmedSelection
    }

    mutating func resetForChapterSwitch() {
        confirmedSelection = nil
        isRestoringClampedPosition = false
    }
}

private struct ReaderEdgeRecenterRequest: Equatable {
    let side: ReaderAdjacentChapterSide
    let sourceChapterIndex: Int
    let targetChapterIndex: Int
}

private struct ReaderVisibleChapterContext: Equatable {
    let chapterID: String
    let chapterURL: String
    let chapterTitle: String
    let chapterIndex: Int
    let sourceID: String

    init(
        chapterID: String,
        chapterURL: String,
        chapterTitle: String,
        chapterIndex: Int,
        sourceID: String
    ) {
        self.chapterID = chapterID
        self.chapterURL = chapterURL
        self.chapterTitle = chapterTitle
        self.chapterIndex = chapterIndex
        self.sourceID = sourceID
    }

    init(selection: ReaderVisiblePageSelection) {
        self.init(
            chapterID: selection.chapterID,
            chapterURL: selection.chapterURL,
            chapterTitle: selection.chapterTitle,
            chapterIndex: selection.chapterIndex,
            sourceID: selection.sourceID
        )
    }
}

/// 一章的段评计数目标。连续阅读时同时覆盖可见章与相邻章，
/// 跨章前气泡层就已就绪；key 绑定正文版本与繁简模式，内容变了才重查。
private struct ReaderParagraphReviewTarget {
    let entry: ChapterItem
    let layerChapterID: String
    let sourceID: String
    let chapterIndex: Int
    let text: String
    let key: String
}

enum ReaderPageRestoreResolver {
    static func initialPage(
        chapterID: String,
        pendingAdjacentChapterID: String?,
        pendingAdjacentPage: Int?,
        currentPageLocationChapterID: String?,
        currentPage: Int,
        totalPages: Int,
        savedOffset: Double
    ) -> Int {
        if pendingAdjacentChapterID == chapterID, let pendingAdjacentPage {
            return max(0, pendingAdjacentPage)
        }
        if currentPageLocationChapterID == chapterID, totalPages > 1 || currentPage > 0 {
            return max(0, currentPage)
        }
        return Int(max(0, savedOffset.rounded()))
    }

    static func initialTextOffset(
        chapterID: String,
        pendingAdjacentChapterID: String?,
        pendingAdjacentTextOffset: Int?,
        currentPageLocationChapterID: String?,
        currentTextOffset: Int,
        savedTextOffset: Int
    ) -> Int {
        if pendingAdjacentChapterID == chapterID, let pendingAdjacentTextOffset {
            return max(0, pendingAdjacentTextOffset)
        }
        if currentPageLocationChapterID == chapterID, currentTextOffset > 0 {
            return max(0, currentTextOffset)
        }
        return max(0, savedTextOffset)
    }
}

/// 当前章的分页坐标：`ReaderScreen` 对外暴露给书签跳转用（页码↔字符偏移的换算依据）。
struct ReaderBookmarkPageLayout: Equatable, Sendable {
    let chapterURL: String
    let pageRanges: [ReaderPageRange]

    /// 第 `page` 页的文本区间；越界返回 nil。
    func range(at page: Int) -> ReaderPageRange? {
        pageRanges.indices.contains(page) ? pageRanges[page] : nil
    }

    /// 偏移落在第几页。
    func page(containing offset: Int) -> Int {
        BookmarkPageResolver.page(containing: offset, in: pageRanges)
    }
}

/// 内容坐标与页码之间的换算（书签共用）。
enum BookmarkPageResolver {
    static func page(containing offset: Int, in pageRanges: [ReaderPageRange]) -> Int {
        guard !pageRanges.isEmpty else { return 0 }
        for (index, range) in pageRanges.enumerated() {
            if offset < range.endLocation { return index }
        }
        return max(pageRanges.count - 1, 0)
    }
}

private struct ReaderScreen: View {
    @Environment(\.windowMetrics) private var windowMetrics
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.bookCloseAction) private var bookCloseAction
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var container: DependencyContainer
    @EnvironmentObject private var authCoordinator: SourceAuthenticationCoordinator
    @StateObject var viewModel: ReaderViewModel
    @StateObject private var uiStore = ReaderUIStore()
    @StateObject private var brightnessController = ReaderBrightnessController()
    @StateObject private var readerPreferences: ReaderPreferencesStore
    @State private var viewportReader = ReaderViewportReader()
    @StateObject private var autoReadSession = ReaderAutoReadSession()
    @ObservedObject private var appearance = ReaderAppearanceLibrary.shared
    @State private var allowsDialogueHighlight = PremiumGate.current?.allows(.dialogueHighlight) ?? true
    @State private var appearanceManagerMode: ReaderAppearanceManagerMode?
    @State private var wallpaperPaywallFeature: PremiumFeature?
    @State private var wallpaperActionTask: Task<Void, Never>?
    @State private var showsContentFilter = false
    @State private var showsTapZoneEditor = false
    private struct TypographyEditorSession: Identifiable {
        let id = UUID()
        let context: ReaderLivePreviewContext
        let anchorChapterID: String
        let anchorTextOffset: Int
    }

    @State private var typographyEditorSession: TypographyEditorSession?
    @State private var showsSelectionMenuEditor = false
    @State private var swipeGestureFeedback = ReaderSwipeGestureFeedbackState()
    @State private var showsBookFanjianDialog = false
    /// 听书进度与当前阅读位置不在同一章时，让用户选从哪里听（参照 Kindle/Audible 的 Whispersync 做法）。
    @State private var readAloudPositionChoice: ReadAloudPositionChoice?
    /// 最近一次请求开始听书的时间，只用来记录“点击到第一句朗读”的耗时。
    @State private var readAloudStartRequestedAt: Date?
    @State private var contentFilterRevisionAtOpen = 0
    @State private var pendingInPlaceAnchor: (chapterID: String, anchor: BookmarkContentAnchor, oldUTF16Length: Int)?
    @State private var filteredCatalog: (key: CatalogFilterKey, snapshot: ChapterCatalogSnapshot)?
    private struct CatalogFilterKey: Equatable {
        let generation: UUID
        let revision: Int
        let bookKey: String?
    }
    @StateObject private var readAloudSession = ReadAloudSessionStore.shared
    @ObservedObject private var ttsProfileStore = TTSProfileStore.shared
    @StateObject private var consentGate = ReaderCloudConsentGate()
    @State private var isShowingTTSConfigSheet = false
    @State private var listeningRequest: SpeechListeningRequest?
    @State private var didRequestReaderExit = false
    /// 加入书架失败的原因；非空时弹出提示，并暂停目录手势避免误触。
    @State private var bookshelfSaveError: String?
    @State private var currentPage = 0
    @State private var totalPages = 1
    @State private var currentPageLocation: ReaderPageLocation = .initial
    @State private var currentPageLocationChapterID: String?
    @State private var pendingJumpToLastPage = false
    @State private var bookmarkWriteInProgress = false
    @State private var currentVisiblePageText = ""
    @State private var speechFollowMode: ReaderSpeechFollowMode = .following
    /// 上一次处理朗读位置时朗读所在的章；用来区分“朗读自己换章了”和“用户把阅读器翻到别的章”。
    @State private var lastFollowedSpeechChapterIndex: Int?
    @State private var speechFollowTask: Task<Void, Never>?
    @State private var speechFollowTargetChapterIndex: Int?
    @State private var batteryLevel: Float = UIDevice.current.batteryLevel
    @State private var clockTick = Date()
    @State private var catalogSegmentSelection = 0
    @State private var catalogSearchText = ""
    @State private var bookmarks: [BookmarkEntry] = []
    /// 本书书签是否已经完整读过一次；读过后图标判定只走本地列表，翻页不再逐页查库。
    @State private var bookmarksLoaded = false
    /// 阅读器回传的当前章分页坐标；旧书签回填与内容坐标换算都靠它。
    @State private var currentBookmarkPageRangeSnapshot = ReaderBookmarkPageLayout(chapterURL: "", pageRanges: [])
    @StateObject private var annotationController = ReaderAnnotationController()
    @State private var textNavigation = ReaderTextNavigation()
    /// 阅读统计 PR2：这次打开阅读器对应的计时会话；onAppear 开始，onDisappear 结束，
    /// scenePhase 切后台/回前台只暂停/恢复，不结束整个会话（翻回来接着算同一段阅读）。
    @State private var readingSession = ReadingSessionCoordinator(mediaType: .text)
    @State private var isReaderVisible = false
    @State private var catalogReversed = false
    /// 新版：底栏「进度」是否展开章节进度行。
    @State private var cachedChapterIDs: Set<String> = []
    @State private var isHandlingChapterTurn = false
    @State private var scrollEdgeLoad: (id: UUID, sourceID: String, targetID: String, task: Task<Void, Never>)?
    @State private var slideLoad = ReaderPageTurnPolicy.SlideChapterLoad()
    @AppStorage(SourceSwitchPreferences.relaxAuthorMatchKey) private var relaxSourceAuthorMatch = false
    @AppStorage(ReaderTimedKeepScreenOn.storageKey) private var keepScreenOnMinutes = 0
    @AppStorage(ReaderBottomMenuConfiguration.storageKey) private var bottomMenuConfiguration = ""
    @State private var sourceSwitchTask: Task<Void, Never>?
    @State private var sourceSearchLaunchTask: Task<Void, Never>?
    @State private var isPreparingSourceSwitchSearch = false
    @State private var sourceSwitchingSourceID: String?
    @State private var sourceSwitchCancellationMessage = "已取消换源"
    @State private var sourceToastScope: UUID?
    @State private var sourceToastScopeKey: String?
    @State private var bookReviewContext: XBSCommunityContext?
    @State private var paragraphSource: ReaderParagraphSource?
    /// 按章节保存的段评气泡层（键为页面模型的 chapterID）。
    /// 连续翻页只更新可见章、不更新 currentChapter，单层绑定首章会让后续章节永远没气泡。
    @State private var paragraphLayers: [String: ReaderParagraphLayer] = [:]
    /// 每章已成功计数的请求 key，避免窗口刷新时重复请求同一章。
    /// 失败不写入：预查失败的章节翻入可见后、或点「刷新段评」时要能重试。
    @State private var paragraphLayerKeys: [String: String] = [:]
    /// 手动刷新段评时递增，强制计数任务重跑（只重试未成功的章节）。
    @State private var paragraphRetryNonce = 0
    /// 气泡层缓存的最近使用顺序（旧 → 新），超出上限的章节淘汰。
    @State private var paragraphLayerOrder: [String] = []
    @State private var titleReviewsByChapter: [String: ReaderParagraphSelection] = [:]
    @State private var paragraphSelection: ReaderParagraphSelection?
    @State private var legadoContentSource: LegadoBookSource?
    @State private var isOpeningSourceReviews = false
    @State private var showsBookReviews = false
    @State private var bookDetailPresentation: SearchBookItem?
    @State private var showsReviewSources = false
    @State private var readerDisplayKey = ""
    /// 繁简转换开启时的相邻章候选（异步转换后缓存）。键是「模式 + 候选 id」，id 已含正文指纹。
    @State private var convertedPageWindowKey = ""
    @State private var convertedPageWindowCandidates: [ReaderAdjacentChapterPageCandidate] = []
    @State private var readerDisplayText = ""
    @State private var readerDisplayAttributedText: ReaderAttributedText?
    @State private var pendingPaymentPayload: ReaderPaymentActionPayload?
    @State private var deferredPaymentAction: DeferredPaymentAction?
    @State private var isExecutingPaymentAction = false

    private enum DeferredPaymentAction {
        case openBrowser(ReaderPaymentActionPayload)
        case refreshAfterPaySuccess(ReaderPaymentActionPayload)
        case executePayAction(ReaderPaymentActionPayload)
        case openExternalURL(URL)
    }
    @State private var readerExportDocument: ReaderExportDocument?
    @State private var isReaderExporterPresented = false
    @State private var isPreparingReaderExport = false
    @State private var exportTask: Task<Void, Never>?
    @State private var exportProgress = ""
    @State private var exportPrompt: ExportPrompt?
    @State private var exportFollowUp: ExportAction?
    /// 端侧 AI 防剧透 PR6：前情回顾的呈现状态；nil = 未请求，之后分别是加载中/结果/失败三态。
    @State private var recapState: ReaderRecapSheet.Presentation?
    @State private var recapTask: Task<Void, Never>?
    @State private var chapterCacheTask: Task<Void, Never>?
    @State private var chapterCachePreparationError: String?
    @State private var chapterCacheRunID: UUID?
    @State private var downloadPresenceToken = UUID()
    @State private var chapterCacheProgress: ReaderChapterCacheProgress?
    @State private var chapterCacheReport: ReaderChapterCacheReport?
    @State private var confirmsRemainingCache = false
    @State private var showsCacheFailures = false
    private struct CatalogJumpTarget: Equatable {
        let generation: Int
        let bookID: String
        let sourceID: String
        let chapter: ChapterItem
        let textOffset: Int?
        let anchor: BookmarkContentAnchor?
        let legacyBookmark: BookmarkEntry?
        let predictedCached: Bool
        let openedFromCatalog: Bool
    }

    private struct CatalogJumpSourceSwitchContext: Equatable {
        let originalBookID: String
        let originalSourceID: String
        let targetChapter: ChapterItem
        let targetTextOffset: Int?
        let targetAnchor: BookmarkContentAnchor?
        let targetLegacyBookmark: BookmarkEntry?
        let failureMessage: String?
    }

    @State private var toastTask: Task<Void, Never>?
    @State private var catalogJumpTask: Task<Void, Never>?
    @State private var catalogJumpChromeRevealTask: Task<Void, Never>?
    @State private var catalogJumpSafetyTimeoutTask: Task<Void, Never>?
    @State private var catalogJumpGeneration = 0
    @State private var activeCatalogJump: CatalogJumpTarget?
    @State private var catalogJumpPhase: ReaderCatalogJumpOverlayPhase?
    @State private var pendingCatalogJumpSourceSwitch: CatalogJumpSourceSwitchContext?
    @State private var lastVisiblePageSelection: ReaderVisiblePageSelection?
    @State private var frozenCatalogChapterID: String?

    private var catalogJumpTitle: String? {
        catalogJumpPhase?.title
    }
    @State private var showsBookSearch = false
    @State private var bookSearchInitialQuery = ""
    private struct SelectionFilterDraft: Identifiable {
        let id = UUID()
        let pattern: String
    }
    @State private var selectionFilterDraft: SelectionFilterDraft?
    private final class ScrollRuntimeState {
        var progressCommitGate = ReaderProgressCommitStateMachine()
        var lastVisiblePageSelectionKey = ""
        var lastPageTurnAcceleration: (page: Int, at: Date)?
        var pageWindowRecenterTask: Task<Void, Never>?
        var pendingSettledSelection: ReaderVisiblePageSelection?
        var pendingConfirmedSelection: ReaderVisiblePageSelection?
    }
    @State private var scrollRuntime = ScrollRuntimeState()
    @State private var liveScrollStatus = ReaderLiveScrollStatus()
    @State private var visibleChapterContext: ReaderVisibleChapterContext?
    @State private var pendingBookmarkJump: BookmarkEntry?
    @State private var pendingBookmarkShouldMaterialize = true
    @State private var pendingEdgeRecenter: ReaderEdgeRecenterRequest?
    @State private var panelNavigation = ReaderPanelNavigation<ReaderPanel>()
    @State private var panelContentDirection = ReaderPanelNavigation<ReaderPanel>.Direction.replace
    /// 面板三段状态走共用状态机（`ReaderPanelTransitionState`，与本地阅读器同一份）：
    /// 逻辑打开的面板、实际渲染的面板、是否展示，及退场清理代次都在里面。
    @State private var panelState = ReaderPanelTransitionState<ReaderPanel>()
    @State private var catalogSession = ReaderCatalogTransitionSession()
    @State private var isCatalogInteractiveDismissing = false
    /// speech-resume：本书上次听到的位置（有则主入口显示“继续听”）。
    @State private var readAloudResumeProgress: ReadAloudProgressEntry?
    /// 换源会换掉 bookID；记住上一个 bookID，才能把听书进度和正在播的会话一起迁到新书上。
    @State private var readAloudTrackedBookID: String?
    /// speech-resume 启动请求代次：双击/换源/播放状态变化时，旧异步结果直接丢弃（P1 stale-result）。
    @State private var readAloudStartGeneration: UInt64 = 0

    private var thermalStateChanges: NotificationCenter.Publisher {
        _ = ProcessInfo.processInfo.thermalState
        return NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
    }
    #if DEBUG
    private static let isPageEventLoggingEnabled = ProcessInfo.processInfo.environment["MTSK_READER_PAGE_LOGS"] == "1"
    #else
    private static let isPageEventLoggingEnabled = false
    #endif

    private struct AppliedChapterIdentity: Equatable {
        let bookID: String
        let chapterID: String
        let sourceID: String
        let url: String
        let contentRevision: String
    }

    @State private var lastAppliedChapterIdentity: AppliedChapterIdentity
    @State private var hasAttemptedInitialLoad = false
    @State private var hasRenderedFirstPage = false

    init(viewModel: ReaderViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
        let initialScope = ReaderBookAppearanceScope(
            bookID: ReaderBookAppearanceScope.onlineBookID(viewModel.bookID),
            systemIsDark: ReaderSystemAppearanceResolver.currentDisplayColorScheme() == .dark
        )
        _readerPreferences = StateObject(wrappedValue: ReaderPreferencesStore(initialBookAppearanceScope: initialScope))
        _lastAppliedChapterIdentity = State(initialValue: AppliedChapterIdentity(
            bookID: viewModel.bookID,
            chapterID: viewModel.currentChapter.id,
            sourceID: viewModel.currentChapter.sourceID,
            url: viewModel.currentChapter.url,
            contentRevision: viewModel.contentRevision
        ))
    }

    private var barsHidden: Bool {
        get { uiStore.barsHidden }
        nonmutating set { uiStore.barsHidden = newValue }
    }

    private var activePanel: ReaderPanel? { panelState.active }
    private enum ReaderToolsAnchor {
        case top
        case bottom
    }

    @State private var toolsAnchor: ReaderToolsAnchor = .top
    @State private var previewingThemeSlotDark: Bool? = nil

    private var renderedPanel: ReaderPanel? { panelState.rendered }
    private var isRenderedPanelVisible: Bool { panelState.isVisible }

    private var tutorialStep: Int {
        get { uiStore.tutorialStep }
        nonmutating set { uiStore.tutorialStep = newValue }
    }

    private var showTutorialNudge: Bool {
        get { uiStore.showTutorialNudge }
        nonmutating set { uiStore.showTutorialNudge = newValue }
    }

    private var didOfferTutorialHint: Bool {
        get { uiStore.didOfferTutorialHint }
        nonmutating set { uiStore.didOfferTutorialHint = newValue }
    }

    private var fontName: String {
        get { readerPreferences.fontName }
        nonmutating set { readerPreferences.fontName = newValue }
    }

    private var fontSize: Double {
        get { readerPreferences.fontSize }
        nonmutating set { readerPreferences.fontSize = newValue }
    }

    private var lineSpacing: Double {
        get { readerPreferences.lineSpacing }
        nonmutating set { readerPreferences.lineSpacing = newValue }
    }

    private var readerTypography: ReaderTypographySettings {
        ReaderTypographySettings(
            headIndentCharacters: readerPreferences.headIndentCharacters,
            fontWeight: readerPreferences.fontWeight,
            wordSpacing: readerPreferences.wordSpacing,
            paragraphSpacing: readerPreferences.paragraphSpacing,
            titleWordSpacing: readerPreferences.titleWordSpacing,
            titleLineSpacing: readerPreferences.titleLineSpacing,
            titleTopSpacing: readerPreferences.titleTopSpacing,
            titleBottomSpacing: readerPreferences.titleBottomSpacing,
            titleFontWeight: readerPreferences.titleFontWeight,
            titleFontSizeOffset: readerPreferences.titleFontSizeOffset,
            titleAlignmentRaw: readerPreferences.titleAlignmentRaw
        )
    }

    private var horizontalPadding: Double {
        get { readerPreferences.horizontalPadding }
        nonmutating set { readerPreferences.horizontalPadding = newValue }
    }

    private var verticalPadding: Double {
        get { readerPreferences.verticalPadding }
        nonmutating set { readerPreferences.verticalPadding = newValue }
    }

    private var alignmentRaw: Int {
        get { readerPreferences.alignmentRaw }
        nonmutating set { readerPreferences.alignmentRaw = newValue }
    }

    private var fanjianMode: Int {
        get { readerPreferences.fanjianMode }
        nonmutating set { readerPreferences.fanjianMode = newValue }
    }

    private var effectiveFanjianMode: Int {
        if let bookMode = viewModel.bookExtra?.fanjianMode, bookMode >= 0 {
            return bookMode
        }
        return fanjianMode
    }

    private var iPadDoubleCol: Bool {
        get { readerPreferences.iPadDoubleCol }
        nonmutating set { readerPreferences.iPadDoubleCol = newValue }
    }

    private var keepScreenOn: Bool {
        get { readerPreferences.keepScreenOn }
        nonmutating set { readerPreferences.keepScreenOn = newValue }
    }

    private var autoDarkMode: Bool {
        readerPreferences.autoDarkMode
    }

    private var autoHideHomeIndicator: Bool {
        get { readerPreferences.autoHideHomeIndicator }
        nonmutating set { readerPreferences.autoHideHomeIndicator = newValue }
    }

    private var statusBarStatus: Int {
        get { readerPreferences.statusBarStatus }
        nonmutating set { readerPreferences.statusBarStatus = newValue }
    }

    private var showTime: Bool {
        get { readerPreferences.showTime }
        nonmutating set { readerPreferences.showTime = newValue }
    }

    private var showBatteryView: Bool {
        get { readerPreferences.showBatteryView }
        nonmutating set { readerPreferences.showBatteryView = newValue }
    }

    private var showBatteryLabel: Bool {
        get { readerPreferences.showBatteryLabel }
        nonmutating set { readerPreferences.showBatteryLabel = newValue }
    }

    private var showChapterTitle: Bool {
        get { readerPreferences.showChapterTitle }
        nonmutating set { readerPreferences.showChapterTitle = newValue }
    }

    private var showChapterProgress: Bool {
        get { readerPreferences.showChapterProgress }
        nonmutating set { readerPreferences.showChapterProgress = newValue }
    }

    private var showBookProgress: Bool {
        get { readerPreferences.showBookProgress }
        nonmutating set { readerPreferences.showBookProgress = newValue }
    }

    /// 页内信息可见性。六个开关与页眉/页脚样式收敛成一份配置，同时喂给 SwiftUI 外层状态栏与
    /// UIKit 阅读内核，避免两边各画一套。
    private var pageInfoVisibility: ReaderPageInfoVisibility {
        readerPreferences.pageInfoVisibility
    }

    /// 页内挂件位置契约。与可见性同源，遵守正文边距跟随开关，一起下发给阅读内核。
    private var widgetInsets: ReaderPageWidgetInsets {
        readerPreferences.widgetInsets
    }

    /// 电量未知时返回 nil。0...1 之外的值（模拟器返回 -1）视为未知。
    private var validBatteryLevel: Float? {
        batteryLevel >= 0 ? batteryLevel : nil
    }

    /// 页内信息里随时间变化的部分。这里是**唯一来源**：整分钟时钟与
    /// batteryLevelDidChangeNotification 都汇到这里，再下发给阅读内核，
    /// 内核不再自起 timer、也不自己读 UIDevice。
    private var pageInfoSnapshot: ReaderPageInfoSnapshot {
        ReaderPageInfoSnapshot(clockText: timeText, batteryLevel: validBatteryLevel)
    }

    /// 页内信息由哪一层渲染。分页/仿真/上下平移模式交给 UIKit 阅读页（标题与页脚
    /// 挂在纸张上，随翻页一起运动），连续滚动模式的固定页眉、页脚由 SwiftUI 接管。
    /// 两层互斥，同一份信息不会同时出现两次。
    private var usesSwiftUIStatusOverlay: Bool {
        ReaderPageInfoOwner.usesSwiftUIStatusOverlay(turnPageType: readerPreferences.turnPageType)
    }

    private var readerTutorialCompleted: Bool {
        get { readerPreferences.readerTutorialCompleted }
        nonmutating set { readerPreferences.readerTutorialCompleted = newValue }
    }

    private var readerTutorialNeverShow: Bool {
        get { readerPreferences.readerTutorialNeverShow }
        nonmutating set { readerPreferences.readerTutorialNeverShow = newValue }
    }

    private func preferenceBinding<Value>(
        _ keyPath: ReferenceWritableKeyPath<ReaderPreferencesStore, Value>
    ) -> Binding<Value> {
        Binding(
            get: { readerPreferences[keyPath: keyPath] },
            set: { readerPreferences[keyPath: keyPath] = $0 }
        )
    }

    @State private var viewportSafeAreaInsets = EdgeInsets()
    @State private var hasMeasuredViewport = false

    var body: some View {
        readerDialogs
            .premiumPaywallSheet(feature: $wallpaperPaywallFeature) { feature in
                if feature == .readerBookAppearance {
                    setReaderPerBookAppearanceEnabled(true)
                }
            }
            .background(
                Color.clear
                    .fullScreenCover(item: $typographyEditorSession) { editor in
                        ReaderUnifiedTypographyEditorView(
                            preferences: readerPreferences,
                            presetStore: .shared,
                            appearance: appearance,
                            previewContext: editor.context,
                            forceStandardScope: false,
                            onDidCommit: { _ in
                                restoreAnchorAfterTypographyCommit(
                                    chapterID: editor.anchorChapterID,
                                    offset: editor.anchorTextOffset
                                )
                            },
                            onDidCancel: {}
                        )
                    }
            )
            .onReceive(PremiumGate.observedAccess(for: .dialogueHighlight)) { allowsDialogueHighlight = $0 }
            .onReceive(PremiumGate.observedAccess(for: .readerBookAppearance)) { _ in
                readerPreferences.migrateEnabledGlobalAppearanceToStandardIfNeeded(using: appearance)
            }
            .task(id: bookAppearanceScope) {
                readerPreferences.bindBookAppearance(to: bookAppearanceScope)
                readerPreferences.migrateEnabledGlobalAppearanceToStandardIfNeeded(using: appearance)
            }
            .onChangeCompat(of: readerSystemColorScheme) { _ in
                readerPreferences.clearSessionAppearanceOverride()
            }
    }

    private var effectiveReaderColorScheme: ColorScheme? {
        readerPreferences.sessionAppearanceOverride
            ?? readerSystemColorScheme
            ?? ReaderSystemAppearanceResolver.currentDisplayColorScheme()
    }

    private var bookAppearanceScope: ReaderBookAppearanceScope {
        .init(bookID: ReaderBookAppearanceScope.onlineBookID(viewModel.bookID), systemIsDark: effectiveReaderColorScheme == .dark)
    }

    private var readerCanvas: some View {
        ZStack {
            readerBackgroundColor
                .ignoresSafeArea()
            ReaderThemeTextureView(theme: readerTheme)
                .ignoresSafeArea()

            AnyView(readerBody)
                .zIndex(0)
                .overlay(alignment: .top) {
                    if catalogJumpTitle == nil && !isAwaitingFirstPageRender && (viewModel.isLoading || scrollEdgeLoad != nil) && viewModel.content != nil && barsHidden && activePanel == nil && renderedPanel == nil {
                        readerInlineLoadingOverlay
                    }
                }

            if !barsHidden && activePanel == nil && blockingIssue == nil && catalogJumpPhase == nil {
                TextReaderChromeSurface(
                    allowsRightSwipeExit: canHandleChromeExitSwipe,
                    onHideChrome: closeChrome,
                    onSwipeHintChange: updateSwipeGestureHint,
                    onExitReader: handleChromeRightSwipeExit
                )
                .transition(.opacity)
                .zIndex(1)
            }

            AnyView(readerChrome)
                .zIndex(20)

            if shouldShowCompactStatus {
                compactStatusOverlay
                    .zIndex(3)
            }

            if barsHidden && activePanel == nil && blockingIssue == nil {
                ReaderAutoReadControls(session: autoReadSession, onStart: startAutoRead)
                    .padding(.bottom, dynamicFooterClearance)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .zIndex(5)
            }

            // 听书期间（含暂停）底部一直有“原进度 | 从本页听”，和番茄小说一致；
            // 自由翻看时点“原进度”回到朗读位置并恢复跟随。
            if readAloudSession.isMiniPillVisible,
               readAloudSession.readAloudBookID == viewModel.bookID,
               activePanel == nil {
                returnToSpeechButton
                    .zIndex(4)
            }

            if let choice = readAloudPositionChoice {
                ReadAloudPositionChoiceCard(
                    choice: choice,
                    onResume: {
                        readAloudPositionChoice = nil
                        if choice.resumesPausedSession { readAloudSession.resume() }
                        else { startReadAloudResume(with: choice.resume) }
                    },
                    onFromReading: {
                        readAloudPositionChoice = nil
                        startReadAloudFromCurrentLocation()
                    },
                    onCancel: { readAloudPositionChoice = nil }
                )
                .zIndex(45)
                .transition(.opacity)
            }

            if let bannerIssue {
                bannerIssueOverlay(issue: bannerIssue)
                    .zIndex(4)
            }

            if shouldShowTutorialNudge {
                tutorialNudgeOverlay
                    .zIndex(5)
            }

            Group {
                let showsJumpLayer = catalogJumpPhase != nil
                    && (activePanel == nil || (renderedPanel == .sourceSwitch && isSwitchingSourceFromCatalogJump))
                if let jumpPhase = catalogJumpPhase, showsJumpLayer {
                    let failureIssue = catalogJumpFailureIssue
                    let recoveryActions = ReaderCatalogJumpRecoveryPolicy.actions(
                        for: failureIssue,
                        canSwitchSource: canOfferCatalogJumpSourceSwitch
                    )
                    let actionDescriptors = catalogJumpFailureActionDescriptors(for: recoveryActions)
                    ReaderCatalogJumpLoadingPage(
                        phase: jumpPhase,
                        theme: readerTheme,
                        textColor: readerSubTextColor,
                        backgroundColor: readerBackgroundColor,
                        failureIssue: failureIssue,
                        recoveryActions: recoveryActions,
                        failureActionDescriptors: actionDescriptors,
                        hidesFailureCard: renderedPanel == .sourceSwitch && isSwitchingSourceFromCatalogJump,
                        onCancel: cancelCatalogJumpByUser,
                        onAction: handleCatalogJumpIssueAction
                    )
                    // 铺上时立即不透明（目录正在其上退场），首帧真正落页后再按约 130 ms 淡出。
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                }
            }
            .animation(
                reduceMotion ? .easeOut(duration: 0.08) : .easeOut(duration: 0.13),
                value: catalogJumpPhase != nil
                    && (activePanel == nil || (renderedPanel == .sourceSwitch && isSwitchingSourceFromCatalogJump))
            )
            .zIndex(6)

            let showsPanelBackdrop = renderedPanel != nil && renderedPanel != .catalog
            let isFloatingTopPopover = renderedPanel == .tools && usesTopToolsPopover
            Group {
                if let panel = renderedPanel, showsPanelBackdrop {
                    ReaderDimmedBackdrop(
                        isVisible: isRenderedPanelVisible,
                        opacity: readerBackdropOpacity(for: panel),
                        onTap: closeActivePanel
                    )
                }
            }
            .animation(readerChromeAnimation, value: showsPanelBackdrop && isRenderedPanelVisible)
            .zIndex(renderedPanel == .tutorial || isFloatingTopPopover ? 22 : 7)

            if let renderedPanel {
                activePanelOverlay
                    .zIndex(renderedPanel == .catalog || renderedPanel == .tutorial || isFloatingTopPopover ? 25 : 8)
            }

            // 错误页上点「换源 / 目录」会打开面板；面板打开期间或目录跳转等待/失败页在场时让出整屏错误页，
            // 否则面板或等待页被压在错误页下面，看起来点了没反应。
            if let blockingIssue, renderedPanel == nil, catalogJumpPhase == nil {
                blockingIssueOverlay(issue: blockingIssue)
                    .zIndex(30)
            }

            if let cacheToast = uiStore.cacheToast {
                toastOverlay(message: cacheToast)
                    .zIndex(40)
            }

            ReaderSwipeGestureHintOverlay(
                hint: swipeGestureFeedback.hint,
                context: currentSwipeActionContext,
                topInset: readerSafeAreaTopInset,
                isDarkTheme: readerTheme.isDark,
                onThresholdHaptic: {
                    swipeGestureFeedback.recordThresholdHaptic()
                }
            )
            .zIndex(45)

            if viewModel.isSwitchingSource {
                sourceSwitchProgressOverlay
                    .zIndex(50)
            }

            if isPreparingReaderExport {
                exportProgressOverlay
                    .zIndex(51)
            }

        }
    }

    private var readerSheets: some View {
        // Break the large SwiftUI type chain at stable boundaries. Instantiating
        // the original nested type exhausted the device's main-thread stack.
        AnyView(readerCanvas)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .readerSafeAreaObservation(insets: $viewportSafeAreaInsets, hasMeasured: $hasMeasuredViewport, stabilizesChanges: AppSkinBehavior.active.readerStabilizesSafeArea)
        .sheet(isPresented: $showsBookSearch, onDismiss: { bookSearchInitialQuery = "" }) {
            ReaderBookSearchSheet(requests: { try await viewModel.completeBookRequests() }, searchChapter: { request, term in
                let body = try await fetchReaderChapter(request).readerDisplayableText
                return ReaderBookSearchMatch.make(chapter: request.chapter, in: body, for: term)
            }, onSelect: { match in
                showsBookSearch = false
                jumpFromCatalogOverlay(match.chapter)
            }, initialQuery: bookSearchInitialQuery)
            .id("\(viewModel.bookID)|\(bookSearchInitialQuery)")
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(item: $selectionFilterDraft) { draft in
            ReaderFilterRuleEditorSheet(
                initialRule: nil,
                currentBook: viewModel.readerFilterBookScope,
                prefilledPattern: draft.pattern,
                defaultToCurrentBook: true
            ) { rule in
                let saved = ReaderContentFilterStore.shared.update { config in
                    config.rules.insert(rule, at: 0)
                }
                if saved {
                    Task {
                        _ = await applyContentFilterPreservingAnchor()
                        await showToast("已添加净化规则")
                    }
                } else {
                    Task { await showToast("规则数量已达上限") }
                }
            }
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(item: $exportPrompt, onDismiss: continueExportAfterPrompt) { prompt in
            Group {
                switch prompt {
                case .scope(let format):
                    ReaderExportScopeSheet(
                        onSelect: { chooseExportAction(.start(format, currentOnly: $0)) },
                        onCancel: { exportPrompt = nil }
                    )
                case .recovery(let recovery):
                    ReaderExportRecoverySheet(
                        batch: recovery.batch,
                        onRetry: { chooseExportAction(.retry(recovery)) },
                        onExportPartial: { chooseExportAction(.partial(recovery)) },
                        onCancel: { exportPrompt = nil }
                    )
                }
            }
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $confirmsRemainingCache) {
            ReaderActionChoiceSheet(
                title: "缓存剩余章节",
                message: "先读取完整目录，再缓存当前阅读位置之后的章节。已缓存的章节会跳过。",
                options: [
                    ReaderActionChoiceOption(
                        id: "startCache",
                        title: "开始缓存",
                        systemImage: "arrow.down.circle",
                        action: {
                            confirmsRemainingCache = false
                            cacheUpcomingChapters(limit: nil)
                        }
                    )
                ],
                onCancel: { confirmsRemainingCache = false }
            )
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $showsBookFanjianDialog) {
            let selectedMode = ChineseConversionMode(rawValue: viewModel.bookExtra?.fanjianMode ?? -1) ?? .followGlobal
            let globalTitle = ReaderChineseConversionMode(rawValue: fanjianMode)?.title ?? String(localized: "保持原文")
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
                            showsBookFanjianDialog = false
                            Task { await viewModel.setBookFanjianMode(mode == .followGlobal ? nil : mode.rawValue) }
                        }
                    )
                },
                onCancel: { showsBookFanjianDialog = false }
            )
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $showsCacheFailures) {
            if let failures = chapterCacheReport?.failures {
                ReaderChapterCacheFailuresSheet(failures: failures)
                    .preferredColorScheme(readerPreferredColorScheme)
            }
        }
        .sheet(item: $appearanceManagerMode) { mode in
            ReaderAppearanceManager(fontName: preferenceBinding(\.fontName), preferences: readerPreferences,
                                    isDark: readerTheme.isDark, mode: mode)
                .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $showsReviewSources) {
            ReaderReviewSourcesSheet(viewModel: viewModel, currentTitle: currentTitleReviews) {
                showsReviewSources = false
                openReviewsPanel()
            }
                .id(visibleChapterID)
                .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(item: $paragraphSelection) { selection in
            ReaderParagraphReviewSheet(selection: selection)
                .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $showsBookReviews) {
            if let bookReviewContext {
                XBSBookReviewSheet(context: bookReviewContext, detailURL: viewModel.readerActionBookURL,
                                   book: viewModel.readerBookReviewMetadata, title: viewModel.bookTitle)
                    .preferredColorScheme(readerPreferredColorScheme)
            }
        }
        .sheet(item: $bookDetailPresentation) { item in
            CompatibleNavigationRoot {
                BookDetailView(
                    viewModel: BookDetailViewModel(
                        item: item,
                        searchBooksUseCase: container.searchBooksUseCase,
                        fetchBookDetailUseCase: container.fetchBookDetailUseCase,
                        fetchChapterListUseCase: container.fetchChapterListUseCase,
                        fetchChapterContentUseCase: container.fetchChapterContentUseCase,
                        saveReadingProgressUseCase: container.saveReadingProgressUseCase,
                        progressRepository: container.progressRepository,
                        bookExtraRepository: container.bookExtraRepository,
                        removeBookFromBookshelfUseCase: container.removeBookFromBookshelfUseCase,
                        sourceRepository: container.sourceRepository,
                        switchBookSourceUseCase: container.switchBookSourceUseCase,
                        commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase,
                        preferredBookID: viewModel.bookID,
                        appLogger: container.logger,
                        comicProgressRepository: container.comicReadingProgressRepository
                    ),
                    allowsRootFullScreenBack: true,
                    presentsReadersFullScreen: true,
                    onResumeReading: { chapter in
                        bookDetailPresentation = nil
                        if let chapter {
                            jumpFromCatalogOverlay(chapter)
                        }
                    }
                )
            }
            .appContainerEnvironment(container)
            .environmentObject(authCoordinator)
        }
        .listeningSetup($listeningRequest)
        .sheet(isPresented: $isShowingTTSConfigSheet) {
            CompatibleNavigationRoot {
                TTSConfigSettingsView()
            }
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(item: $consentGate.pendingProfile, onDismiss: { consentGate.presentationDidDismiss() }) { profile in
            CloudTTSConsentView(profile: profile) {
                consentGate.approve()
                ttsProfileStore.selectProfile(profile)
            }
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $showsContentFilter, onDismiss: reloadContentAfterFilterEdit) {
            ReaderContentFilterView(bookScope: viewModel.readerFilterBookScope)
                .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $showsTapZoneEditor) {
            ReaderTapZoneEditor(
                onBackToInteraction: {
                    showsTapZoneEditor = false
                    openPanel(.interaction)
                }
            )
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(isPresented: $showsSelectionMenuEditor) {
            CompatibleNavigationRoot {
                ReaderSelectionMenuEditorView(
                    showsDoneButton: true,
                    onBackToInteraction: {
                        showsSelectionMenuEditor = false
                        openPanel(.interaction)
                    }
                )
            }
        }
        .sheet(item: $annotationController.activeNoteDraft) { draft in
            ReaderNoteEditorSheet(
                draft: draft,
                onSave: { updated in
                    await annotationController.saveDraft(
                        updated,
                        repository: container.bookAnnotationRepository,
                        onToast: { msg in Task { await showToast(msg) } }
                    )
                },
                onDelete: { id in
                    Task {
                        await annotationController.delete(
                            id: id,
                            bookID: viewModel.bookID,
                            repository: container.bookAnnotationRepository,
                            onToast: { msg in Task { await showToast(msg) } }
                        )
                    }
                }
            )
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .sheet(item: $annotationController.activeSharePayload) { payload in
            ReaderQuoteShareSheet(payload: payload) {
                Task { await showToast("已复制") }
            }
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .hidesNavigationBarCompat(allowsBackGesture: false)
        .readerScopedColorScheme(readerPreferredColorScheme)
        .readerSystemStatusBar(
            isExiting: didRequestReaderExit,
            followsSystemAppearance: autoDarkMode,
            menuVisible: isReaderChromeVisible,
            backgroundColor: isReaderChromeVisible ? ReadingChromeStyle.background : readerBackgroundColor,
            resolvedColorScheme: readerPreferredColorScheme
        )
        .readerPersistentOverlaysHidden(autoHideHomeIndicator && barsHidden)
    }

    private var readerLifecycle: some View {
        AnyView(readerSheets)
        .task(id: viewModel.bookID) {
            await annotationController.load(bookID: viewModel.bookID, repository: container.bookAnnotationRepository)
        }
        .task(id: readerTextUpdateKey) {
            await runReaderLifecycleTask()
        }
        .task(id: paragraphRequestID) {
            await loadParagraphReviews()
        }
        .task(id: pageWindowConversionKey) {
            await updateConvertedPageWindowCandidates()
        }
        .onDisappear {
            // 全屏排版编辑器弹出时会触发底层阅读页的 onDisappear，此时暂停计时但不终止阅读态或取消任务（自动阅读已在 openTypographyEditor 中暂停）。
            guard typographyEditorSession == nil else {
                readingSession.pause()
                return
            }
            isReaderVisible = false
            container.downloadManagement.setReader(downloadPresenceToken, bookID: nil, kind: .novel)
            viewModel.invalidateActualReadingSession()
            autoReadSession.end()
            wallpaperActionTask?.cancel()
            exportTask?.cancel()
            chapterCacheTask?.cancel()
            exportFollowUp = nil
            exportPrompt = nil
            logReaderEvent("disappear flushProgress+cancelPrefetch page=\(currentPage + 1)/\(max(totalPages, 1))")
            dismissRecap()
            readingSession.end()
            scrollRuntime.pageWindowRecenterTask?.cancel()
            scrollRuntime.pageWindowRecenterTask = nil
            scrollEdgeLoad?.task.cancel()
            scrollEdgeLoad = nil
            toastTask?.cancel()
            toastTask = nil
            cancelCatalogJump()
            pendingCatalogJumpSourceSwitch = nil
            catalogSession.invalidate()
            isCatalogInteractiveDismissing = false
            textNavigation.cancel()
            pendingInPlaceAnchor = nil
            pendingBookmarkJump = nil
            pendingBookmarkShouldMaterialize = true
            pendingEdgeRecenter = nil
            sourceSwitchTask?.cancel()
            sourceSwitchTask = nil
            sourceSearchLaunchTask?.cancel()
            sourceSearchLaunchTask = nil
            isPreparingSourceSwitchSearch = false
            sourceSwitchingSourceID = nil
            speechFollowTask?.cancel()
            speechFollowTask = nil
            speechFollowTargetChapterIndex = nil
            updateSourceToastScope(nil)
            // PR-D：全局听书不再随页面消失停止；终止权只属于用户主动关闭/播完/数据失效
            flushVisibleProgressInBackground(reason: "disappear", notifyBookshelf: true)
            viewModel.stopAutoSave()
            brightnessController.deactivate()
            #if canImport(UIKit)
            UIDevice.current.isBatteryMonitoringEnabled = false
            #endif
        }
        .readerAutoReadLifecycle(
            session: autoReadSession,
            keepScreenOn: keepScreenOn,
            keepScreenOnMinutes: keepScreenOnMinutes,
            turnPageType: readerPreferences.turnPageType,
            isSuspended: typographyEditorSession != nil
        )
        .readerOnChange(of: viewModel.bookID) { newBookID in
            hasRenderedFirstPage = false
            hasAttemptedInitialLoad = viewModel.content != nil
            scrollEdgeLoad?.task.cancel()
            scrollEdgeLoad = nil
            pendingInPlaceAnchor = nil
            clearChapterCacheBatch()
            let oldBookID = readAloudTrackedBookID ?? ""
            readerPreferences.inheritDialogueHighlight(from: oldBookID, to: newBookID)
            if !oldBookID.isEmpty {
                readerPreferences.inheritBookAppearance(from: ReaderBookAppearanceScope.onlineBookID(oldBookID),
                                                        to: ReaderBookAppearanceScope.onlineBookID(newBookID))
            }
            readAloudTrackedBookID = newBookID
            bookmarks = []
            bookmarksLoaded = false
            syncBookmarkState()
            container.downloadManagement.setReader(downloadPresenceToken, bookID: newBookID, kind: .novel)
            migrateReadAloudAfterBookChange(from: oldBookID, to: newBookID)
            // 阅读统计 PR2：同一页面内换到另一本书（非换源），由协调器收尾旧书并按新书就绪状态重新计时。
            syncOnlineReadingSession()
        }
        .readerOnChange(of: viewModel.contentRevision) { newRevision in
            guard lastAppliedChapterIdentity.bookID == viewModel.bookID,
                  lastAppliedChapterIdentity.chapterID == viewModel.currentChapter.id else { return }
            lastAppliedChapterIdentity = AppliedChapterIdentity(
                bookID: viewModel.bookID,
                chapterID: viewModel.currentChapter.id,
                sourceID: viewModel.currentChapter.sourceID,
                url: viewModel.currentChapter.url,
                contentRevision: newRevision
            )
        }
        .readerOnChange(of: viewModel.currentChapter.id) { newChapterID in
            let previous = lastAppliedChapterIdentity
            lastAppliedChapterIdentity = AppliedChapterIdentity(
                bookID: viewModel.bookID,
                chapterID: newChapterID,
                sourceID: viewModel.currentChapter.sourceID,
                url: viewModel.currentChapter.url,
                contentRevision: viewModel.contentRevision
            )
            let isSameChapterReconciliation = viewModel.content != nil
                && previous.bookID == viewModel.bookID
                && previous.chapterID != newChapterID
                && previous.contentRevision == viewModel.contentRevision
                && previous.sourceID == viewModel.currentChapter.sourceID
                && chapterURLMatches(previous.url, viewModel.currentChapter.url)
            if isSameChapterReconciliation {
                // 后台目录对齐只补全了同一章的身份元数据（如旧缓存与新目录 bookUrl 差异），
                // 原地同步显示键与上下文，避免卸载 ReaderRendererHost 或清空页码导致闪屏。
                let expectedSuffix = "|\(viewModel.contentRevision)|\(effectiveFanjianMode)"
                if readerDisplayKey.hasSuffix(expectedSuffix) {
                    readerDisplayKey = readerTextUpdateKey
                }
                if currentPageLocationChapterID == previous.chapterID {
                    currentPageLocationChapterID = newChapterID
                }
                if let visible = visibleChapterContext, visible.chapterID == previous.chapterID {
                    visibleChapterContext = ReaderVisibleChapterContext(
                        chapterID: newChapterID,
                        chapterURL: viewModel.currentChapter.url,
                        chapterTitle: viewModel.currentChapter.title,
                        chapterIndex: viewModel.chapterIndex,
                        sourceID: viewModel.currentChapter.sourceID
                    )
                }
                syncBookmarkState()
                return
            }
            logReaderEvent("chapterChanged title=\(viewModel.currentChapter.title) index=\(viewModel.chapterIndex)")
            logReaderEvent("chapterChanged resetPageState")
            if let request = textNavigation.pending, request.chapterID != viewModel.currentChapter.id {
                textNavigation.cancel()
            }
            if let bookmark = pendingBookmarkJump,
               normalizedChapterURLMatchText(bookmark.chapterURL) != normalizedChapterURLMatchText(viewModel.currentChapter.url) {
                pendingBookmarkJump = nil
                pendingBookmarkShouldMaterialize = true
            }
            resetReaderPageStateForChapter()
            pendingInPlaceAnchor = nil
            scrollRuntime.progressCommitGate.resetForChapterSwitch()
            currentPageLocation = .initial
            visibleChapterContext = nil
            pendingEdgeRecenter = nil
            scrollEdgeLoad?.task.cancel()
            scrollEdgeLoad = nil
            scrollRuntime.lastVisiblePageSelectionKey = ""
            if currentBookmarkPageRangeSnapshot.chapterURL != normalizedChapterURLMatchText(viewModel.currentChapter.url) {
                currentBookmarkPageRangeSnapshot = ReaderBookmarkPageLayout(chapterURL: "", pageRanges: [])
            }
            syncBookmarkState()
            showTutorialNudge = false
        }
        .readerOnChange(of: effectiveFanjianMode) { _ in
            captureInPlaceAnchorForCurrentChapter()
        }
        // 书签按「页首内容偏移」定位：章节、页码或页内容区间一变，右上角图标就重新判断「添加 / 取消」。
        .readerOnChange(of: ReaderBookmarkAnchor(
            chapterID: visibleChapterID,
            chapterURL: currentVisibleChapterContext.chapterURL,
            page: currentPage,
            pageStart: currentBookmarkPageRange?.location ?? -1,
            pageEnd: currentBookmarkPageRange?.endLocation ?? -1
        )) { _ in
            syncBookmarkState()
        }
        .readerOnChange(of: readAloudSession.activeSpeechPosition) { position in
            handleReadAloudSpeechPositionChange(position)
        }
        .readerOnChange(of: ReaderPageState(page: currentPage, total: totalPages)) { _ in
            logReaderPageEvent("pageState page=\(currentPage + 1)/\(max(totalPages, 1)) textOffset=\(currentPageLocation.textOffset) fontSize=\(Int(fontSize)) lineSpacing=\(Int(lineSpacing))")
        }
        .readerOnChange(of: scenePhase) { phase in
            brightnessController.handleScenePhaseChange(phase)
            syncOnlineReadingSession(phase: phase)
            if phase == .active {
                viewModel.resumeAutomaticChapterWork()
                return
            }
            if phase == .background {
                viewModel.cancelAlternativeSourceSearch()
                sourceSwitchCancellationMessage = "已暂停换源，请返回后重新选择书源"
                sourceSwitchTask?.cancel()
            }
            guard phase == .inactive || phase == .background else { return }
            logReaderEvent("scenePhase=\(phase.readerLogName) flushProgress+pausePrefetch page=\(currentPage + 1)/\(max(totalPages, 1))")
            viewModel.pauseAutomaticChapterWorkForBackground()
            flushVisibleProgressInBackground(reason: "scenePhase", protectInBackground: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            readingSession.pause()
        }
        .readerOnChange(of: isCurrentContentReadyForReadingSession) { _ in
            syncOnlineReadingSession()
        }
        .readerOnChange(of: blockingIssue != nil) { _ in
            syncOnlineReadingSession()
        }
        .readerOnChange(of: typographyEditorSession != nil) { _ in
            syncOnlineReadingSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            viewModel.handleChapterCacheMemoryPressure()
        }
        .onReceive(thermalStateChanges) { _ in
            guard scenePhase == .active else { return }
            viewModel.handleEnergyPolicyChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            guard scenePhase == .active else { return }
            viewModel.handleEnergyPolicyChange()
        }
        .readerOnChange(of: viewModel.content != nil) { hasContent in
            logReaderEvent("contentReady=\(hasContent) length=\(viewModel.content?.cleanContent.count ?? 0)")
            if hasContent {
                viewModel.openingTrace?.mark("contentViewReady")
            }
        }
        .readerOnChange(of: readerContentLogKey) { _ in
            guard let content = viewModel.content else { return }
            logReaderEvent(
                "contentApplied title=\(viewModel.currentChapter.title) length=\(content.cleanContent.count) finalURL=\(content.finalURL ?? "nil")"
            )
        }
        .readerOnChange(of: viewModel.isLoading) { isLoading in
            logReaderEvent("loading=\(isLoading)")
        }
        .readerOnChange(of: viewModel.issue?.id) { _ in
            guard let issue = viewModel.issue else { return }
            logReaderEvent(
                "issue title=\(issue.title) context=\(issue.context.rawValue) failedURL=\(issue.failedChapterURL ?? "nil") category=\(issue.errorCategory ?? "nil") message=\(issue.underlyingMessage)"
            )
        }
        .onAppear {
            ReaderLongPressSelectionPreference.migrateLegacyTrialKeyIfNeeded()
            didRequestReaderExit = false
            #if canImport(UIKit)
            UIDevice.current.isBatteryMonitoringEnabled = true
            #endif
            refreshBatteryInfo()
            brightnessController.activate(scenePhase: scenePhase)
            syncBookmarkState()
            viewModel.startAutoSave(intervalSeconds: 30)
            isReaderVisible = true
            container.downloadManagement.setReader(downloadPresenceToken, bookID: viewModel.bookID, kind: .novel)
            viewModel.activateActualReadingSessionIfNeeded()
            syncOnlineReadingSession()
            if readAloudTrackedBookID == nil { readAloudTrackedBookID = viewModel.bookID }
            Task {
                await ReaderChapterPageCache.shared.removeAllExcept(bookID: viewModel.bookID)
                await refreshReadAloudResume()
            }
        }
        .task(id: viewModel.bookID) {
            await refreshReadAloudResume()
        }
        // 听书进度在后台推进/暂停/停止后，展示缓存（“继续听 · 第 N 章”）要跟着数据库走，
        // 否则标签是旧章节，点下去播的却是最新记录。先等在途保存落盘再读。
        .readerOnChange(of: readAloudSession.isPlaying) { _ in
            Task {
                await readAloudSession.flushReadAloudProgress()
                await refreshReadAloudResume()
            }
        }
        .readerOnChange(of: readAloudSession.currentChapterIndex) { _ in
            Task {
                await readAloudSession.flushReadAloudProgress()
                await refreshReadAloudResume()
            }
        }
        .task(id: viewModel.currentChapter.sourceID) {
            await refreshReaderSourceContext()
        }
    }

    private var readerDialogs: some View {
        AnyView(readerLifecycle)
        .alert(
            "书源书籍已存在",
            isPresented: Binding(
                get: { viewModel.sourceSwitchConflict != nil },
                set: { if !$0 { viewModel.dismissSourceSwitchConflict() } }
            ),
            presenting: viewModel.sourceSwitchConflict
        ) { conflict in
            Button("打开现有书籍") {
                Task {
                    let opened = await viewModel.openExistingTargetBook(conflict)
                    if opened {
                        handleCatalogJumpSourceSwitchCompleted(toastMessage: "已打开已有书籍")
                    }
                }
            }
            Button("覆盖现有书籍", role: .destructive) {
                Task {
                    do {
                        let message = try await viewModel.forceSwitchToSource(conflict)
                        handleCatalogJumpSourceSwitchCompleted(toastMessage: message)
                    } catch {
                        await showToast("覆盖失败：\(error.localizedDescription)")
                    }
                }
            }
            Button("取消", role: .cancel) {
                viewModel.dismissSourceSwitchConflict()
            }
        } message: { conflict in
            let progressInfo = conflict.existingChapterTitle != nil ? "（已读至：\(conflict.existingChapterTitle!)）" : ""
            Text("书架中已存在该书源的《\(conflict.bookTitle)》\(progressInfo)。请选择直接打开已有书籍，或使用当前进度覆盖它。")
        }
        .alert("加入书架失败", isPresented: Binding(
            get: { bookshelfSaveError != nil },
            set: { if !$0 { bookshelfSaveError = nil } }
        )) {
            Button("知道了", role: .cancel) { bookshelfSaveError = nil }
        } message: { Text(bookshelfSaveError ?? "请稍后重试。") }
        .sheet(item: $pendingPaymentPayload, onDismiss: runDeferredPaymentAction) { payload in
            ReaderActionChoiceSheet(
                title: "确认购买或解锁",
                message: paymentConfirmationMessage(for: payload),
                options: paymentConfirmationOptions(for: payload),
                onCancel: { pendingPaymentPayload = nil }
            )
            .preferredColorScheme(readerPreferredColorScheme)
        }
        .fileExporter(
            isPresented: $isReaderExporterPresented,
            document: readerExportDocument,
            contentType: readerExportDocument?.contentType ?? .plainText,
            defaultFilename: readerExportDocument?.suggestedFilename ?? "reader-export.txt"
        ) { result in
            switch result {
            case .success:
                Task { await showToast("导出完成") }
            case .failure(let error):
                let nsError = error as NSError
                let isCancelled = (error as? CocoaError)?.code == .userCancelled
                    || (nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError)
                if !isCancelled {
                    Task { await showToast("导出失败：\(error.localizedDescription)") }
                }
            }
            readerExportDocument = nil
        }
        .onChangeCompat(of: isReaderExporterPresented) { presented in
            if !presented {
                readerExportDocument = nil
            }
        }
        .sheet(isPresented: Binding(get: { recapState != nil }, set: { if !$0 { dismissRecap() } })) {
            if let state = recapState {
                ReaderRecapSheet(bookTitle: viewModel.bookTitle, presentation: state, onDismiss: dismissRecap)
                    .preferredColorScheme(readerPreferredColorScheme)
            }
        }
        .background {
            TimelineView(.everyMinute) { context in
                Color.clear
                    .onChangeCompat(of: context.date) { date in
                        clockTick = date
                        refreshBatteryInfo()
                    }
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            clockTick = Date()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)) { _ in
            refreshBatteryInfo()
        }
        #if canImport(UIKit)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            flushReaderProgressForLifecycle(reason: "willResignActive")
        }
        #endif
        .hidesTabBarOnPush()
        .pageLifecycleLog("ReaderView") {
            "bookID=\(viewModel.bookID) chapterIndex=\(viewModel.chapterIndex) page=\(currentPage + 1)/\(max(totalPages, 1)) loading=\(viewModel.isLoading)"
        }
    }

    private var rendererInitialPage: Int {
        ReaderPageRestoreResolver.initialPage(
            chapterID: viewModel.currentChapter.id,
            pendingAdjacentChapterID: nil,
            pendingAdjacentPage: nil,
            currentPageLocationChapterID: currentPageLocationChapterID,
            currentPage: currentPage,
            totalPages: totalPages,
            savedOffset: viewModel.initialOffset
        )
    }

    private var rendererInitialTextOffset: Int {
        // 跨章时先用目标正文校正书签，再把坐标交给首次排版，和划线共用恢复路径。
        if let jump = textNavigation.pending, jump.chapterID == viewModel.currentChapter.id,
           readerDisplayKey == readerTextUpdateKey {
            return jump.resolvedOffset(in: readerDisplayText)
        }
        return ReaderPageRestoreResolver.initialTextOffset(
            chapterID: viewModel.currentChapter.id,
            pendingAdjacentChapterID: textNavigation.pending?.chapterID,
            pendingAdjacentTextOffset: textNavigation.pending?.offset,
            currentPageLocationChapterID: currentPageLocationChapterID,
            currentTextOffset: currentPageLocation.textOffset,
            savedTextOffset: viewModel.initialTextOffset
        )
    }

    private var readerSpeechPosition: ReadAloudSpeechPosition? {
        speechPositionInCurrentCatalog(readAloudSession.activeSpeechPosition)
    }

    private func speechPositionInCurrentCatalog(_ position: ReadAloudSpeechPosition?) -> ReadAloudSpeechPosition? {
        guard let position,
              position.bookID == viewModel.bookID else { return nil }
        if !position.sourceID.isEmpty,
           !viewModel.currentChapter.sourceID.isEmpty,
           position.sourceID != viewModel.currentChapter.sourceID {
            return nil
        }
        return position.relocated(in: viewModel.catalogSnapshot)
    }

    #if DEBUG
    @ViewBuilder private var scrollTestProbe: some View {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-ui-testing"), arguments.contains("-ui-test-reading-fixture"),
           arguments.contains("-ui-test-scroll-stability-fixture") {
            // ScrollRuntimeState 是引用类型，同一切片内滚动不会触发外层 body 更新。
            // 每个采样周期重新读取确认位置，避免用旧位置检查最新存档。
            TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                if let position = scrollRuntime.progressCommitGate.confirmedSelection {
                    let active = position.isActivelyScrolling || scrollRuntime.progressCommitGate.isRestoringClampedPosition
                    let chapter = ReaderContentFingerprint.make(for: position.chapterID)
                    let offset = position.location.textOffset
                    let saved = viewModel.isScrollProbeSaved(chapterID: position.chapterID, page: position.pageIndex, offset: offset)
                    Color.clear.frame(width: 2, height: 2)
                        .accessibilityElement(children: .ignore)
                        .accessibilityIdentifier("reader.scroll.position")
                        .accessibilityLabel("阅读位置")
                        .accessibilityValue("\(chapter)|\(position.pageIndex)|\(offset)|\(active ? "active" : (saved ? "saved" : "pending"))")
                        .allowsHitTesting(false)
                }
            }
        }
    }
    #endif

    private func resolvedInitialOnlineSublineRestore(contentRevision: String) -> (lineOffsetFraction: Double?, chapterHeaderOffset: Double?) {
        guard readerPreferences.turnPageType == 3,
              textNavigation.pending == nil,
              !pendingJumpToLastPage,
              currentPageLocationChapterID == nil,
              let saved = viewModel.restoredSublinePosition else {
            return (nil, nil)
        }
        let width = currentReaderScreenSize().width
        guard width > 0 else { return (nil, nil) }
        return saved.resolved(
            matching: readerPreferences.scrollSublineLayoutSignature(
                fontName: readerFontName,
                screenWidth: width,
                contentRevision: contentRevision
            )
        )
    }

    private var readerBody: some View {
        Group {
            if let content = viewModel.content {
                if isDisplayedContentReady(for: content) {
                    let renderedOffset = rendererInitialTextOffset
                    let renderedRevision = textNavigation.revision
                    let renderedChapterID = viewModel.currentChapter.id
                    let displayRevision = ReaderScreenRevision.displayed(viewModel.contentRevision, mode: effectiveFanjianMode)
                    let sublineRestore = resolvedInitialOnlineSublineRestore(contentRevision: displayRevision)
                    let shouldRestoreOffset = textNavigation.pending?.chapterID == viewModel.currentChapter.id
                        || (readerPreferences.turnPageType == 3
                            && !pendingJumpToLastPage
                            && currentPageLocationChapterID == nil
                            && (renderedOffset > 0 || sublineRestore.lineOffsetFraction != nil || sublineRestore.chapterHeaderOffset != nil))
                    ReaderRendererHost(
                        bookID: viewModel.bookID,
                        environment: container.environment,
                        chapterID: viewModel.currentChapter.id,
                        chapterIndex: viewModel.chapterIndex,
                        chapterURL: viewModel.currentChapter.url,
                        chapterSourceID: viewModel.currentChapter.sourceID,
                        bookTitle: ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode),
                        chapterTitle: ChineseConverter.convert(viewModel.currentChapter.title, mode: effectiveFanjianMode),
                        text: displayedContent(from: content),
                        contentRevision: displayRevision,
                        attributedText: displayedAttributedContent(from: content),
                        chapterWindow: viewModel.chapterWindow(around:),
                        adjacentPageCandidates: displayedPageWindowCandidates(),
                        initialPage: rendererInitialPage,
                        initialTextOffset: renderedOffset,
                        jumpToLastPage: pendingJumpToLastPage,
                        gesturesEnabled: readerGesturesEnabled,
                        fontName: readerFontName,
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        alignment: readerAlignment,
                        typography: readerTypography,
                        typesetStyle: readerPreferences.typesetStyle,
                        dialogueHighlight: readerPreferences.effectiveDialogueHighlight(
                            for: viewModel.bookID, allowed: allowsDialogueHighlight),
                        pageTurnAnimationEnabled: readerPreferences.pageTurnAnimationEnabled,
                        followsSystemReduceMotion: readerPreferences.followsSystemReduceMotion,
                        pageInfoVisibility: pageInfoVisibility,
                        pageInfoSnapshot: pageInfoSnapshot,
                        useDoubleColumnOnPad: iPadDoubleCol,
                        horizontalPadding: CGFloat(horizontalPadding),
                        verticalPadding: CGFloat(verticalPadding),
                        topMargin: CGFloat(readerPreferences.topMargin),
                        bottomMargin: CGFloat(readerPreferences.bottomMargin),
                        widgetInsets: widgetInsets,
                        turnPageType: readerPreferences.turnPageType,
                        totalChapterCount: max(viewModel.chapters.count, 1),
                        textColor: readerTextColor,
                        readerBackgroundColor: readerBackgroundColor,
                        currentPage: $currentPage,
                        totalPages: $totalPages,
                        onConsumeJumpToLast: { pendingJumpToLastPage = false },
                        onPageSelectionChange: handleVisiblePageSelection(_:),
                        onPageRangesChange: { chapterURL, ranges in
                            // 分页坐标回传给 `ReaderScreen`：书签跳转与旧书签回填靠它换算页码。
                            let layout = ReaderBookmarkPageLayout(
                                chapterURL: normalizedChapterURLMatchText(chapterURL),
                                pageRanges: ranges
                            )
                            if currentBookmarkPageRangeSnapshot != layout {
                                currentBookmarkPageRangeSnapshot = layout
                            }
                            if textNavigation.pending != nil, renderedChapterID == viewModel.currentChapter.id,
                               layout.chapterURL == normalizedChapterURLMatchText(viewModel.currentChapter.url),
                               readerDisplayKey == readerTextUpdateKey, !readerDisplayText.isEmpty {
                                textNavigation.confirm(chapterID: renderedChapterID, renderedRevision: renderedRevision,
                                                       offset: renderedOffset, ranges: ranges)
                            }
                            applyPendingBookmarkJump()
                        },
                        onPaginationComplete: { pageCount in
                            if !hasRenderedFirstPage {
                                hasRenderedFirstPage = true
                            }
                            logReaderPageEvent("paginationReady totalPages=\(pageCount)")
                            viewModel.openingTrace?.mark("paginationReady", count: pageCount)
                        },
                        isChromeVisible: !barsHidden,
                        onCenterTap: {
                            toggleChrome()
                        },
                        onReachLeadingEdge: { handleChapterEdge(previous: true) },
                        onReachTrailingEdge: { handleChapterEdge(previous: false) },
                        slideLoad: slideLoad,
                        speechPosition: readerSpeechPosition,
                        speechFollowMode: speechFollowMode,
                        onUserPageNavigation: handleUserPageNavigation,
                        restoreTextOffset: shouldRestoreOffset,
                        initialLineOffsetFraction: sublineRestore.lineOffsetFraction,
                        initialHeaderOffset: sublineRestore.chapterHeaderOffset,
                        navigationRevision: textNavigation.revision,
                        mediaHTML: content.cleanContent,
                        contentTitle: ChineseConverter.convert(content.title ?? "", mode: effectiveFanjianMode),
                        onInlineAction: handleReaderInlineAction,
                        paragraphLayers: paragraphLayers,
                        backgroundTheme: readerTheme,
                        viewportInsets: activeWindowSafeAreaInsets,
                        isViewportReady: hasMeasuredViewport,
                        defersAdjacentPagination: readerPreferences.isAdjustingTypography,
                        allowsSwipeUpExit: false,
                        onSwipeUpExit: {},
                        allowsCustomSwipeGestures: allowsCustomReaderSwipeGestures,
                        onCustomSwipeGesture: handleCustomSwipeGesture,
                        onSwipeHintChange: updateSwipeGestureHint,
                        onReadFromSelection: startReadAloudFromSelection,
                        annotations: annotationController.annotations,
                        onSelectionAction: handleReaderSelectionAction,
                        viewportReader: viewportReader,
                        autoReadNavigation: ReaderAutoReadNavigation.online(
                            session: autoReadSession,
                            catalog: { viewModel.catalogSnapshot },
                            nextChapter: viewModel.readableChapterIndex(after:),
                            openChapter: openAutoReadChapter
                        )
                    )
                    .ignoresSafeArea()
                    .accessibilityIdentifier("reader.content")
                    .overlay {
                        if isAwaitingFirstPageRender {
                            readerInitialLoadingView
                        }
                    }
                    #if DEBUG
                    .overlay(alignment: .topLeading) { scrollTestProbe }
                    #endif
                } else if !hasRenderedFirstPage {
                    readerInitialLoadingView
                } else {
                    ProgressView("正在转换文本…")
                        .tint(readerTextColor)
                }
            } else if isAwaitingInitialContent {
                readerInitialLoadingView
            } else {
                Text("暂无正文")
                    .foregroundStyle(readerSubTextColor)
            }
        }
        .foregroundStyle(readerTextColor)
    }

    private var isAwaitingInitialContent: Bool {
        viewModel.content == nil
            && (viewModel.isLoading || (!hasAttemptedInitialLoad && viewModel.issue == nil && viewModel.errorMessage == nil))
    }

    private var isAwaitingFirstPageRender: Bool {
        guard !hasRenderedFirstPage, catalogJumpPhase == nil, blockingIssue == nil,
              let content = viewModel.content,
              isDisplayedContentReady(for: content) else {
            return false
        }
        return !displayedContent(from: content).isEmpty
    }

    private var readerInitialLoadingView: some View {
        VStack(spacing: AppSpacing.large) {
            ProgressView("加载正文中…")
                .tint(readerTextColor)
            Button {
                presentSourceSwitchPanel()
            } label: {
                Text("换源")
                    .appChromeFont(size: 14, weight: .medium)
                    .foregroundStyle(readerTextColor)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .background(
                        Capsule(style: .continuous)
                            .fill(readerTextColor.opacity(0.08))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(readerTextColor.opacity(0.18), lineWidth: 1)
                    )
            }
            .buttonStyle(AppPressableButtonStyle())
            .disabled(viewModel.isSwitchingSource)
            .accessibilityIdentifier("reader.loading.switch_source.button")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    private var readerChrome: some View {
        let topHeight = readerSafeAreaTopInset + ReadingChromeStyle.topBarHeight
        let bottomHeight = readerSafeAreaBottomInset + readerBottomBarLayout.height
        let showsFloatingActions = !barsHidden && activePanel == nil && catalogJumpPhase == nil
        let barsYield = barsHidden || activePanel == .catalog || renderedPanel == .catalog || catalogJumpPhase != nil
        let bottomBarYield = barsYield || usesSingleLayerSettingsDrawer(for: activePanel) || usesSingleLayerSettingsDrawer(for: renderedPanel)
        // Before the first page is rendered there is no visible text or center-tap
        // surface to reveal chrome. Keep a quiet exit on the reading background while loading.
        let isRendererReady = (viewModel.content.map { isDisplayedContentReady(for: $0) } ?? false) && !isAwaitingFirstPageRender
        let showsLoadingExit = barsHidden && activePanel == nil && renderedPanel == nil && blockingIssue == nil
            && catalogJumpPhase == nil && !isRendererReady

        return ZStack {
            topOverlay
                .frame(height: topHeight, alignment: .bottom)
                .readerChromeBarVisibility(!barsYield, hiddenOffset: -topHeight, reduceMotion: reduceMotion, animation: readerChromeAnimation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            if showsLoadingExit {
                Button {
                    exitReader(reason: "loadingBackButton")
                } label: {
                    Image(systemName: "chevron.backward")
                        .appChromeFont(size: 20, weight: .medium)
                        .foregroundStyle(readerTextColor)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")
                .accessibilityIdentifier("reader.loading.back.button")
                .padding(.leading, viewportSafeAreaInsets.leading + 8)
                .padding(.top, readerSafeAreaTopInset + 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            // 左上「?」看翻页区域；随工具栏淡入并从屏边滑入。
            if !readerTutorialNeverShow {
                ReaderFloatingCircleButton(
                    systemImage: "questionmark",
                    accessibilityLabel: "翻页区域说明",
                    action: openTutorialPanel
                )
                .accessibilityIdentifier("reader.floating.help")
                .padding(.leading, viewportSafeAreaInsets.leading + AppSpacing.small)
                .padding(.top, topHeight + 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .offset(x: showsFloatingActions || reduceMotion ? 0 : -60)
                .opacity(showsFloatingActions ? 1 : 0)
                .animation(readerChromeAnimation, value: showsFloatingActions)
                .allowsHitTesting(showsFloatingActions)
                .accessibilityHidden(!showsFloatingActions)
            }

            bottomOverlay
                .frame(height: bottomHeight, alignment: .bottom)
                .readerChromeBarVisibility(!bottomBarYield, hiddenOffset: bottomHeight, reduceMotion: reduceMotion, animation: readerChromeAnimation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .overlay(alignment: .bottomTrailing) {
            // 右下听书/夜间只在阅读菜单可见且没有卡片面板时出现；锚点使用完整底栏常量。
            ReaderFloatingActionColumn(items: readerFloatingActions)
                .padding(.trailing, viewportSafeAreaInsets.trailing + AppSpacing.small)
                .padding(.bottom, bottomHeight + 20)
                .readerFloatingColumnTransition(isVisible: showsFloatingActions, reduceMotion: reduceMotion)
        }
        .ignoresSafeArea()
        // Controls declare their accessibility visibility individually so the
        // loading exit can remain available while the full toolbar is hidden.
    }

    private var readerFloatingActions: [ReaderFloatingActionColumn.Item] {
        var items: [ReaderFloatingActionColumn.Item] = [
            .init(
                id: "listen",
                systemImage: "headphones",
                accessibilityLabel: readAloudSession.isPlaying ? "听书中" : "听书"
            ) {
                chooseListeningMode { startReadAloudDefault(); openPanel(.speech) }
            },
            .init(
                id: "nightMode",
                systemImage: readerTheme.isDark ? "sun.max" : "moon.stars",
                accessibilityLabel: readerTheme.isDark ? "白天模式" : "夜间模式"
            ) {
                toggleReaderNightTheme()
            }
        ]
        if bookReviewContext != nil, !viewModel.readerActionBookURL.isEmpty {
            items.insert(.init(id: "bookReviews", systemImage: "text.bubble", accessibilityLabel: String(localized: "书评")) {
                showsBookReviews = true
            }, at: 1)
        } else if let source = legadoContentSource, source.hasContentCustomButton {
            let title = ShushanLoginProfile.isV6(source)
                ? String(localized: "章评") : String(localized: "书源功能")
            items.insert(.init(id: "chapterReviews", systemImage: "text.bubble", accessibilityLabel: title) {
                openSourceChapterReviews()
            }, at: 1)
        }
        items.insert(.init(id: "paragraphReviews", systemImage: "bubble.left.and.bubble.right", accessibilityLabel: String(localized: "段评来源")) {
            showsReviewSources = true
        }, at: 1)
        return items
    }

    @ViewBuilder
    private var topOverlay: some View {
        let isInk = AppSkinLayout.active.readerBars.isInk
        let bar = ReaderTopBar(
            style: isInk ? .ink : .classic,
            bookTitle: ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode),
            chapterTitle: ChineseConverter.convert(visibleChapterTitle, mode: effectiveFanjianMode),
            isBookmarked: isCurrentPageBookmarked,
            showsBookmark: capabilities.showsBookmarks,
            chapterAccessibilityValue: visibleChapterTitle,
            horizontalInsets: viewportSafeAreaInsets,
            onBack: { exitReader(reason: "backButton") },
            onBookmark: toggleBookmark,
            onMore: { toggleToolsPanel(from: .top) }
        )
        .padding(.top, readerSafeAreaTopInset)
        .frame(height: readerSafeAreaTopInset + ReadingChromeStyle.topBarHeight, alignment: .bottom)

        if isInk {
            bar
                .background(InkChrome.paperBar.ignoresSafeArea(edges: .top))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(InkReader.hairline).frame(height: 0.5)
                }
        } else {
            bar
                .background(readerChromeBackground.ignoresSafeArea(edges: .top))
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.black.opacity(0.55))
                        .frame(height: 1)
                }
        }
    }

    private func exitReader(reason: String, emitHaptic: Bool = true) {
        guard !didRequestReaderExit else { return }
        applyPendingScrollSelectionIfNeeded()
        autoReadSession.end()
        if emitHaptic {
            AppHaptics.light()
        }
        didRequestReaderExit = true
        isReaderVisible = false
        readingSession.end()
        logReaderEvent("exitRequest reason=\(reason)")
        viewModel.cancelReaderLoads()
        // 与返回按钮完全一致：由当前导航宿主退回本阅读页的调用方。
        // 从书架翻书进来的先合上封面再返回；阅读进度保存仍由既有 onDisappear 路径执行。
        if bookCloseAction?() == true { return }
        dismiss()
    }

    private var allowsCustomReaderSwipeGestures: Bool {
        barsHidden && canHandleReaderSwipe
    }

    private var canHandleReaderSwipe: Bool {
        activePanel == nil
            && renderedPanel == nil
            && blockingIssue == nil
            && !viewModel.isLoading
            && !viewModel.isSwitchingSource
            && !isPreparingReaderExport
            && !didRequestReaderExit
    }

    private var canHandleChromeExitSwipe: Bool {
        activePanel == nil
            && renderedPanel == nil
            && blockingIssue == nil
            && !viewModel.isSwitchingSource
            && !isPreparingReaderExport
            && !didRequestReaderExit
    }

    private func handleChromeRightSwipeExit() {
        guard let decision = swipeGestureFeedback.resolveChromeRightSwipeExit(
            isAllowed: !barsHidden && canHandleChromeExitSwipe
        ) else { return }
        exitReader(reason: "chromeRightSwipe", emitHaptic: decision.shouldEmitHaptic)
    }

    private var currentSwipeActionContext: ReaderSwipeActionContext {
        ReaderSwipeActionContext(
            isBookmarked: isCurrentPageBookmarked,
            isDarkMode: readerTheme.isDark,
            isMenuVisible: !barsHidden || activePanel != nil,
            willPauseReadAloud: false,
            isReadAloudActive: readAloudSession.readAloudBookID == viewModel.bookID && readAloudSession.isPlaying
        )
    }

    private func updateSwipeGestureHint(_ state: ReaderSwipeGestureHintState?) {
        swipeGestureFeedback.updateHint(state)
    }

    private func handleCustomSwipeGesture(_ direction: ReaderSwipeDirection, action: ReaderSwipeGestureAction) {
        guard let decision = swipeGestureFeedback.resolveExecution(
            action: action,
            isAllowed: allowsCustomReaderSwipeGestures,
            supportedActions: ReaderSwipeGestureConfiguration.onlineSupportedActions
        ) else { return }
        applyPendingScrollSelectionIfNeeded()
        if decision.shouldEmitHaptic {
            AppHaptics.light()
        }
        switch decision.action {
        case .none:
            break
        case .exitReader:
            exitReader(reason: "customSwipe_\(direction.rawValue)", emitHaptic: false)
        case .toggleBookmark:
            toggleBookmark()
        case .openCatalog:
            openPanel(.catalog)
        case .openSourceSwitch:
            openPanel(.sourceSwitch)
        case .toggleNightMode:
            toggleReaderNightTheme()
        case .toggleReadAloud:
            chooseListeningMode { startReadAloudDefault(); openPanel(.speech) }
        case .toggleMenu:
            toggleChrome(emitHaptic: false)
        }
    }

    private var sourceSwitchProgressOverlay: some View {
        VStack(spacing: AppSpacing.compact) {
            // 底是随明暗变化的毛玻璃，转圈用系统默认色；原来写死白色，浅色主题下看不见。
            ProgressView()
            Text("正在换源搜索…")
                .appChromeFont(size: 15, weight: .medium)
            Text("会保留当前阅读进度，失败会自动回退。")
                .appChromeFont(size: 12)
                .foregroundStyle(.secondary)
        }
        .padding(AppSpacing.standard)
        .appBlurBackground(in: RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous))
    }

    private var exportProgressOverlay: some View {
        VStack(spacing: AppSpacing.compact) {
            // 同上：跟随毛玻璃底的明暗。
            ProgressView()
            Text("正在准备导出…")
                .appChromeFont(size: 15, weight: .medium)
            Text(exportProgress)
                .appChromeFont(size: 12)
                .lineLimit(2)
            Button("取消导出") { exportTask?.cancel() }
        }
        .padding(AppSpacing.standard)
        .appBlurBackground(in: RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous))
    }

    private var bottomOverlay: some View {
        let layout = readerBottomBarLayout
        return ReaderBottomControls(
            layout: layout,
            stepper: readerChapterStepper,
            items: bottomBarItems,
            animation: readerChromeAnimation,
            showsProgress: !panelState.retractsProgressRow
        )
        .padding(.leading, viewportSafeAreaInsets.leading)
        .padding(.trailing, viewportSafeAreaInsets.trailing)
        .padding(.bottom, readerSafeAreaBottomInset)
        .readerBottomBarBackground(layout, safeBottomInset: readerSafeAreaBottomInset)
    }

    private var capabilities: ReaderCapabilities { .online }

    private var bottomBarItems: [ReaderBottomBar.Item] {
        let configuration = ReaderBottomMenuConfiguration.decoded(from: bottomMenuConfiguration)
        return configuration.enabledItems.map { item in
            ReaderBottomBar.Item.onlineReader(
                item,
                isSelected: isBottomMenuItemSelected(item, configuration: configuration),
                action: { performBottomMenuItem(item) }
            )
        }
    }

    private func isBottomMenuItemSelected(_ item: ReaderBottomMenuItem, configuration: ReaderBottomMenuConfiguration) -> Bool {
        switch item {
        case .catalog: return activePanel == .catalog
        case .cache: return activePanel == .cache
        case .settings:
            if activePanel == .paging { return !configuration.isEnabled(.pageTurn) }
            return activePanel == .settings || activePanel == .theme
                || activePanel == .fonts || activePanel == .interaction
        case .sourceSwitch: return activePanel == .sourceSwitch
        case .pageTurn: return activePanel == .paging
        case .more: return activePanel == .tools
        case .refresh: return false
        case .autoRead: return autoReadSession.phase.isAdvancing || autoReadSession.phase == .paused
        case .search: return false
        case .dialogueHighlight: return activePanel == .dialogueHighlight
        }
    }

    private func performBottomMenuItem(_ item: ReaderBottomMenuItem) {
        switch item {
        case .catalog: togglePanel(.catalog)
        case .cache: togglePanel(.cache)
        case .settings: togglePanel(.settings)
        case .sourceSwitch: togglePanel(.sourceSwitch)
        case .pageTurn: togglePanel(.paging)
        case .more: toggleToolsPanel(from: .bottom)
        case .refresh:
            closeActivePanel()
            Task { _ = await viewModel.reload() }
        case .autoRead:
            startAutoRead()
        case .search:
            closeActivePanel()
            showsBookSearch = true
        case .dialogueHighlight:
            togglePanel(.dialogueHighlight)
        }
    }

    private var readerChapterStepper: ReaderBottomChapterStepper {
        ReaderBottomChapterStepper(
            canGoPrevious: viewModel.canGoPrevious && !viewModel.isLoading,
            canGoNext: viewModel.canGoNext && !viewModel.isLoading,
            progress: currentToolbarProgress,
            currentPage: currentPage,
            totalPages: totalPages,
            onPrevious: {
                Task { await switchChapter(previous: true, jumpToLastInTarget: false) }
            },
            onNext: {
                Task { await switchChapter(previous: false, jumpToLastInTarget: false) }
            },
            onScrub: { value in
                guard let clamped = ReaderPaginationController.pageIndex(
                    forProgress: value,
                    totalPages: totalPages
                ) else { return }
                if clamped != currentPage {
                    currentPage = clamped
                }
            }
        )
    }

    private var currentToolbarProgress: Double {
        ReaderPaginationController.progress(currentPage: currentPage, totalPages: totalPages)
    }

    private var readerToolbarPanelBottomOffset: CGFloat {
        readerPanelAnchorHeight + readerSafeAreaBottomInset
    }

    private var isReaderChromeVisible: Bool {
        !barsHidden
    }

    private var readerChromeBackground: Color {
        ReadingChromeStyle.background
    }

    private func readerBackdropOpacity(for panel: ReaderPanel) -> Double {
        switch panel {
        case .settings, .paging, .fonts, .theme, .interaction, .tools, .sourceSwitch, .speech, .cache, .reviews, .dialogueHighlight:
            return 0.10
        case .catalog:
            return 0.28
        case .tutorial:
            return AppSkinLayout.active.readerTutorial.isInk ? 0.42 : 0.28
        }
    }

    private var compactStatusOverlay: some View {
        ReaderLiveScrollPageInfoOverlay(
            status: liveScrollStatus,
            fallbackChapterTitle: visibleChapterTitle,
            fallbackChapterIndex: visibleChapterIndex,
            fallbackPageIndex: currentPage,
            fallbackTotalPages: totalPages,
            chapterCount: viewModel.chapters.count,
            visibility: pageInfoVisibility,
            widgetInsets: widgetInsets,
            snapshot: pageInfoSnapshot,
            safeAreaInsets: activeWindowSafeAreaInsets,
            fontSize: CGFloat(fontSize),
            textColor: readerSubTextColor.opacity(0.62),
            bookTitle: ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode)
        )
        .transition(.opacity)
    }

    private var dynamicFooterClearance: CGFloat {
        let safeBottom = readerSafeAreaBottomInset
        let footerBottom = ReaderViewportLayout.resolvedFooterBottom(widgetInsets.bottom, safeAreaBottom: safeBottom)
        let footerWidth = ReaderViewportLayout.resolvedFooterWidth(
            containerWidth: windowMetrics.width,
            widgetInsets: widgetInsets
        )
        let footerHeight = ReaderViewportLayout.resolvedFooterHeight(
            for: pageInfoVisibility,
            availableWidth: footerWidth
        )
        return max(safeBottom + 16, footerBottom + footerHeight + 12)
    }

    private var readerInlineLoadingOverlay: some View {
        HStack(spacing: AppSpacing.small) {
            HStack(spacing: AppSpacing.small) {
                ProgressView()
                    .controlSize(.small)
                    .tint(readerSubTextColor)
                Text("正在打开章节…")
                    .appChromeFont(size: 13, weight: .medium)
                    .foregroundStyle(readerSubTextColor.opacity(0.92))
            }
            .allowsHitTesting(false)

            Button {
                presentSourceSwitchPanel()
            } label: {
                Text("换源")
                    .appChromeFont(size: 12, weight: .medium)
                    .foregroundStyle(readerTextColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        Capsule(style: .continuous)
                            .fill(readerTextColor.opacity(0.08))
                    )
                    .overlay(
                        Capsule(style: .continuous)
                            .stroke(readerTextColor.opacity(0.18), lineWidth: 1)
                    )
                    .contentShape(Capsule(style: .continuous))
            }
            .buttonStyle(AppPressableButtonStyle())
            .disabled(viewModel.isSwitchingSource)
            .accessibilityLabel("换源")
            .accessibilityIdentifier("reader.inlineLoading.switch_source.button")
        }
        .padding(.leading, AppSpacing.compact)
        .padding(.trailing, AppSpacing.small)
        .padding(.vertical, 6)
        .background {
            Capsule(style: .continuous)
                .fill(readerBackgroundColor.opacity(0.86))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(readerTextColor.opacity(0.12), lineWidth: 0.5)
                )
                .allowsHitTesting(false)
        }
        .padding(.top, 18)
        .transition(.opacity)
    }

    private func bannerIssueOverlay(issue: ReaderIssue) -> some View {
        VStack {
            Spacer()
            ReaderMessageCard(
                iconName: "exclamationmark.triangle.fill",
                title: issue.title,
                message: issue.message,
                suggestion: issue.recoverySuggestion,
                actions: issueActions(for: issue),
                compact: true
            )
            .padding(.horizontal, AppSpacing.standard)
            .padding(.bottom, barsHidden ? 46 : 154)
        }
        .transition(.appMoveFade(edge: .bottom))
    }

    private func blockingIssueOverlay(issue: ReaderIssue) -> some View {
        XiangseReadErrorView(
            title: issue.message.isEmpty ? issue.title : issue.message,
            onRetry: {
                handleIssueAction(.retryFailedLoad)
            },
            onSwitchSource: {
                presentSourceSwitchPanel()
            },
            onBack: {
                handleIssueAction(.closeReader)
            },
            additionalActions: issueActions(for: issue).filter {
                // 阻塞页自带重试/换源/返回三个固定按钮，这里不重复。
                guard $0.title != ReaderRecoveryAction.retryFailedLoad.rawValue,
                      $0.title != ReaderRecoveryAction.switchSource.rawValue,
                      $0.title != ReaderRecoveryAction.closeReader.rawValue else {
                    return false
                }
                if case .catalogLoad = issue.context,
                   $0.title == ReaderRecoveryAction.reloadCatalog.rawValue {
                    return false
                }
                return true
            }
        )
    }

    private var tutorialNudgeOverlay: some View {
        VStack {
            Spacer()
            ReaderTutorialNudge(
                onOpen: {
                    readerTutorialCompleted = true
                    openTutorialPanel()
                },
                onDismiss: {
                    readerTutorialCompleted = true
                    withAnimation(AppMotion.standard) {
                        showTutorialNudge = false
                    }
                }
            )
            .padding(.horizontal, AppSpacing.standard)
            .padding(.bottom, 30)
        }
        .transition(.appMoveFade(edge: .bottom))
    }

    private var isCatalogGesturePaused: Bool {
        annotationController.activeNoteDraft != nil
            || annotationController.activeSharePayload != nil
            || isReaderExporterPresented
            || showsBookSearch
            || selectionFilterDraft != nil
            || exportPrompt != nil
            || confirmsRemainingCache
            || showsCacheFailures
            || showsContentFilter
            || showsTapZoneEditor
            || showsSelectionMenuEditor
            || showsBookFanjianDialog
            || showsBookReviews
            || bookDetailPresentation != nil
            || paragraphSelection != nil
            || showsReviewSources
            || pendingPaymentPayload != nil
            || recapState != nil
            || viewModel.sourceSwitchConflict != nil
            || bookshelfSaveError != nil
            || typographyEditorSession != nil
            || appearanceManagerMode != nil
            || wallpaperPaywallFeature != nil
            || isShowingTTSConfigSheet
            || listeningRequest != nil
            || readAloudPositionChoice != nil
    }

    @ViewBuilder
    private var activePanelOverlay: some View {
        if let renderedPanel {
            switch renderedPanel {
            case .catalog:
                ReaderCatalogSwipeDismissContainer(
                    session: $catalogSession,
                    isInteractiveDismissing: $isCatalogInteractiveDismissing,
                    isGesturePaused: isCatalogGesturePaused,
                    paperColor: readerBackgroundColor,
                    onInteractiveDismissCommit: { _ in
                        commitInteractiveCatalogDismissToReading()
                    },
                    onExitCompleted: completeCatalogExitFromAnimator
                ) {
                    catalogFullScreenOverlay
                        .appContainerEnvironment(container)
                        .environmentObject(authCoordinator)
                }
            case .tutorial:
                tutorialPanelOverlay
            case .tools where usesTopToolsPopover:
                topToolsPopoverOverlay
            case .settings, .paging, .theme, .interaction, .tools, .speech, .cache, .reviews, .fonts, .sourceSwitch, .dialogueHighlight:
                toolbarExtensionOverlay(for: renderedPanel)
            }
        }
    }

    @ViewBuilder
    private var tutorialPanelOverlay: some View {
        if AppSkinLayout.active.readerTutorial.isInk {
            inkTutorialPanelOverlay
        } else {
            classicTutorialPanelOverlay
        }
    }

    private var classicTutorialPanelOverlay: some View {
        GeometryReader { proxy in
            let allocation = ReaderPanelLayoutPolicy.allocate(
                idealContentHeight: 340,
                containerHeight: proxy.size.height,
                safeBottom: readerSafeAreaBottomInset,
                toolbarHeight: readerPanelAnchorHeight
            )
            bottomMovingPanel(height: allocation.outerHeight) {
                ScrollView(.vertical, showsIndicators: true) {
                    ReaderTutorialCard(
                        step: tutorialStep,
                        totalSteps: tutorialSteps.count,
                        title: tutorialSteps[tutorialStep].title,
                        message: tutorialSteps[tutorialStep].message,
                        onPrevious: tutorialStep > 0 ? { tutorialStep -= 1 } : nil,
                        onNext: tutorialStep + 1 < tutorialSteps.count ? { tutorialStep += 1 } : nil,
                        onDismiss: closeTutorialPanel,
                        onNeverShowAgain: disableTutorialHint
                    )
                    .padding(.horizontal, AppSpacing.standard)
                }
                .frame(height: allocation.contentHeight)
                .clipped()
                .accessibilityIdentifier("reader.tutorial.content")
                .padding(.bottom, readerToolbarPanelBottomOffset)
            }
        }
        .ignoresSafeArea(edges: .bottom)
    }

    private var inkTutorialPanelOverlay: some View {
        GeometryReader { proxy in
            let dialogWidth = min(proxy.size.width - 48, 350)
            ZStack(alignment: .center) {
                // 点击弹窗外部半透明区域也可关闭提示
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closeTutorialPanel()
                    }

                ScrollView(.vertical, showsIndicators: true) {
                    ReaderTutorialCard(
                        step: tutorialStep,
                        totalSteps: tutorialSteps.count,
                        title: tutorialSteps[tutorialStep].title,
                        message: tutorialSteps[tutorialStep].message,
                        onPrevious: tutorialStep > 0 ? {
                            withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                                tutorialStep -= 1
                            }
                        } : nil,
                        onNext: tutorialStep + 1 < tutorialSteps.count ? {
                            withAnimation(AppMotion.panel(reduceMotion: reduceMotion)) {
                                tutorialStep += 1
                            }
                        } : nil,
                        onDismiss: closeTutorialPanel,
                        onNeverShowAgain: disableTutorialHint
                    )
                    .padding(.vertical, 24)
                }
                .frame(width: dialogWidth)
                .frame(maxHeight: max(0, proxy.size.height - readerSafeAreaTopInset - readerSafeAreaBottomInset))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("reader.tutorial.content")
                .scaleEffect(isRenderedPanelVisible || reduceMotion ? 1.0 : 0.92)
                .opacity(isRenderedPanelVisible ? 1.0 : 0.0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .ignoresSafeArea()
        .allowsHitTesting(isRenderedPanelVisible)
        .accessibilityHidden(!isRenderedPanelVisible)
    }

    private var usesTopToolsPopover: Bool {
        toolsAnchor == .top
    }

    private var topToolsPopoverOverlay: some View {
        let topOffset = readerSafeAreaTopInset + ReadingChromeStyle.topBarHeight + 6
        return readerToolsToolbarPanel(style: .inkPopover)
            .environment(\.colorScheme, readerTheme.isDark ? .dark : .light)
            .offset(y: isRenderedPanelVisible || reduceMotion ? 0 : -8)
            .opacity(isRenderedPanelVisible ? 1 : 0)
            .animation(readerChromeAnimation, value: isRenderedPanelVisible)
            .padding(.top, topOffset)
            .padding(.bottom, readerSafeAreaBottomInset + 8)
            .padding(.trailing, viewportSafeAreaInsets.trailing + 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .ignoresSafeArea()
            .allowsHitTesting(isRenderedPanelVisible)
            .accessibilityHidden(!isRenderedPanelVisible)
    }

    /// 设置抽屉和底部「更多」展开时共用底部空间。
    private func usesSingleLayerSettingsDrawer(for panel: ReaderPanel?) -> Bool {
        guard let panel else { return false }
        if panel == .tools {
            return toolsAnchor == .bottom
        }
        return panel == .settings || panel == .fonts || panel == .theme || panel == .paging || panel == .interaction || panel == .dialogueHighlight
    }


    /// One shell for every secondary route. Only the content region scrolls;
    /// the complete foreground chrome and home indicator are reserved once.
    private func toolbarExtensionOverlay(for panel: ReaderPanel) -> some View {
        let singleLayer = usesSingleLayerSettingsDrawer(for: panel)
        let hidesGhostToolbar = panel == .sourceSwitch && barsHidden
        return ReaderPanelShell(
            title: panel.title,
            backTitle: panelNavigation.parent?.title,
            onBack: panelNavigation.parent.map { parent in { openPanel(parent, returningToParent: true) } },
            onClose: closeActivePanel,
            trailingAccessory: panel == .interaction
                ? AnyView(ReaderInteractionHelpMenu(chromeStyle: .readerChrome) { openTutorialPanel() })
                : nil,
            idealContentHeight: toolbarExtensionIdealHeight(for: panel),
            fitsContentHeight: panel == .settings || panel == .tools,
            isVisible: isRenderedPanelVisible,
            reduceMotion: reduceMotion,
            horizontalInsets: viewportSafeAreaInsets,
            safeBottomInset: readerSafeAreaBottomInset,
            toolbarHeight: (singleLayer || hidesGhostToolbar) ? 0 : readerPanelAnchorHeight,
            bottomOffset: singleLayer ? 0 : (hidesGhostToolbar ? readerSafeAreaBottomInset : readerToolbarPanelBottomOffset),
            showsHeader: panel != .settings,
            includesSafeBottomPadding: singleLayer
        ) {
            toolbarExtensionPanelContent(for: panel)
                .id(panel.id)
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

    private var readerBottomBarLayout: ReaderBottomBarLayout { ReaderBottomBarLayout() }

    /// 面板贴靠高度：工具栏顶部，不包含进度行。
    private var readerPanelAnchorHeight: CGFloat {
        readerBottomBarLayout.panelAnchorHeight
    }

    private func bottomMovingPanel<Content: View>(height: CGFloat, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(height: height, alignment: .top)
            .offset(y: isRenderedPanelVisible || reduceMotion ? 0 : height + readerSafeAreaBottomInset)
            .opacity(reduceMotion && !isRenderedPanelVisible ? 0 : 1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(isRenderedPanelVisible)
            .accessibilityHidden(!isRenderedPanelVisible)
    }

    @ViewBuilder
    private func toolbarExtensionPanelContent(for panel: ReaderPanel) -> some View {
        switch panel {
        case .settings:
            readerSettingsPanel
        case .paging:
            pagingPanel
        case .fonts:
            readerFontDrawer
        case .theme:
            ReaderThemePanel(
                appearance: appearance,
                preferences: readerPreferences,
                isDark: actualReaderTheme.isDark,
                scopeNotice: readerPreferences.isGlobalAppearanceEnabled ? readerPreferences.activeEditingScopeLabel : nil,
                onSelectColorTheme: { theme, targetIsDark in
                    selectReaderColorTheme(theme, targetIsDark: targetIsDark)
                },
                onSelectWallpaper: { wallpaper, targetIsDark in
                    selectReaderWallpaper(wallpaper, targetIsDark: targetIsDark)
                },
                onTogglePerBookAppearance: readerPreferences.isBookAppearanceAvailable ? { enabled in
                    setReaderPerBookAppearanceEnabled(enabled)
                } : nil,
                onPreviewSlotChange: { previewingThemeSlotDark = $0 },
                onError: { message in
                    Task { await showToast(message) }
                },
                onOpenBackgroundManager: { appearanceManagerMode = .backgrounds }
            )
        case .interaction:
            readerInteractionToolbarPanel
        case .tools:
            readerToolsToolbarPanel(style: .inkDrawer)
        case .speech:
            readerSpeechToolbarPanel
        case .cache:
            readerCacheToolbarPanel
        case .reviews:
            readerReviewsToolbarPanel
        case .dialogueHighlight:
            readerDialogueHighlightPanel
        case .sourceSwitch:
            sourceSwitchPanelContent.padding(18)
        case .catalog, .tutorial:
            EmptyView()
        }
    }

    /// Ideal content heights for toolbar-extension panels. These are starting
    /// points for the layout policy, not hard limits: short containers shrink
    /// the budget and the content scrolls.
    private func toolbarExtensionIdealHeight(for panel: ReaderPanel) -> CGFloat {
        switch panel {
        case .settings:
            return ReaderSettingsPanelMetrics.settingsIdealHeight
        case .paging:
            return 360
        case .fonts:
            return 348
        case .theme:
            return ReaderChromeAppearanceKind.active.themePanelHeight
        case .interaction:
            return 372
        case .tools:
            return 268
        case .speech:
            return 214
        case .cache:
            return 132
        case .reviews:
            return 286
        case .dialogueHighlight:
            return 360
        case .sourceSwitch:
            return viewModel.availableSources.isEmpty ? 206 : 360
        case .catalog, .tutorial:
            return 268
        }
    }

    private var readerSettingsPanel: some View {
        ReaderQuickSettingsPanel(
            fontSize: preferenceBinding(\.fontSize),

            brightness: brightnessController.displayedBrightness,
            followsSystemBrightness: brightnessController.followsSystemBrightness,
            selectedTheme: readerTheme,
            selectedThemeIndex: resolvedReaderAppearance.activeBackgroundStorageIndex,
            themeChoices: readerQuickThemeChoices,
            onThemeSelect: { choice in
                if choice.opensThemePanel {
                    openPanel(.theme)
                } else {
                    selectReaderTheme(choice.theme)
                }
            },
            onOpenPageSettings: {
                openPanel(.paging)
            },
            onOpenLayoutSettings: {
                openTypographyEditor()
            },
            onOpenFontSettings: {
                openPanel(.fonts)
            },
            onOpenMoreSettings: {
                openPanel(.interaction)
            },
            onBrightnessChange: { brightnessController.setManualBrightness($0) },
            onFollowsSystemBrightnessChange: { brightnessController.setFollowsSystemBrightness($0) },
            isBookAppearanceEnabled: readerPreferences.isBookAppearanceEnabled,
            editingScopeNotice: readerPreferences.isBookAppearanceEnabled ? readerPreferences.activeEditingScopeLabel : nil,
            currentFontTitle: ReaderSettingsSummary.fontTitle(for: readerFontName, in: appearance.fontOptions),
            appearanceMode: readerPreferences.activeAppearanceMode,
            allowsFollowSystemAppearance: true,
            onSelectAppearanceMode: { mode in
                wallpaperActionTask?.cancel()
                readerPreferences.setAppearanceMode(mode)
            },
            typesetStyle: readerPreferences.typesetStyle,
            onSelectTypesetStyle: { readerPreferences.typesetStyle = $0 },
            layoutSummary: ReaderSettingsSummary.typesetSummary(for: readerPreferences.typesetStyle),
            pagingSummary: ReaderSettingsSummary.pagingTitle(for: readerPreferences.turnPageType),
            gestureSummary: ReaderSettingsSummary.gestureSummary(),
            onClose: closeActivePanel
        )
    }

    private var pagingPanel: some View {
        ReaderPagingPanel(
            turnPageType: preferenceBinding(\.turnPageType),
            pageTurnAnimationEnabled: preferenceBinding(\.pageTurnAnimationEnabled),
            followsSystemReduceMotion: preferenceBinding(\.followsSystemReduceMotion),
            onBack: nil
        )
    }

    private var readerFontDrawer: some View {
        ReaderFontPanel(fontOptions: appearance.fontOptions, selectedFontName: readerFontName,
                        fontWeight: preferenceBinding(\.fontWeight), onSelectFont: selectReaderFont,
                        onOpenAppearanceManager: { appearanceManagerMode = .fonts })
    }


    private func readerToolsToolbarPanel(style: ReaderToolsPresentationStyle) -> some View {
        ReaderToolsToolbarPanel(
            canStartAutoRead: canStartAutoRead,
            onAutoRead: startAutoRead,
            onRefresh: {
                closeActivePanel()
                Task { _ = await viewModel.reload() }
            },
            onSearch: {
                closeActivePanel()
                showsBookSearch = true
            },
            onFilter: {
                closeActivePanel()
                contentFilterRevisionAtOpen = ReaderContentFilterSnapshot.shared.currentRevision
                showsContentFilter = true
            },
            onFanjian: { showsBookFanjianDialog = true },
            onDialogueHighlight: { openPanel(.dialogueHighlight) },
            onOpenBookDetail: openBookDetail,
            onExportTXT: { exportBook(format: .txt) },
            onExportEPUB: { exportBook(format: .epub) },
            onDiagnostics: { copyDiagnosticsToPasteboard() },
            onRetryCatalog: { Task { _ = await viewModel.reloadCatalog() } },
            onAddToBookshelf: saveToBookshelf,
            isPersistedBookshelfEntry: viewModel.isPersistedBookshelfEntry,
            isAddingToBookshelf: viewModel.isAddingToBookshelf,
            isSwitchingSource: viewModel.isSwitchingSource,
            fanjianSummary: ReaderChineseConversionMode(rawValue: effectiveFanjianMode)?.title,
            dialogueHighlightStatus: readerPreferences.effectiveDialogueHighlight(
                for: viewModel.bookID,
                allowed: allowsDialogueHighlight
            ),
            allowsDialogueHighlight: allowsDialogueHighlight,
            presentationStyle: style,
            onDismiss: style == .inkPopover ? closeActivePanel : nil
        )
    }

    private var readerDialogueHighlightPanel: some View {
        ReaderDialogueHighlightDrawerContent(
            preferences: readerPreferences,
            bookID: viewModel.bookID,
            theme: readerTheme,
            allowsDialogueHighlight: allowsDialogueHighlight
        )
    }

    private func openBookDetail() {
        closeActivePanel()
        let detailURL = viewModel.readerActionBookURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !detailURL.isEmpty else {
            Task { await showToast("当前书籍缺少详情地址") }
            return
        }
        let sourceID = viewModel.currentChapter.sourceID
        bookDetailPresentation = SearchBookItem(
            sourceID: sourceID,
            sourceName: sourceID,
            sourceType: nil,
            weight: 0,
            bookName: viewModel.bookTitle,
            author: viewModel.bookAuthor,
            detailUrl: detailURL,
            url: detailURL,
            cover: viewModel.bookCoverURL,
            desc: nil,
            category: nil,
            status: nil,
            lastChapterTitle: nil,
            wordCount: nil
        )
    }

    private var readerInteractionToolbarPanel: some View {
        ReaderInteractionPanelView(
            style: .readerChrome,
            allowsSourceSwitch: true,
            allowsBookmark: true,
            onOpenTapZoneEditor: {
                showsTapZoneEditor = true
            },
            onOpenSelectionMenuEditor: {
                closeActivePanel()
                showsSelectionMenuEditor = true
            },
            onShowTutorial: {
                openTutorialPanel()
            }
        )
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .environment(\.colorScheme, AppSkinBehavior.active.readerFollowsThemeColorScheme ? (readerTheme.isDark ? .dark : .light) : .dark)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }


    private var readerSpeechToolbarPanel: some View {
        ReaderSpeechPanel(
            isPlayingCurrentBook: isReadAloudPlayingCurrentBook,
            isPlaying: readAloudSession.isPlaying,
            resumeTitle: readAloudResumeTitle,
            playbackRate: Double(readAloudSession.playbackRate),
            showsResumeRow: readAloudResumeProgress != nil
                && (readAloudSession.readAloudBookID != viewModel.bookID || readAloudSession.segments.isEmpty),
            resumeSubtitle: readAloudResumeSubtitle,
            showsSavedPositionJump: readAloudResumeProgress != nil,
            onTogglePlayPause: {
                if isReadAloudPlayingCurrentBook {
                    readAloudSession.pause()
                } else {
                    chooseListeningMode { startReadAloudDefault() }
                }
            },
            onSpeedChange: { rate in
                let newRate = Float(rate)
                if readAloudSession.playbackRate != newRate {
                    readAloudSession.playbackRate = newRate
                }
            },
            onOpenListeningSetup: { chooseListeningMode(alwaysShowSetup: true) { startReadAloudDefault() } },
            onOpenTTSConfig: { isShowingTTSConfigSheet = true },
            onResumeLatest: resumeReadAloudFromLatestRecord,
            onListenFromCurrent: startReadAloudFromCurrentLocation,
            onJumpToSavedPosition: jumpToSavedListeningPosition,
            onPreviousChapter: {
                Task {
                    await switchChapter(previous: true, jumpToLastInTarget: false)
                    if readAloudSession.isPlaying {
                        startReadAloudFromCurrentLocation()
                    }
                }
            },
            onNextChapter: {
                Task {
                    await switchChapter(previous: false, jumpToLastInTarget: false)
                    if readAloudSession.isPlaying {
                        startReadAloudFromCurrentLocation()
                    }
                }
            },
            onOpenFullPlayer: { readAloudSession.isFullPlayerPresented = true }
        )
    }


    private func cacheToolbarButton(title: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: AppSpacing.xSmall) {
                Image(systemName: "square.and.arrow.down")
                    .appChromeFont(size: 22, weight: .light)
                Text(title)
                    .appChromeFont(size: 15, weight: .medium)
            }
            .foregroundStyle(ReadingChromeStyle.onChrome(0.64))
            .frame(maxWidth: .infinity, minHeight: 64)
        }
        .buttonStyle(ReaderToolbarButtonStyle())
        .disabled(chapterCacheTask != nil)
        .accessibilityIdentifier(identifier)
    }

    private var readerCacheToolbarPanel: some View {
        ReaderChapterCachePanel(
            presets: [
                .init(id: "50", title: String(localized: "后 50 章"), accessibilityIdentifier: "reader.cache.50") {
                    cacheUpcomingChapters(limit: 50)
                },
                .init(id: "100", title: String(localized: "后 100 章"), accessibilityIdentifier: "reader.cache.100") {
                    cacheUpcomingChapters(limit: 100)
                },
                .init(id: "remaining", title: String(localized: "剩余全部"), accessibilityIdentifier: "reader.cache.remaining") {
                    confirmsRemainingCache = true
                }
            ],
            isRunning: chapterCacheTask != nil,
            progress: chapterCacheProgress,
            preparationError: chapterCachePreparationError,
            report: chapterCacheReport,
            onStop: { chapterCacheTask?.cancel() },
            onShowFailures: { showsCacheFailures = true },
            onRetry: { startChapterCacheBatch($0) }
        )
    }

    private var readerReviewsToolbarPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ReaderToolbarTextButton(title: "刷新段评", isSelected: false) {
                    // 章评列表与段评计数是两条链路：计数失败的章节靠递增 nonce 重跑任务重试。
                    paragraphRetryNonce += 1
                    viewModel.loadChapterReviews(chapterIndex: visibleChapterIndex)
                }
                ReaderSettingsVerticalDivider()
                ReaderToolbarTextButton(title: "段评来源", isSelected: false) { showsReviewSources = true }
                ReaderSettingsVerticalDivider()
                ReaderToolbarTextButton(title: "更多", isSelected: false) {
                    toggleToolsPanel(from: .bottom)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)

            ReaderSettingsDivider()

            Group {
                if viewModel.isLoadingChapterReviews {
                    HStack(spacing: AppSpacing.small) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(ReadingChromeStyle.onChrome(0.72))
                        Text("正在读取段评…")
                            .appChromeFont(size: 13, weight: .medium)
                            .foregroundStyle(ReadingChromeStyle.secondaryText)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if !viewModel.chapterReviews.isEmpty {
                    // Outer overlay owns the only scroller; rows lay out flat.
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(viewModel.chapterReviews, id: \.self) { review in
                            reviewRow(review)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, AppSpacing.compact)
                } else if !viewModel.inlineParagraphComments.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(viewModel.hasInlineParagraphCommentBubbles
                             ? String(localized: "本章 \(viewModel.inlineParagraphComments.count) 处段评，也可直接点正文里的气泡")
                             : String(localized: "本章 \(viewModel.inlineParagraphComments.count) 处段评，点下方条目查看"))
                            .appChromeFont(size: 12, weight: .regular)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
                        ForEach(Array(viewModel.inlineParagraphComments.enumerated()), id: \.offset) { _, comment in
                            inlineCommentRow(comment)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, AppSpacing.compact)
                } else {
                    VStack(spacing: 6) {
                        Text(paragraphLayers[visibleChapterID]?.marks.isEmpty == false
                             ? String(localized: "请点正文段末的气泡查看段评")
                             : viewModel.chapterReviewsMessage ?? "暂无段评")
                            .appChromeFont(size: 14, weight: .medium)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.66))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }

    private func inlineCommentRow(_ comment: ReaderInlineMedia.ParagraphComment) -> some View {
        Button {
            let chapter = viewModel.chapters.indices.contains(visibleChapterIndex)
                ? viewModel.chapters[visibleChapterIndex] : viewModel.currentChapter
            handleReaderInlineAction(comment.action, sourceID: chapter.sourceID,
                                     chapterURL: chapter.url, chapterTitle: chapter.title)
        } label: {
            HStack(alignment: .top, spacing: AppSpacing.small) {
                Text(comment.excerpt.isEmpty ? "段落" : comment.excerpt)
                    .appChromeFont(size: 13.5, weight: .regular)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.78))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("\(comment.count)条")
                    .appChromeFont(size: 11, weight: .medium)
                    .foregroundStyle(.orange.opacity(0.82))
            }
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(ReadingChromeStyle.hairline)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reader.reviews.inline")
    }

    private func reviewRow(_ review: LegadoChapterReviewItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: AppSpacing.small) {
                Text(review.postTime?.isEmpty == false ? review.postTime! : "段评")
                    .appChromeFont(size: 11, weight: .medium)
                    .foregroundStyle(.orange.opacity(0.82))
                Spacer(minLength: 8)
                if review.quoteURL?.isEmpty == false {
                    Text("引用")
                        .appChromeFont(size: 11, weight: .regular)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.38))
                }
            }
            Text(review.content)
                .appChromeFont(size: 13.5, weight: .regular)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.78))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, AppSpacing.compact)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(ReadingChromeStyle.hairline)
        )
    }

    private var currentCatalogChapterID: String? {
        CatalogReadingPosition.chapterID(
            visibleChapterID: visibleChapterID, bookID: viewModel.bookID,
            sourceID: viewModel.currentChapter.sourceID,
            speech: readAloudSession.activeChapterPosition, followsSpeech: speechFollowMode == .following,
            chapters: viewModel.chapters, snapshot: viewModel.catalogSnapshot)
    }

    private var catalogFullScreenOverlay: some View {
        let original = viewModel.catalogSnapshot
        let bookScope = viewModel.readerFilterBookScope
        let filterSnapshot = ReaderContentFilterSnapshot.shared.snapshot
        let filter = filterSnapshot.filter.forBook(bookScope)
        let filterKey = filter.hasTitleRules
            ? CatalogFilterKey(generation: original.generation, revision: filterSnapshot.revision, bookKey: bookScope?.key)
            : nil
        let displayCatalog = filteredCatalog?.key == filterKey ? filteredCatalog?.snapshot : nil
        return CatalogPageView(
            chapters: viewModel.chapters,
            currentChapterID: frozenCatalogChapterID ?? currentCatalogChapterID,
            cachedChapterIDs: cachedChapterIDs,
            bookmarks: bookmarks,
            showsBookmarks: capabilities.showsBookmarks,
            isLoading: viewModel.isRefreshingCatalog || (viewModel.isLoading && viewModel.chapters.isEmpty),
            errorMessage: viewModel.chapters.isEmpty ? viewModel.errorMessage : nil,
            isReversed: $catalogReversed,
            selectedSegment: $catalogSegmentSelection,
            searchText: $catalogSearchText,
            onClose: {
                closeCatalogToReading()
            },
            onSelectChapter: { chapter in
                jumpFromCatalogOverlay(chapter)
            },
            onSelectBookmark: jumpToBookmark,
            bookmarkPageIndex: { bookmark in
                bookmarkDestination(bookmark)?.pageIndex ?? (bookmark.anchor.isResolved ? nil : bookmark.pageIndex)
            },
            onRefresh: {
                Task {
                    if await viewModel.reloadCatalog() {
                        await showToast(String(localized: "目录已刷新"))
                    }
                }
            },
            onSwitchSource: nil,
            catalogSnapshot: displayCatalog ?? original,
            conversionMode: effectiveFanjianMode,
            annotations: annotationController.annotations,
            showsAnnotations: capabilities.showsAnnotations,
            onSelectAnnotation: { entry in
                jumpToAnnotation(entry)
            },
            onDeleteAnnotation: { entry in
                let targetID = entry.id
                let bookID = viewModel.bookID
                guard annotationController.annotations.contains(where: { $0.id == targetID && $0.bookID == bookID }) else {
                    Task { await showToast("笔记已不存在") }
                    return
                }
                Task {
                    await annotationController.delete(
                        id: targetID,
                        bookID: bookID,
                        repository: container.bookAnnotationRepository,
                        onToast: { msg in Task { await showToast(msg) } }
                    )
                }
            },
            onDeleteBookmark: { bookmark in
                deleteBookmark(bookmark)
            },
            onExportAnnotations: exportAnnotations,
            presentationContext: .readerFullscreen,
            isInteractiveDismissing: isCatalogInteractiveDismissing,
            closeButtonSystemImage: nil,
            onEditChapters: nil,
            onEditAnnotation: { entry in
                editAnnotation(id: entry.id)
            },
            onExportAnnotation: { entry in
                exportAnnotation(id: entry.id)
            }
        )
        .modifier(CatalogCacheMarks(
            snapshot: viewModel.catalogSnapshot, bookID: viewModel.bookID,
            sourceID: viewModel.currentChapter.sourceID.isEmpty ? (viewModel.chapters.first?.sourceID ?? "") : viewModel.currentChapter.sourceID,
            bookURL: viewModel.catalogCacheBookURL, cachedIDs: $cachedChapterIDs
        ))
        .task(id: filterKey) {
            guard let filterKey else {
                filteredCatalog = nil
                return
            }
            guard filteredCatalog?.key != filterKey,
                  let projected = try? await original.applyingTitleFilter(filter), !Task.isCancelled else { return }
            filteredCatalog = (filterKey, projected)
        }
        .task(id: catalogSegmentSelection) {
            if catalogSegmentSelection == 1 {
                await loadBookmarks()
                // 书签列表可能是打开阅读器后第一次从库里读到，读完按当前页重算右上角图标。
                syncBookmarkState()
            } else if catalogSegmentSelection == 2 {
                await annotationController.load(bookID: viewModel.bookID, repository: container.bookAnnotationRepository)
            }
        }
    }

    private func handleReaderSelectionAction(_ context: ReaderSelectionActionContext, chapterText: String) {
        switch context.action {
        case .filterContent:
            let trimmed = context.selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            selectionFilterDraft = SelectionFilterDraft(pattern: trimmed)
            return
        case .searchInBook:
            let trimmed = context.selection.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            bookSearchInitialQuery = trimmed
            showsBookSearch = true
            return
        default:
            break
        }
        annotationController.handleSelectionAction(
            context,
            chapterText: chapterText,
            bookID: viewModel.bookID,
            bookTitle: ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode),
            author: ChineseConverter.convert(viewModel.bookAuthor ?? "", mode: effectiveFanjianMode),
            repository: container.bookAnnotationRepository,
            onReadFromHere: { selection, text in
                startReadAloudFromSelection(selection, text: text)
            },
            onToast: { message in
                Task { await showToast(message) }
            }
        )
    }

    private func applyContentFilterPreservingAnchor() async -> Bool {
        captureInPlaceAnchorForCurrentChapter()
        let previousKey = readerTextUpdateKey
        let applied = await viewModel.applyContentFilterChange()
        if !applied || readerTextUpdateKey == previousKey {
            pendingInPlaceAnchor = nil
        }
        return applied
    }

    private func reloadContentAfterFilterEdit() {
        guard ReaderContentFilterSnapshot.shared.currentRevision != contentFilterRevisionAtOpen else { return }
        Task { _ = await applyContentFilterPreservingAnchor() }
    }

    private func captureInPlaceAnchorForCurrentChapter() {
        let chapterID = viewModel.currentChapter.id
        // 繁简切换回调触发时 readerTextUpdateKey 已切到新模式，按同章已渲染前缀取旧显示文本。
        guard readerDisplayKey.hasPrefix("\(chapterID)|"),
              !readerDisplayText.isEmpty,
              currentPageLocationChapterID == chapterID else {
            return
        }
        let offset = max(0, currentPageLocation.textOffset)
        pendingInPlaceAnchor = (
            chapterID: chapterID,
            anchor: BookmarkAnchorResolver.capture(in: readerDisplayText, utf16Offset: offset),
            oldUTF16Length: readerDisplayText.utf16.count
        )
    }

    private func applyPendingInPlaceAnchor(for newDisplayText: String) {
        guard let pending = pendingInPlaceAnchor else { return }
        pendingInPlaceAnchor = nil
        guard pending.chapterID == viewModel.currentChapter.id, !newDisplayText.isEmpty else { return }
        let newLength = newDisplayText.utf16.count
        let clampedOld = min(max(pending.anchor.utf16Offset, 0), max(pending.oldUTF16Length, 0))
        let mappedOffset: Int
        if clampedOld == 0 {
            mappedOffset = 0
        } else if let matched = BookmarkAnchorResolver.resolve(pending.anchor, in: newDisplayText) {
            mappedOffset = min(matched, max(newLength - 1, 0))
        } else if newLength == pending.oldUTF16Length {
            mappedOffset = min(clampedOld, max(newLength - 1, 0))
        } else {
            let ratio = Double(clampedOld) / Double(max(pending.oldUTF16Length, 1))
            mappedOffset = min(max(Int((ratio * Double(newLength)).rounded()), 0), max(newLength - 1, 0))
        }
        textNavigation.begin(
            chapterID: pending.chapterID,
            offset: mappedOffset,
            allowsBoundaryConfirmation: true
        )
    }

    private func jumpToAnnotation(_ entry: BookAnnotationEntry) {
        let openedFromCatalog = activePanel == .catalog || renderedPanel == .catalog
        if openedFromCatalog && catalogSession.isExiting { return }
        let currentMatches = BookAnnotationAnchorResolver.belongs(
            entry,
            toChapterID: viewModel.currentChapter.id,
            chapterURL: viewModel.currentChapter.url,
            chapterIndex: viewModel.chapterIndex,
            sourceID: viewModel.currentChapter.sourceID
        )
        if currentMatches {
            if openedFromCatalog {
                let frozenID = currentCatalogChapterID
                guard closeCatalogToReadingForJump() else { return }
                frozenCatalogChapterID = frozenID
            } else {
                closeChrome()
            }
            AppHaptics.selection()
            let resolved = BookAnnotationAnchorResolver.resolveRange(for: entry, in: speechText)?.location ?? entry.utf16Location
            seekVisibleChapter(to: resolved)
            catalogSearchText = ""
            return
        }
        guard let targetChapter = (!entry.chapterURL.isEmpty
            ? viewModel.catalogSnapshot.firstURLMatch(entry.chapterURL, includingEmpty: true)
            : nil)
            ?? viewModel.chapters.first(where: { $0.id == entry.chapterID })
            ?? (viewModel.chapters.indices.contains(entry.chapterIndex) ? viewModel.chapters[entry.chapterIndex] : nil) else {
            Task { await showToast("笔记章节不存在") }
            return
        }
        pendingJumpToLastPage = false
        let annotationAnchor = BookmarkContentAnchor(
            utf16Offset: entry.utf16Location,
            quote: entry.quoteText,
            prefix: entry.prefixContext,
            suffix: entry.suffixContext
        )
        jumpFromCatalogOverlay(targetChapter, textOffset: entry.utf16Location, anchor: annotationAnchor)
    }

    private func seekVisibleChapter(to offset: Int) {
        pendingBookmarkJump = nil
        pendingBookmarkShouldMaterialize = true
        textNavigation.begin(chapterID: viewModel.currentChapter.id, offset: offset)
    }

    /// 当前章分页坐标的快照（为空表示还没分页）；书签跳转与回填都靠它换算。
    private var currentBookmarkPageRanges: [ReaderPageRange] {
        let context = currentVisibleChapterContext
        let snapshotKey = currentBookmarkPageRangeSnapshot.chapterURL
        let visibleKey = normalizedChapterURLMatchText(context.chapterURL)
        let canonicalKey = normalizedChapterURLMatchText(canonicalBookmarkChapterURL(for: context))
        guard !snapshotKey.isEmpty, snapshotKey == visibleKey || snapshotKey == canonicalKey else {
            return []
        }
        return currentBookmarkPageRangeSnapshot.pageRanges
    }

    private func visibleCatalogChapter(for context: ReaderVisibleChapterContext) -> ChapterItem? {
        if context.chapterID == viewModel.currentChapter.id {
            return viewModel.currentChapter
        }
        if let offset = viewModel.catalogSnapshot.firstOffsetByID[context.chapterID],
           viewModel.catalogSnapshot.chapters.indices.contains(offset) {
            return viewModel.catalogSnapshot.chapters[offset]
        }
        return nil
    }

    private func canonicalBookmarkChapterURL(for context: ReaderVisibleChapterContext) -> String {
        visibleCatalogChapter(for: context)?.url ?? context.chapterURL
    }

    private func visibleBookmarkAddPayload(for context: ReaderVisibleChapterContext) -> (range: ReaderPageRange, text: String)? {
        if context.chapterID == viewModel.currentChapter.id,
           readerDisplayKey == readerTextUpdateKey,
           !readerDisplayText.isEmpty {
            let ranges = currentBookmarkPageRanges
            if ranges.indices.contains(currentPage),
               ranges[currentPage].length > 0,
               ranges[currentPage].location < readerDisplayText.utf16.count {
                return (ranges[currentPage], readerDisplayText)
            }
        }
        return viewportReader.host?.bookmarkPageSnapshot(
            forChapterID: context.chapterID,
            sourceID: context.sourceID,
            chapterIndex: context.chapterIndex,
            pageIndex: currentPage
        )
    }

    private func bookmarkDestination(_ bookmark: BookmarkEntry) -> ReaderBookmarkController.Destination? {
        guard bookmark.bookID == viewModel.bookID, readerDisplayKey == readerTextUpdateKey,
              currentBookmarkPageRangeSnapshot.chapterURL == normalizedChapterURLMatchText(viewModel.currentChapter.url)
        else { return nil }
        return ReaderBookmarkController.destination(
            for: bookmark, layout: currentBookmarkPageRangeSnapshot, text: readerDisplayText
        )
    }

    private func jumpToBookmark(_ bookmark: BookmarkEntry) {
        let openedFromCatalog = activePanel == .catalog || renderedPanel == .catalog
        if openedFromCatalog && catalogSession.isExiting { return }
        pendingJumpToLastPage = false
        let key = normalizedChapterURLMatchText(bookmark.chapterURL)
        if key == normalizedChapterURLMatchText(viewModel.currentChapter.url),
           key == normalizedChapterURLMatchText(currentVisibleChapterContext.chapterURL) {
            if openedFromCatalog {
                let frozenID = currentCatalogChapterID
                guard closeCatalogToReadingForJump() else { return }
                frozenCatalogChapterID = frozenID
            } else {
                closeChrome()
            }
            AppHaptics.selection()
            cancelCatalogJump()
            handleUserPageNavigation()
            catalogSearchText = ""
            if readerDisplayKey == readerTextUpdateKey,
               let offset = ReaderBookmarkController.textOffset(for: bookmark.anchor, in: readerDisplayText) {
                seekVisibleChapter(to: offset)
            } else {
                pendingBookmarkJump = bookmark
                pendingBookmarkShouldMaterialize = true
                applyPendingBookmarkJump()
            }
            return
        }
        guard let chapter = viewModel.catalogSnapshot.firstURLMatch(bookmark.chapterURL), !chapter.isVolume else {
            Task { await showToast("书签章节不存在") }
            return
        }
        if bookmark.anchor.isResolved {
            jumpFromCatalogOverlay(chapter, textOffset: bookmark.anchor.utf16Offset, anchor: bookmark.anchor)
        } else {
            jumpFromCatalogOverlay(chapter, legacyBookmark: bookmark)
        }
    }

    // 加载完成和分页回调可能先后到达。目标章节就绪后只消费一次，避免再次排版时把用户拉回。
    private func applyPendingBookmarkJump() {
        guard let bookmark = pendingBookmarkJump, let destination = bookmarkDestination(bookmark) else { return }
        let shouldMaterialize = pendingBookmarkShouldMaterialize
        pendingBookmarkJump = nil
        pendingBookmarkShouldMaterialize = true
        if shouldMaterialize {
            materializeBookmarkAnchorIfNeeded(bookmark, destination: destination, text: readerDisplayText)
        }
        seekVisibleChapter(to: destination.offset)
    }

    /// 旧书签（迁移后 `utf16Offset == -1`）打开时回填：用目标章当前分页把页码换算成页首偏移。
    /// 回填前仍按页码跳，与升级前一致；回填后即对排版免疫。
    private func materializeBookmarkAnchorIfNeeded(
        _ bookmark: BookmarkEntry,
        destination: ReaderBookmarkController.Destination,
        text: String
    ) {
        guard !bookmark.anchor.isResolved else { return }
        let anchor = BookmarkAnchorResolver.capture(in: text, utf16Offset: destination.offset)
        guard anchor.isResolved else { return }
        let bookID = viewModel.bookID
        let pageIndex = destination.pageIndex
        Task {
            let entry = ReaderBookmarkController.makeEntry(
                bookID: bookID,
                bookTitle: bookmark.bookTitle,
                chapterURL: bookmark.chapterURL,
                chapterTitle: bookmark.chapterTitle,
                pageIndex: pageIndex,
                anchor: anchor
            )
            // 先写新记录再删旧的：中途失败也只会多一条，不会凭空丢掉书签。
            do { try await container.bookmarkRepository.save(entry) } catch { return }
            try? await container.bookmarkRepository.remove(
                bookID: bookID,
                chapterURL: bookmark.chapterURL,
                pageIndex: bookmark.pageIndex,
                utf16Offset: BookmarkContentAnchor.unresolved
            )
            await loadBookmarks()
            await MainActor.run { syncBookmarkState() }
        }
    }

    private var canOfferCatalogJumpSourceSwitch: Bool {
        !viewModel.bookTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !viewModel.currentChapter.sourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func isTargetChapterAlreadyVisiblyRendered(_ chapter: ChapterItem) -> Bool {
        guard viewModel.content != nil,
              viewModel.issue == nil,
              viewModel.currentChapter.id == chapter.id,
              readerDisplayKey == readerTextUpdateKey,
              currentPageLocationChapterID == chapter.id,
              let visible = visibleChapterContext,
              visible.chapterID == chapter.id,
              visible.sourceID == chapter.sourceID else {
            return false
        }
        return true
    }

    private func isCatalogJumpTargetVisible(
        _ target: CatalogJumpTarget,
        selection: ReaderVisiblePageSelection
    ) -> Bool {
        selection.bookID == target.bookID
            && selection.chapterID == target.chapter.id
            && selection.sourceID == target.sourceID
            && viewModel.bookID == target.bookID
            && viewModel.currentChapter.id == target.chapter.id
            && viewModel.content != nil
            && viewModel.issue == nil
    }

    private func completeCatalogJumpIfVisible(selection: ReaderVisiblePageSelection?) {
        guard let target = activeCatalogJump,
              let phase = catalogJumpPhase,
              let selection else { return }
        switch phase {
        case .loading, .waitingForFirstFrame:
            guard isCatalogJumpTargetVisible(target, selection: selection) else { return }
            finishCatalogJumpReveal(generation: target.generation)
        case .failed:
            break
        }
    }

    private func finishCatalogJumpReveal(generation: Int) {
        guard activeCatalogJump?.generation == generation else { return }
        catalogJumpChromeRevealTask?.cancel()
        catalogJumpChromeRevealTask = nil
        catalogJumpSafetyTimeoutTask?.cancel()
        catalogJumpSafetyTimeoutTask = nil
        activeCatalogJump = nil
        catalogJumpPhase = nil
    }

    private func jumpFromCatalogOverlay(
        _ chapter: ChapterItem,
        textOffset: Int? = nil,
        anchor: BookmarkContentAnchor? = nil,
        legacyBookmark: BookmarkEntry? = nil,
        explicitRetry: Bool = false,
        materializesLegacyBookmark: Bool = true
    ) {
        guard !chapter.isVolume else { return }
        let openedFromCatalog = activePanel == .catalog || renderedPanel == .catalog
        // 单次意图锁（C2.5）：目录已进入退场阶段时，快速连点直接丢弃，绝不覆盖首次有效跳转或二次退场。
        if openedFromCatalog {
            guard !catalogSession.isExiting else { return }
            let frozenID = currentCatalogChapterID
            guard closeCatalogToReadingForJump() else { return }
            frozenCatalogChapterID = frozenID
        } else if !barsHidden || activePanel != nil {
            closeChrome()
        }
        AppHaptics.selection()
        let alreadyVisible = !explicitRetry && isTargetChapterAlreadyVisiblyRendered(chapter)
        cancelCatalogJump()
        pendingCatalogJumpSourceSwitch = nil
        let generation = catalogJumpGeneration
        slideLoad.pending = nil
        handleUserPageNavigation()
        if let textOffset {
            textNavigation.begin(chapterID: chapter.id, offset: textOffset, anchor: anchor)
        }
        pendingBookmarkJump = legacyBookmark
        pendingBookmarkShouldMaterialize = materializesLegacyBookmark

        if alreadyVisible {
            if let textOffset {
                seekVisibleChapter(to: textOffset)
            } else if legacyBookmark != nil {
                applyPendingBookmarkJump()
            }
            return
        }

        // 缓存标记只作预测：目标尚未可见时一律在目录下方铺实底同款纸张，避免旧正文闪现。
        // 显式重试不走缓存预测，立即展示加载态与取消/换源控件。
        let predictedCached = !explicitRetry && cachedChapterIDs.contains(chapter.id)
        let target = CatalogJumpTarget(
            generation: generation,
            bookID: viewModel.bookID,
            sourceID: chapter.sourceID.isEmpty ? viewModel.currentChapter.sourceID : chapter.sourceID,
            chapter: chapter,
            textOffset: textOffset,
            anchor: anchor,
            legacyBookmark: legacyBookmark,
            predictedCached: predictedCached,
            openedFromCatalog: openedFromCatalog
        )
        activeCatalogJump = target
        catalogJumpPhase = .loading(title: chapter.title, showsChrome: !predictedCached)

        if predictedCached {
            // 缓存命中若排版很快完成则直接淡出空白纸面；超过 120ms 仍未落页时展示章节名、进度、换源与取消。
            catalogJumpChromeRevealTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, activeCatalogJump?.generation == generation else { return }
                switch catalogJumpPhase {
                case .loading(let title, false):
                    catalogJumpPhase = .loading(title: title, showsChrome: true)
                case .waitingForFirstFrame(let title, false):
                    catalogJumpPhase = .waitingForFirstFrame(title: title, showsChrome: true)
                default:
                    break
                }
            }
        }

        catalogJumpTask = Task {
            await persistCurrentReaderProgress()
            guard !Task.isCancelled, generation == catalogJumpGeneration else { return }
            pendingJumpToLastPage = false
            let success = explicitRetry
                ? await viewModel.retryChapterJump(chapter, bookID: target.bookID)
                : await viewModel.jumpToChapter(chapter)
            guard !Task.isCancelled, generation == catalogJumpGeneration, !didRequestReaderExit else { return }
            catalogJumpTask = nil
            if success {
                let resolvedChapter = viewModel.currentChapter
                if resolvedChapter.id != target.chapter.id {
                    activeCatalogJump = CatalogJumpTarget(
                        generation: generation,
                        bookID: target.bookID,
                        sourceID: resolvedChapter.sourceID.isEmpty ? target.sourceID : resolvedChapter.sourceID,
                        chapter: resolvedChapter,
                        textOffset: target.textOffset,
                        anchor: target.anchor,
                        legacyBookmark: target.legacyBookmark,
                        predictedCached: target.predictedCached,
                        openedFromCatalog: target.openedFromCatalog
                    )
                    if let textOffset = target.textOffset {
                        textNavigation.begin(chapterID: resolvedChapter.id, offset: textOffset, anchor: target.anchor)
                    }
                }
                applyPendingBookmarkJump()
                let currentlyShowingChrome: Bool = {
                    switch catalogJumpPhase {
                    case .loading(_, let shows), .waitingForFirstFrame(_, let shows): return shows
                    case .failed, .none: return true
                    }
                }()
                catalogJumpPhase = .waitingForFirstFrame(title: resolvedChapter.title, showsChrome: currentlyShowingChrome)
                completeCatalogJumpIfVisible(selection: lastVisiblePageSelection)
                if activeCatalogJump?.generation == generation {
                    // 安全兜底：极端空章节若未触发新的页码选择回调，确保正文已绑定后不会永久卡在等待纸面。
                    catalogJumpSafetyTimeoutTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled, activeCatalogJump?.generation == generation else { return }
                        if viewModel.bookID == target.bookID,
                           viewModel.currentChapter.id == resolvedChapter.id,
                           viewModel.content != nil,
                           viewModel.issue == nil {
                            finishCatalogJumpReveal(generation: generation)
                        }
                    }
                }
            } else {
                pendingBookmarkJump = nil
                pendingBookmarkShouldMaterialize = true
                textNavigation.cancel()
                catalogJumpChromeRevealTask?.cancel()
                catalogJumpChromeRevealTask = nil
                catalogJumpSafetyTimeoutTask?.cancel()
                catalogJumpSafetyTimeoutTask = nil
                let failureMessage: String = {
                    if let issueMessage = viewModel.issue?.message.trimmingCharacters(in: .whitespacesAndNewlines),
                       !issueMessage.isEmpty {
                        return issueMessage
                    }
                    if let errorMessage = viewModel.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !errorMessage.isEmpty {
                        return errorMessage
                    }
                    return "《\(chapter.title)》暂时无法打开"
                }()
                catalogJumpPhase = .failed(title: chapter.title, message: failureMessage)
            }
        }
    }

    private func cancelCatalogJump() {
        catalogJumpGeneration += 1
        if catalogJumpTask != nil || activeCatalogJump != nil {
            pendingBookmarkJump = nil
            pendingBookmarkShouldMaterialize = true
            textNavigation.cancel()
        }
        catalogJumpTask?.cancel()
        catalogJumpTask = nil
        catalogJumpChromeRevealTask?.cancel()
        catalogJumpChromeRevealTask = nil
        catalogJumpSafetyTimeoutTask?.cancel()
        catalogJumpSafetyTimeoutTask = nil
        activeCatalogJump = nil
        catalogJumpPhase = nil
    }

    private func cancelCatalogJumpByUser() {
        let shouldReturnToCatalog = viewModel.content == nil
        cancelCatalogJump()
        viewModel.cancelReaderLoads()
        if shouldReturnToCatalog {
            openPanel(.catalog)
        }
    }

    private func retryCatalogJump() {
        guard let target = activeCatalogJump else { return }
        guard target.bookID == viewModel.bookID else {
            cancelCatalogJump()
            return
        }
        jumpFromCatalogOverlay(
            target.chapter,
            textOffset: target.textOffset,
            anchor: target.anchor,
            legacyBookmark: target.legacyBookmark,
            explicitRetry: true,
            materializesLegacyBookmark: target.legacyBookmark.map {
                $0.bookID == viewModel.bookID
                    && normalizedChapterURLMatchText($0.chapterURL) == normalizedChapterURLMatchText(target.chapter.url)
            } ?? true
        )
    }

    private var catalogJumpFailureIssue: ReaderIssue? {
        guard case .failed = catalogJumpPhase, let issue = viewModel.issue else { return nil }
        guard let target = activeCatalogJump else { return issue }
        guard target.bookID == viewModel.bookID else { return nil }
        if let failedID = issue.failedChapterID, failedID == target.chapter.id {
            return issue
        }
        if let failedURL = issue.failedChapterURL, chapterURLMatches(failedURL, target.chapter.url) {
            return issue
        }
        return issue.failedChapterID == nil && issue.failedChapterURL == nil ? issue : nil
    }

    private func handleCatalogJumpIssueAction(_ action: ReaderRecoveryAction) {
        switch action {
        case .retryFailedLoad:
            retryCatalogJump()
        case .switchSource:
            switchSourceFromCatalogJump()
        case .openCatalog:
            returnToCatalogFromJumpFailure()
        case .openLogin:
            presentLoginFlow()
        case .openPayment:
            presentPaymentConfirmation()
        case .reloadCatalog:
            Task { @MainActor in
                let ok = await viewModel.reloadCatalog()
                if ok, viewModel.issue == nil, viewModel.content != nil {
                    completeCatalogJumpAfterExternalRecovery()
                }
            }
        case .skipFailedChapter:
            Task { @MainActor in
                let ok = await viewModel.skipFailedChapter()
                if ok {
                    cancelCatalogJump()
                    closeChrome()
                } else {
                    presentToast("暂无可跳过章节")
                }
            }
        case .recoverFirstChapter:
            Task { @MainActor in
                let ok = await viewModel.recoverToFirstChapter()
                if ok {
                    cancelCatalogJump()
                    closeChrome()
                }
            }
        case .copyDiagnostics:
            copyDiagnosticsToPasteboard()
        case .dismiss:
            cancelCatalogJump()
            withAnimation(AppMotion.standard) {
                viewModel.dismissIssue()
            }
        case .closeReader:
            cancelCatalogJump()
            handleIssueAction(.closeReader)
        }
    }

    private func completeCatalogJumpAfterExternalRecovery() {
        guard let target = activeCatalogJump else {
            if catalogJumpPhase != nil { cancelCatalogJump() }
            return
        }
        guard target.bookID == viewModel.bookID,
              viewModel.content != nil,
              viewModel.issue == nil else {
            cancelCatalogJump()
            return
        }
        let resolvedChapter = viewModel.currentChapter
        let generation = target.generation
        if resolvedChapter.id != target.chapter.id {
            activeCatalogJump = CatalogJumpTarget(
                generation: generation,
                bookID: target.bookID,
                sourceID: resolvedChapter.sourceID.isEmpty ? target.sourceID : resolvedChapter.sourceID,
                chapter: resolvedChapter,
                textOffset: target.textOffset,
                anchor: target.anchor,
                legacyBookmark: target.legacyBookmark,
                predictedCached: target.predictedCached,
                openedFromCatalog: target.openedFromCatalog
            )
        }
        if chaptersRepresentSameChapter(resolvedChapter, target.chapter) {
            if let textOffset = target.textOffset {
                textNavigation.begin(chapterID: resolvedChapter.id, offset: textOffset, anchor: target.anchor)
            } else if let legacy = target.legacyBookmark {
                pendingBookmarkJump = legacy
                pendingBookmarkShouldMaterialize = legacy.bookID == viewModel.bookID
                    && normalizedChapterURLMatchText(legacy.chapterURL) == normalizedChapterURLMatchText(resolvedChapter.url)
                applyPendingBookmarkJump()
            }
        }
        catalogJumpPhase = .waitingForFirstFrame(title: resolvedChapter.title, showsChrome: true)
        completeCatalogJumpIfVisible(selection: lastVisiblePageSelection)
        if activeCatalogJump?.generation == generation {
            catalogJumpSafetyTimeoutTask?.cancel()
            catalogJumpSafetyTimeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, activeCatalogJump?.generation == generation else { return }
                if viewModel.bookID == target.bookID,
                   viewModel.currentChapter.id == resolvedChapter.id,
                   viewModel.content != nil,
                   viewModel.issue == nil {
                    finishCatalogJumpReveal(generation: generation)
                }
            }
        }
    }

    private func returnToCatalogFromJumpFailure() {
        cancelCatalogJump()
        pendingCatalogJumpSourceSwitch = nil
        openPanel(.catalog)
    }

    private var isSwitchingSourceFromCatalogJump: Bool {
        pendingCatalogJumpSourceSwitch != nil
    }

    private func catalogJumpFailureActionDescriptors(for actions: [ReaderRecoveryAction]) -> [ReaderActionDescriptor] {
        actions.map { action in
            ReaderActionDescriptor(
                title: ReaderCatalogJumpRecoveryPolicy.displayTitle(for: action),
                systemImage: issueSystemImage(for: action),
                role: action == .closeReader ? .destructive : nil,
                prominence: issueProminence(for: action),
                accessibilityIdentifier: ReaderCatalogJumpRecoveryPolicy.accessibilityIdentifier(for: action)
            ) {
                handleCatalogJumpIssueAction(action)
            }
        }
    }

    private func switchSourceFromCatalogJump() {
        guard canOfferCatalogJumpSourceSwitch, let target = activeCatalogJump else { return }
        let failureMessage: String? = {
            if case .failed(_, let message) = catalogJumpPhase { return message }
            return nil
        }()
        let context = CatalogJumpSourceSwitchContext(
            originalBookID: target.bookID,
            originalSourceID: target.sourceID,
            targetChapter: target.chapter,
            targetTextOffset: target.textOffset,
            targetAnchor: target.anchor,
            targetLegacyBookmark: target.legacyBookmark,
            failureMessage: failureMessage
        )
        // 只中止在途加载并失效旧代次，保留当前目标章的不透明空白纸面留在底层，
        // 避免点「换源」时突然退回上一章缓存正文或弹出旧正文工具栏。
        catalogJumpGeneration += 1
        catalogJumpTask?.cancel()
        catalogJumpTask = nil
        catalogJumpChromeRevealTask?.cancel()
        catalogJumpChromeRevealTask = nil
        catalogJumpSafetyTimeoutTask?.cancel()
        catalogJumpSafetyTimeoutTask = nil
        pendingBookmarkJump = nil
        pendingBookmarkShouldMaterialize = true
        textNavigation.cancel()
        viewModel.cancelReaderLoads()
        pendingCatalogJumpSourceSwitch = context
        catalogJumpPhase = .failed(
            title: target.chapter.title,
            message: failureMessage ?? "已暂停加载，可换源、重试或返回目录"
        )
        presentSourceSwitchPanel()
    }

    private func handleCatalogJumpSourceSwitchCompleted(toastMessage: String) {
        guard let switchContext = pendingCatalogJumpSourceSwitch else {
            closeChrome()
            presentToast(toastMessage)
            return
        }
        pendingCatalogJumpSourceSwitch = nil
        if let matched = resolveTargetChapterInSwitchedSource(
            target: switchContext.targetChapter,
            in: viewModel.chapters
        ) {
            let reboundLegacyBookmark: BookmarkEntry?
            let shouldMaterializeLegacy: Bool
            if let legacy = switchContext.targetLegacyBookmark {
                let sameTarget = legacy.bookID == viewModel.bookID
                    && normalizedChapterURLMatchText(legacy.chapterURL) == normalizedChapterURLMatchText(matched.url)
                if sameTarget {
                    reboundLegacyBookmark = legacy
                    shouldMaterializeLegacy = true
                } else {
                    reboundLegacyBookmark = BookmarkEntry(
                        bookID: viewModel.bookID,
                        bookTitle: viewModel.bookTitle,
                        chapterURL: matched.url,
                        chapterTitle: matched.title,
                        pageIndex: legacy.pageIndex,
                        createdAt: legacy.createdAt,
                        updatedAt: legacy.updatedAt,
                        anchor: legacy.anchor
                    )
                    shouldMaterializeLegacy = false
                }
            } else {
                reboundLegacyBookmark = nil
                shouldMaterializeLegacy = true
            }

            if viewModel.currentChapter.id == matched.id,
               viewModel.content != nil,
               viewModel.issue == nil {
                cancelCatalogJump()
                closeChrome()
                if let textOffset = switchContext.targetTextOffset {
                    textNavigation.begin(chapterID: matched.id, offset: textOffset, anchor: switchContext.targetAnchor)
                } else if let legacy = reboundLegacyBookmark {
                    pendingBookmarkJump = legacy
                    pendingBookmarkShouldMaterialize = shouldMaterializeLegacy
                    applyPendingBookmarkJump()
                }
                presentToast(toastMessage)
            } else {
                // 先同步发起新源目标章跳转与定位恢复，Toast 独立显示且不阻塞业务流程。
                jumpFromCatalogOverlay(
                    matched,
                    textOffset: switchContext.targetTextOffset,
                    anchor: switchContext.targetAnchor,
                    legacyBookmark: reboundLegacyBookmark,
                    materializesLegacyBookmark: shouldMaterializeLegacy
                )
                presentToast(toastMessage)
            }
        } else {
            // 新源无法可靠匹配原目标章：不沿用旧 URL，也不盲目套数字索引，打开新源目录供选择。
            cancelCatalogJump()
            openPanel(.catalog)
            presentToast("\(toastMessage)，请在目录中选择《\(switchContext.targetChapter.title)》")
        }
    }

    private func restoreCatalogJumpFailureAfterCancelledSourceSwitchIfNeeded(closingPanel: ReaderPanel?) {
        guard closingPanel == .sourceSwitch,
              let switchContext = pendingCatalogJumpSourceSwitch,
              viewModel.bookID == switchContext.originalBookID else {
            return
        }
        pendingCatalogJumpSourceSwitch = nil
        withAnimation(readerChromeAnimation) {
            if activeCatalogJump == nil {
                catalogJumpGeneration += 1
                activeCatalogJump = CatalogJumpTarget(
                    generation: catalogJumpGeneration,
                    bookID: switchContext.originalBookID,
                    sourceID: switchContext.originalSourceID,
                    chapter: switchContext.targetChapter,
                    textOffset: switchContext.targetTextOffset,
                    anchor: switchContext.targetAnchor,
                    legacyBookmark: switchContext.targetLegacyBookmark,
                    predictedCached: false,
                    openedFromCatalog: true
                )
            }
            catalogJumpPhase = .failed(
                title: switchContext.targetChapter.title,
                message: switchContext.failureMessage ?? "已取消换源，可重试加载或返回目录"
            )
            barsHidden = true
        }
    }

    /// 换源后在新源目录中按现有章节匹配规则重新解析目标章：
    /// 不复用旧源 URL，不无条件套用数字索引；无法可靠匹配时返回 nil 交由目录选择。
    private func resolveTargetChapterInSwitchedSource(
        target: ChapterItem,
        in chapters: [ChapterItem]
    ) -> ChapterItem? {
        let readable = chapters.filter { !$0.isVolume }
        guard !readable.isEmpty else { return nil }

        let targetNormalized = normalizedBookMatchText(target.title)
        let targetMainTitle = chapterMainTitle(from: target.title)
        let targetSerial = chapterSerialNumber(from: target.title)

        // 1. 精确规范化章名匹配（唯一命中，或重名时有同索引印证）
        if !targetNormalized.isEmpty {
            let exactMatches = readable.filter { normalizedBookMatchText($0.title) == targetNormalized }
            if exactMatches.count == 1 {
                return exactMatches[0]
            }
            if exactMatches.count > 1, let indexed = exactMatches.first(where: { $0.index == target.index }) {
                return indexed
            }
        }

        // 2. 去掉章号前缀后的主标题精确匹配
        if !targetMainTitle.isEmpty {
            let mainMatches = readable.filter { chapterMainTitle(from: $0.title) == targetMainTitle }
            if mainMatches.count == 1 {
                return mainMatches[0]
            }
            if mainMatches.count > 1, let targetSerial,
               let serialHit = mainMatches.first(where: { chapterSerialNumber(from: $0.title) == targetSerial }) {
                return serialHit
            }
        }

        // 3. 章节序号匹配（如「第12章」「第十二章」）
        if let targetSerial {
            let serialMatches = readable.filter { chapterSerialNumber(from: $0.title) == targetSerial }
            if serialMatches.count == 1 {
                return serialMatches[0]
            }
        }

        // 4. 同索引位置仅在标题存在包含相似度时接受，绝不盲目套用纯数字序号
        if chapters.indices.contains(target.index) {
            let candidate = chapters[target.index]
            if !candidate.isVolume, !targetNormalized.isEmpty {
                let candidateNormalized = normalizedBookMatchText(candidate.title)
                if !candidateNormalized.isEmpty,
                   min(targetNormalized.count, candidateNormalized.count) >= 2,
                   (targetNormalized.contains(candidateNormalized) || candidateNormalized.contains(targetNormalized)) {
                    return candidate
                }
            }
        }

        return nil
    }

    private var sourceSwitchPanelContent: some View {
        ReaderSourceSwitchPanelContent(
            currentSourceID: viewModel.currentChapter.sourceID,
            bookTitle: viewModel.bookTitle,
            availableSources: viewModel.availableSources,
            unmatchedSources: viewModel.unmatchedAlternativeSources,
            retryingSourceID: viewModel.retryingSourceID,
            isLoadingSources: viewModel.isLoadingSources || isPreparingSourceSwitchSearch,
            isSwitchingSource: viewModel.isSwitchingSource,
            switchingSourceID: sourceSwitchingSourceID,
            searchProgress: viewModel.sourceSearchProgress,
            errorMessage: viewModel.sourceSearchErrorMessage,
            relaxAuthorMatch: Binding(
                get: { relaxSourceAuthorMatch },
                set: { newValue in
                    relaxSourceAuthorMatch = newValue
                    Task { await viewModel.loadAlternativeSources(forceRefresh: true) }
                }
            ),
            onStopSearch: {
                sourceSearchLaunchTask?.cancel()
                sourceSearchLaunchTask = nil
                isPreparingSourceSwitchSearch = false
                viewModel.cancelAlternativeSourceSearch()
            },
            onCancelSwitch: {
                sourceSwitchCancellationMessage = "已取消换源"
                sourceSwitchTask?.cancel()
            },
            onReload: {
                Task {
                    await viewModel.loadAlternativeSources(forceRefresh: true)
                }
            },
            onSelectSource: { source in
                guard !viewModel.isSwitchingSource else { return }
                viewModel.cancelAlternativeSourceSearch()
                sourceSwitchTask?.cancel()
                sourceSwitchCancellationMessage = "已取消换源"
                sourceSwitchingSourceID = source.id
                let switchingID = source.id
                sourceSwitchTask = Task { @MainActor in
                    defer {
                        sourceSwitchTask = nil
                        if sourceSwitchingSourceID == switchingID {
                            sourceSwitchingSourceID = nil
                        }
                    }
                    do {
                        let pageOffset = Double(currentPage)
                        let message = try await viewModel.switchToSource(
                            source,
                            preservedOffset: pageOffset
                        )
                        handleCatalogJumpSourceSwitchCompleted(toastMessage: message)
                    } catch is CancellationError {
                        if scenePhase == .active { await showToast(sourceSwitchCancellationMessage) }
                    } catch SourceSwitchCommitError.targetAlreadyExists {
                        // Target conflict alert presented via viewModel.sourceSwitchConflict
                    } catch {
                        logReaderEvent("sourceSwitch failed candidate=\(source.sourceID) book=\(source.bookName) error=\(error)")
                        await showToast("换源失败：\(error.localizedDescription)")
                    }
                }
            },
            onRateSource: { source, score in
                viewModel.rateAlternativeSource(source, score: score)
            },
            onDisableSource: { source in
                Task {
                    do {
                        try await viewModel.disableAlternativeSource(source)
                        await showToast("已禁用 \(source.sourceName)")
                    } catch {
                        await showToast("禁用失败：\(error.localizedDescription)")
                    }
                }
            },
            onLoginSource: { sourceID, preferredURL in
                SourceSwitchAuthLauncher.openLogin(
                    sourceID: sourceID,
                    preferredURL: preferredURL,
                    dependencies: container.sourceSwitchAuthDependencies,
                    onMessage: { message in Task { await showToast(message) } },
                    onCompleted: {
                        if !viewModel.isLoadingSources,
                           viewModel.unmatchedAlternativeSources.contains(where: { $0.sourceID == sourceID }) {
                            await viewModel.retryUnmatchedAlternativeSource(sourceID: sourceID)
                        } else {
                            await viewModel.loadAlternativeSources(forceRefresh: true)
                        }
                    }
                )
            },
            onOpenOriginWebPage: { sourceID, preferredURL in
                SourceSwitchAuthLauncher.openOriginWebPage(
                    sourceID: sourceID,
                    preferredURL: preferredURL,
                    dependencies: container.sourceSwitchAuthDependencies,
                    onMessage: { message in Task { await showToast(message) } },
                    onDisableSource: {
                        try await viewModel.disableAlternativeSource(sourceID: sourceID)
                    },
                    onCompleted: {
                        if !viewModel.isLoadingSources,
                           viewModel.unmatchedAlternativeSources.contains(where: { $0.sourceID == sourceID }) {
                            await viewModel.retryUnmatchedAlternativeSource(sourceID: sourceID)
                        } else {
                            await viewModel.loadAlternativeSources(forceRefresh: true)
                        }
                    }
                )
            },
            onDisableUnmatchedSource: { item in
                Task {
                    do {
                        try await viewModel.disableAlternativeSource(sourceID: item.sourceID)
                        await showToast("已禁用 \(item.sourceName)")
                    } catch {
                        await showToast("禁用失败：\(error.localizedDescription)")
                    }
                }
            },
            onRetryUnmatchedSource: { item in
                Task {
                    if viewModel.isLoadingSources {
                        await showToast("正在搜索全部书源，请稍候或先点击停止")
                    } else {
                        await viewModel.retryUnmatchedAlternativeSource(sourceID: item.sourceID)
                    }
                }
            }
        )
        .onDisappear {
            viewModel.cancelAlternativeSourceSearch()
        }
    }

    private func toastOverlay(message: String) -> some View {
        VStack {
            Spacer()
            Text(message)
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, AppSpacing.standard)
                .padding(.vertical, 10)
                .background(Color(white: 0.16, opacity: 0.94))
                .clipShape(RoundedRectangle(cornerRadius: AppRadius.hud, style: .continuous))
                .padding(.bottom, barsHidden ? 28 : 90)
        }
        .transition(.opacity)
    }

    private var tutorialSteps: [ReaderTutorialStep] {
        [
            ReaderTutorialStep(
                title: "中间轻触显示工具栏",
                message: "轻触正文中间显示或收起工具栏，展开时可点左上角返回，或直接右滑退出。正文四向滑动可在「设置 → 手势」中自定义。"
            ),
            ReaderTutorialStep(
                title: "底部入口只做真实动作",
                message: "目录、缓存、设置、换源都在底部直达。右上角的更多里可以刷新正文、全文搜索和查看书籍详情，点击与滑动可在「设置 → 手势」中调整。"
            ),
            ReaderTutorialStep(
                title: "长按正文选字与划线",
                message: "开启「长按选字」后，长按正文即可复制、划线、写笔记、净化或搜词；工具条按钮与顺序均可在「设置 → 手势 → 选字工具」中自定义。"
            )
        ]
    }

    private func selectReaderFont(_ option: ReaderFontOption) {
        guard option.isAvailable else {
            Task { await showToast("当前设备未安装这个字体，请通过导入与管理添加字体文件。") }
            return
        }
        fontName = option.fontName
    }

    private var actualReaderTheme: ReaderThemeOption {
        appearance.readingTheme(for: readerPreferences, systemScheme: effectiveReaderColorScheme)
    }

    private var readerTheme: ReaderThemeOption {
        resolvedReaderAppearance.option
    }

    private func selectReaderTheme(_ theme: ReaderThemeOption) {
        // 兼容入口：按索引归类到「壁纸（纸张/图片）」或「纯色配色主题」，两者都不改明暗模式，仅写入当前明暗槽位。
        if let wallpaper = appearance.wallpapers.first(where: { $0.storageIndex == theme.storageIndex }) {
            selectReaderWallpaper(wallpaper, targetIsDark: actualReaderTheme.isDark)
        } else if let palette = appearance.colorTheme(forAnyBrightness: theme.storageIndex) {
            selectReaderColorTheme(palette, targetIsDark: actualReaderTheme.isDark)
        }
    }

    private func selectReaderColorTheme(_ theme: ReaderColorTheme, targetIsDark: Bool? = nil) {
        performWallpaperAction {
            _ = try await appearance.selectColorTheme(
                theme,
                for: readerPreferences,
                systemScheme: effectiveReaderColorScheme,
                targetIsDark: targetIsDark
            )
        }
    }

    private func selectReaderWallpaper(_ wallpaper: ReaderWallpaper, targetIsDark: Bool? = nil) {
        performWallpaperAction {
            _ = try await appearance.selectWallpaper(
                wallpaper,
                for: readerPreferences,
                targetIsDark: targetIsDark
            )
        }
    }

    private func setReaderPerBookAppearanceEnabled(_ enabled: Bool) {
        performWallpaperAction {
            try await readerPreferences.setPerBookAppearanceEnabled(enabled, using: appearance)
        }
    }

    private func performWallpaperAction(_ action: @escaping @MainActor () async throws -> Void) {
        wallpaperActionTask?.cancel()
        wallpaperActionTask = Task {
            do { try await action() }
            catch is CancellationError {}
            catch let required as PremiumRequiredError { wallpaperPaywallFeature = required.feature }
            catch { await showToast(error.localizedDescription) }
        }
    }

    private func toggleReaderNightTheme() {
        wallpaperActionTask?.cancel()
        appearance.toggleNight(for: readerPreferences, current: readerTheme, followsSystem: true)
    }

    private var resolvedReaderAppearance: ReaderResolvedAppearance {
        if let previewDark = previewingThemeSlotDark {
            return appearance.resolvedAppearance(for: readerPreferences.activeAppearanceSelection, isDark: previewDark)
        }
        return appearance.readingAppearance(for: readerPreferences, systemScheme: effectiveReaderColorScheme)
    }

    private var readerQuickThemeChoices: [ReaderQuickThemeChoice] {
        appearance.quickBackgroundChoices(for: resolvedReaderAppearance)
    }

    private var readerFontName: String {
        ReaderFontOption.normalizedFontName(fontName)
    }

    private var readerTextColor: Color {
        readerTheme.textColor
    }

    private var readerSubTextColor: Color {
        readerTheme.subTextColor
    }

    private var readerBackgroundColor: Color {
        readerTheme.fallbackBackgroundColor
    }

    private var readerAlignment: NSTextAlignment {
        switch alignmentRaw {
        case 1:
            return .center
        case 2:
            return .right
        case 3:
            return .justified
        default:
            return .left
        }
    }

    private var readerPreferredColorScheme: ColorScheme? {
        ReaderColorSchemeResolver.preferredScheme(
            isReaderChromeVisible: isReaderChromeVisible,
            activePanel: activePanel,
            renderedPanel: renderedPanel,
            statusBarStatus: statusBarStatus,
            autoDarkMode: autoDarkMode,
            readerThemeIsDark: readerTheme.isDark
        )
    }

    private var speechText: String {
        // Audiobook reads the full chapter text from the visible chapter or loaded content
        if let visibleContent = viewModel.contentForChapter(at: visibleChapterIndex) {
            // The cached display string belongs to the base chapter. During
            // buffered cross-chapter reading, use the visible chapter's text.
            let text = visibleChapterIndex == viewModel.chapterIndex
                ? displayedContent(from: visibleContent)
                : convertedReaderContent(visibleContent.readerDisplayableText, mode: effectiveFanjianMode)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
        }
        guard let content = viewModel.content else { return "" }
        return displayedContent(from: content)
    }

    /// 听书唯一入口：Reader 只负责用当前可见章节启动，
    /// 之后 Session 经独立章节源自己取章节。离开 ReaderView 不再停止播放。
    private func startReadAloudFromSelection(_ selection: ReaderRoleSelection, text: String) {
        guard consentGate.requireConsent(for: ttsProfileStore.activeProfile, retry: { startReadAloudFromSelection(selection, text: text) }) else { return }
        guard ttsProfileStore.activeProfile.isCredentialConfigurationComplete else {
            isShowingTTSConfigSheet = true
            return
        }
        let source = viewModel.makeReadAloudChapterSource(
            textTransform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original)
        guard let chapter = source.chapters.first(where: {
            $0.index == selection.chapterIndex && $0.chapterID == selection.chapterID && $0.sourceID == selection.sourceID
        }) else { return }
        beginFollowingSpeech()
        readAloudSession.startFromSource(context: source.context, source: source,
            startChapterIndex: chapter.index, initialTitle: chapter.title, initialText: text,
            startUTF16Offset: selection.range.location)
        Task { await refreshReadAloudResume() }
    }

    private func startReadAloudFromCurrentLocation() {
        guard consentGate.requireConsent(for: ttsProfileStore.activeProfile, retry: { startReadAloudFromCurrentLocation() }) else { return }
        readAloudStartRequestedAt = Date()
        beginFollowingSpeech()
        let chapterIndex = visibleChapterIndex
        let chapterTitle = (chapterIndex < viewModel.chapters.count) ? viewModel.chapters[chapterIndex].title : viewModel.currentChapter.title
        let text = speechText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // 必填凭据按 provider schema 统一检查（豆包等无 apiKey 的 provider 也能正常启动）
        if !ttsProfileStore.activeProfile.isCredentialConfigurationComplete {
            isShowingTTSConfigSheet = true
            return
        }

        // 用可见章节的 ID 判断 offset 归属（连续阅读时可见章与 currentChapter 可能不同）
        let visibleChapterID: String? = viewModel.chapters.indices.contains(chapterIndex)
            ? viewModel.chapters[chapterIndex].id
            : viewModel.currentChapter.id
        guard let visibleChapterID,
              let startOffset = ReadAloudReadingPosition.offset(
                chapterID: visibleChapterID, pageChapterID: currentPageLocationChapterID,
                pageOffset: currentPageLocation.textOffset, pageText: currentVisiblePageText,
                text: text, savedChapterID: viewModel.currentChapter.id,
                savedOffset: viewModel.initialTextOffset
              ) else {
            Task { await showToast("阅读位置尚未就绪，请稍后重试") }
            return
        }

        logReaderEvent("readAloud fromCurrentLocation chapter=\(chapterIndex) startOffset=\(startOffset) readerChapter=\(viewModel.chapterIndex)")
        let readAloudSource = viewModel.makeReadAloudChapterSource(
            textTransform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
        )
        readAloudSession.startFromSource(
            context: readAloudSource.context,
            source: readAloudSource,
            startChapterIndex: chapterIndex,
            initialTitle: chapterTitle,
            initialText: text,
            startUTF16Offset: startOffset
        )
        Task { await refreshReadAloudResume() }
    }

    // MARK: - speech-resume：默认“继续听”，显式“从当前位置听”保留
    // 持久化依赖由 RootView 在 App 启动时一次性绑定（只捕获 container），
    // Reader 只查本书进度 + 决策入口，不向全局 Session 注入任何捕获 viewModel 的闭包（P1）。

    /// 正在播的是否是本书（面板暂停按钮只暂停同书，跨书走切换决策）。
    private var isReadAloudPlayingCurrentBook: Bool {
        readAloudSession.isPlaying && readAloudSession.readAloudBookID == viewModel.bookID
    }

    private var readAloudResumeTitle: String {
        readAloudResumeProgress == nil ? "开始听书" : "继续听"
    }

    private var readAloudResumeSubtitle: String {
        guard let resume = readAloudResumeProgress else { return "继续听" }
        let title = resume.chapterTitle.isEmpty ? "第 \(resume.chapterIndex + 1) 章" : resume.chapterTitle
        return "继续听 · \(title)"
    }

    private func refreshReadAloudResume() async {
        // 只影响展示：换书后迟到的旧 fetch 不得覆盖新书缓存（P2）。
        let requestedBookID = viewModel.bookID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requestedBookID.isEmpty else {
            await MainActor.run { readAloudResumeProgress = nil }
            return
        }
        let progress = try? await container.readAloudProgressRepository.fetch(bookID: requestedBookID)
        await MainActor.run {
            guard requestedBookID == viewModel.bookID.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            readAloudResumeProgress = progress
        }
    }

    /// 默认入口：先读库再决策（P1），缓存只负责展示。
    /// 读库失败只提示重试、绝不降级为“从当前位置开始”，避免覆盖正确历史。
    /// 每次点击签发新代次票据：双击/换源/状态变化后，旧异步结果直接丢弃（P1 stale-result）。
    private func startReadAloudDefault() {
        readAloudStartGeneration &+= 1
        let ticket = ReadAloudStartTicket(generation: readAloudStartGeneration, bookID: viewModel.bookID)
        Task { @MainActor in
            let plan: ReadAloudStartPlan
            do {
                plan = try await ReadAloudStartResolver.plan(
                    currentBookID: ticket.bookID,
                    session: readAloudSession,
                    repository: container.readAloudProgressRepository
                )
            } catch {
                guard ticket.isCurrent(generation: readAloudStartGeneration, bookID: viewModel.bookID) else { return }
                await showToast("读取听书进度失败，请重试")
                return
            }
            guard ticket.isCurrent(generation: readAloudStartGeneration, bookID: viewModel.bookID) else { return }
            let decision = plan.decision
            let positionPreference = ReadAloudPositionPreference.current
            // 同章不同位置也需要选择，避免阅读到一半却自动恢复到旧听书记录的章首。
            let candidateResume = plan.resume ?? (decision == .resumePaused ? readAloudSession.currentResumeProgress : nil)
            let readingOffset = ReadAloudReadingPosition.offset(
                chapterID: visibleChapterID, pageChapterID: currentPageLocationChapterID,
                pageOffset: currentPageLocation.textOffset, pageText: currentVisiblePageText,
                text: speechText, savedChapterID: viewModel.currentChapter.id,
                savedOffset: viewModel.initialTextOffset
            )
            if positionPreference != .lastListened, candidateResume != nil,
               decision == .resumeStored || decision == .resumePaused, readingOffset == nil {
                await showToast("阅读位置尚未就绪，请稍后重试")
                return
            }
            if decision == .resumeStored || decision == .resumePaused, let resume = candidateResume,
               let readingOffset,
               viewModel.chapters.indices.contains(visibleChapterIndex),
               !viewModel.chapters[visibleChapterIndex].isVolume,
               ReadAloudReadingPosition.needsChoice(
                listeningChapter: resume.chapterIndex, listeningOffset: resume.textOffset,
                readingChapter: visibleChapterIndex,
                readingOffset: readingOffset,
                pageLength: currentVisiblePageText.utf16.count
               ) {
                switch ReadAloudPositionChoiceResolver.outcome(
                    plan: plan, candidateResume: resume, needsChoice: true,
                    preference: positionPreference) {
                case .startFromCurrent:
                    startReadAloudFromCurrentLocation()
                    return
                case .ask:
                    let listenTitle = resume.chapterTitle.isEmpty ? "第 \(resume.chapterIndex + 1) 章" : resume.chapterTitle
                    readAloudResumeProgress = resume
                    logReaderEvent("readAloud choice listenChapter=\(resume.chapterIndex) visibleChapter=\(visibleChapterIndex)")
                    readAloudPositionChoice = ReadAloudPositionChoice(
                        resume: resume,
                        listenTitle: listenTitle,
                        readingTitle: viewModel.chapters[visibleChapterIndex].title,
                        resumesPausedSession: decision == .resumePaused
                    )
                    return
                case .proceedStored:
                    break
                }
            }
            logReaderEvent("readAloud decision=\(decision) storedChapter=\(plan.resume?.chapterIndex ?? -1) storedOffset=\(plan.resume?.textOffset ?? -1) visibleChapter=\(visibleChapterIndex)")
            switch decision {
            case .none, .resumePaused:
                // 快路径不带进度：不覆盖展示缓存，避免“继续听·第 36 章”退化成“开始听书”（P2）。
                if decision == .resumePaused {
                    readAloudSession.resume()
                }
            case .resumeStored, .fromCurrentLocation:
                readAloudResumeProgress = plan.resume
                if decision == .resumeStored {
                    startReadAloudResume(with: plan.resume)
                } else {
                    startReadAloudFromCurrentLocation()
                }
            }
        }
    }

    private func resumeReadAloudFromLatestRecord() {
        let bookID = viewModel.bookID
        Task { @MainActor in
            let latest: ReadAloudProgressEntry?
            do {
                latest = try await container.readAloudProgressRepository.fetch(bookID: bookID)
            } catch {
                // 读库失败不能降级成“从当前位置听”：之后的保存会用更新的时间覆盖原来的听书历史。
                // 与主入口一致：提示重试，保留记录，不启动播放。
                guard bookID == viewModel.bookID else { return }
                await showToast("读取听书进度失败，请重试")
                return
            }
            guard bookID == viewModel.bookID else { return }
            readAloudResumeProgress = latest
            startReadAloudResume(with: latest)
        }
    }

    private func jumpToSavedListeningPosition() {
        if readerSpeechPosition != nil {
            closeChrome()
            returnToReadAloudPosition()
            return
        }
        readAloudStartGeneration &+= 1
        let ticket = ReadAloudStartTicket(generation: readAloudStartGeneration, bookID: viewModel.bookID)
        Task { @MainActor in
            do {
                let saved = try await container.readAloudProgressRepository.fetch(bookID: ticket.bookID)
                guard ticket.isCurrent(generation: readAloudStartGeneration, bookID: viewModel.bookID) else { return }
                let source = viewModel.makeReadAloudChapterSource(textTransform: .original)
                guard let saved, let descriptor = source.resolveResumeDescriptor(for: saved),
                      let chapter = viewModel.chapters[safe: descriptor.index] else {
                    await showToast("找不到上次听书的章节")
                    return
                }
                await persistCurrentReaderProgress()
                guard ticket.isCurrent(generation: readAloudStartGeneration, bookID: viewModel.bookID) else { return }
                autoReadSession.pause()
                slideLoad.pending = nil
                pendingJumpToLastPage = false
                let opened = await viewModel.jumpToChapter(chapter)
                guard !didRequestReaderExit,
                      ticket.isCurrent(generation: readAloudStartGeneration, bookID: viewModel.bookID) else { return }
                guard opened, viewModel.currentChapter.id == chapter.id, let content = viewModel.content else {
                    await showToast("暂时无法打开听书进度所在章节")
                    return
                }
                if !isDisplayedContentReady(for: content) { await updateReaderDisplayText() }
                guard !didRequestReaderExit, viewModel.currentChapter.id == chapter.id,
                      ticket.isCurrent(generation: readAloudStartGeneration, bookID: viewModel.bookID) else { return }
                let text = displayedContent(from: content)
                let target = ReadAloudAnchor.locate(
                    offset: saved.textOffset, anchor: saved.anchorText, prefix: saved.anchorPrefix,
                    savedLength: saved.chapterLength, in: text
                )
                seekVisibleChapter(to: min(max(target.offset, 0), max(text.utf16.count - 1, 0)))
                closeChrome()
            } catch {
                guard ticket.isCurrent(generation: readAloudStartGeneration, bookID: viewModel.bookID) else { return }
                await showToast("读取听书进度失败，请重试")
            }
        }
    }

    /// 从上次听到的位置继续：按 URL > ID > title > index 在最新目录定位，
    /// 用整章 UTF-16 offset 恢复到附近当前句。
    /// 入参优先使用启动决策时读取的最新值，回退读缓存展示值。
    private func startReadAloudResume(with resume: ReadAloudProgressEntry? = nil) {
        guard consentGate.requireConsent(for: ttsProfileStore.activeProfile, retry: { startReadAloudResume(with: resume) }) else { return }
        readAloudStartRequestedAt = Date()
        beginFollowingSpeech()
        if !ttsProfileStore.activeProfile.isCredentialConfigurationComplete {
            isShowingTTSConfigSheet = true
            return
        }
        guard let resume = resume ?? readAloudResumeProgress else {
            startReadAloudFromCurrentLocation()
            return
        }
        let readAloudSource = viewModel.makeReadAloudChapterSource(
            textTransform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
        )
        guard let target = readAloudSource.resolveResumeDescriptor(for: resume) else {
            startReadAloudFromCurrentLocation()
            return
        }
        // 有正文缓存时直接用当前 displayed 文本起播，避免多一次网络取章；
        // 否则 initialText=nil 走 source 异步加载，offset 依然精确恢复。
        let cachedText: String? = {
            // `displayedContent(from:)` 返回的是阅读器当前显示章节的文本，与传入参数无关；
            // 目标章不是当前显示章时直接用它，会把别的章节的文字按目标章的偏移去定位，
            // 表现为“显示第三章，实际从别处/从头读”。目标章不是当前章就走按章异步加载。
            guard target.chapterID == viewModel.currentChapter.id,
                  let visible = viewModel.contentForChapter(at: target.index) else { return nil }
            do {
                let text = displayedContent(from: visible)
                return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
            }
        }()
        logReaderEvent("readAloud resume target=\(target.index) title=\(target.title) storedOffset=\(resume.textOffset) usesDisplayedText=\(cachedText != nil) readerChapter=\(viewModel.chapterIndex)")
        if let cachedText {
            readAloudSession.startFromSource(
                context: readAloudSource.context,
                source: readAloudSource,
                startChapterIndex: target.index,
                initialTitle: target.title,
                initialText: cachedText,
                startUTF16Offset: resume.textOffset,
                resumeAnchor: resume.anchorText,
                resumeAnchorPrefix: resume.anchorPrefix,
                resumeChapterLength: resume.chapterLength
            )
        } else {
            readAloudSession.startFromSource(
                context: readAloudSource.context,
                source: readAloudSource,
                startChapterIndex: target.index,
                initialTitle: target.title,
                initialText: nil,
                startUTF16Offset: resume.textOffset,
                resumeAnchor: resume.anchorText,
                resumeAnchorPrefix: resume.anchorPrefix,
                resumeChapterLength: resume.chapterLength
            )
        }
    }

    private func exportBook(format: ReaderExportFormat) {
        guard viewModel.content != nil else {
            Task { await showToast("当前章节还没有正文") }
            return
        }
        closeActivePanel()
        exportPrompt = .scope(format)
    }

    private struct ExportContext {
        let bookID: String
        let format: ReaderExportFormat
        let title: String
        let author: String?
        let coverURL: String?
        let textTransform: Int
    }

    private struct ExportRecovery {
        let context: ExportContext
        let batch: BookExportPreparation.Batch
    }

    private enum ExportPrompt: Identifiable {
        case scope(ReaderExportFormat)
        case recovery(ExportRecovery)

        var id: String {
            switch self {
            case .scope: "scope"
            case .recovery: "recovery"
            }
        }
    }

    private enum ExportAction {
        case start(ReaderExportFormat, currentOnly: Bool)
        case retry(ExportRecovery)
        case partial(ExportRecovery)
    }

    private func startExport(format: ReaderExportFormat, currentOnly: Bool) {
        let chapter = viewModel.currentChapter
        let cached = viewModel.content.map { [chapter.id: $0] } ?? [:]
        let context = ExportContext(
            bookID: viewModel.bookID,
            format: format,
            title: currentOnly ? "\(viewModel.bookTitle) - \(chapter.title)" : viewModel.bookTitle,
            author: viewModel.bookAuthor,
            coverURL: currentOnly ? nil : viewModel.bookCoverURL,
            textTransform: effectiveFanjianMode
        )
        runExport {
            exportProgress = String(localized: "正在读取目录…")
            if currentOnly {
                let request = BookExportChapterRequest(chapter: chapter, nextChapterURL: nil, bookContext: [:])
                let chapters = try await BookExportPreparation.loadChapters(
                    requests: [request], textTransform: context.textTransform, cachedContent: cached,
                    onProgress: updateExportProgress, fetch: { try await fetchReaderChapter($0) }
                )
                try await presentExport(chapters: chapters, context: context)
            } else {
                let requests = try await viewModel.completeBookRequests()
                let batch = try await BookExportPreparation.collectChapters(
                    in: .init(requests: requests), textTransform: context.textTransform, cachedContent: cached,
                    onProgress: updateExportProgress, fetch: { try await fetchReaderChapter($0) }
                )
                try await finishWholeBookExport(batch, context: context)
            }
        }
    }

    private func fetchReaderChapter(_ request: BookExportChapterRequest, forceRefresh: Bool = false) async throws -> ChapterContentModel {
        try await container.fetchChapterContentUseCase.execute(
            sourceID: request.chapter.sourceID, chapterURL: request.chapter.url,
            nextChapterURL: request.nextChapterURL, forceRefresh: forceRefresh, chapterTitle: request.chapter.title,
            bookContext: request.bookContext, chapterVariables: request.chapter.ruleVariables,
            prepareDisplayRichText: false
        ).0
    }

    private func runExport(_ operation: @escaping @MainActor () async throws -> Void) {
        guard exportTask == nil else { return }
        isPreparingReaderExport = true
        exportTask = Task {
            defer {
                isPreparingReaderExport = false
                exportTask = nil
            }
            do {
                try await operation()
            } catch is CancellationError {
                await showToast("导出已取消")
            } catch {
                logReaderEvent("export failed error=\(error.localizedDescription)")
                await showToast("导出失败：\(error.localizedDescription)")
            }
        }
    }

    private func updateExportProgress(completed: Int, total: Int, chapter: String) {
        exportProgress = "\(completed) / \(total) · \(chapter)"
    }

    private func finishWholeBookExport(_ batch: BookExportPreparation.Batch, context: ExportContext) async throws {
        try Task.checkCancellation()
        guard context.bookID == viewModel.bookID else { return }
        if batch.failures.isEmpty {
            try await presentExport(chapters: batch.chapters, context: context)
        } else {
            exportPrompt = .recovery(ExportRecovery(context: context, batch: batch))
        }
    }

    private func chooseExportAction(_ action: ExportAction) {
        exportFollowUp = action
        exportPrompt = nil
    }

    private func continueExportAfterPrompt() {
        guard let action = exportFollowUp else { return }
        exportFollowUp = nil
        switch action {
        case .start(let format, let currentOnly):
            startExport(format: format, currentOnly: currentOnly)
        case .retry(let recovery):
            let context = recovery.context
            guard context.bookID == viewModel.bookID else { return }
            runExport {
                exportProgress = String(localized: "正在重试失败章节…")
                let batch = try await BookExportPreparation.collectChapters(
                    in: recovery.batch, textTransform: context.textTransform, onProgress: updateExportProgress
                ) { request in
                    try await fetchReaderChapter(request, forceRefresh: true)
                }
                try await finishWholeBookExport(batch, context: context)
            }
        case .partial(let recovery):
            runExport {
                exportProgress = String(localized: "正在生成部分导出文件…")
                try await presentExport(chapters: recovery.batch.chapters, context: recovery.context, partial: true)
            }
        }
    }

    private func presentExport(chapters: [BookExportChapter], context: ExportContext, partial: Bool = false) async throws {
        guard context.bookID == viewModel.bookID else { return }
        guard !chapters.isEmpty else { throw ReaderError.storageFailure("没有可导出的正文。") }
        let cover = context.format == .epub ? await loadExportCover(urlString: context.coverURL) : nil
        try Task.checkCancellation()
        let title = partial ? String(localized: "\(context.title)（部分导出）") : context.title
        let document = await Task.detached(priority: .userInitiated) {
            BookExportService.makeDocument(
                format: context.format, bookTitle: title, author: context.author, chapters: chapters,
                coverData: cover?.data, coverMediaType: cover?.mediaType
            )
        }.value
        try Task.checkCancellation()
        guard context.bookID == viewModel.bookID else { return }
        readerExportDocument = document
        isReaderExporterPresented = true
    }

    private func editAnnotation(id: String) {
        annotationController.beginEditingExistingAnnotation(
            id: id,
            bookID: viewModel.bookID,
            bookTitle: ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode),
            onUnavailable: { msg in Task { await showToast(msg) } }
        )
    }

    /// 在线阅读与整书导出共用系统文件选择器。
    private func exportAnnotations() {
        exportAnnotations(entries: annotationController.annotations)
    }

    private func exportAnnotation(id: String) {
        guard let entry = annotationController.annotations.first(where: {
            $0.id == id && $0.bookID == viewModel.bookID
        }) else {
            Task { await showToast("笔记已不存在") }
            return
        }
        exportAnnotations(entries: [entry])
    }

    private func exportAnnotations(entries: [BookAnnotationEntry]) {
        guard !isPreparingReaderExport, !isReaderExporterPresented else {
            Task { await showToast("正在准备导出，请稍候") }
            return
        }
        guard let document = BookExportService.makeAnnotationDocument(
            bookTitle: viewModel.bookTitle, author: viewModel.bookAuthor, entries: entries
        ) else {
            Task { await showToast("暂无划线或笔记") }
            return
        }
        readerExportDocument = document
        isReaderExporterPresented = true
    }

    private func dismissRecap() {
        recapTask?.cancel()
        recapTask = nil
        recapState = nil
    }

    private func loadExportCover(urlString: String?) async -> (data: Data, mediaType: String)? {
        guard let rawURL = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty, let url = URL(string: rawURL) else { return nil }
        do {
            let request = URLRequest(url: url, timeoutInterval: 8)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !data.isEmpty, let response = response as? HTTPURLResponse,
                  (200...299).contains(response.statusCode) else { return nil }
            return (data, response.mimeType ?? "image/jpeg")
        } catch {
            logReaderEvent("export cover skipped error=\(error.localizedDescription)")
            return nil
        }
    }

    private func applyVisiblePageUIState(
        _ selection: ReaderVisiblePageSelection,
        confirmed: ReaderVisiblePageSelection?
    ) {
        lastVisiblePageSelection = selection
        if currentPage != selection.pageIndex {
            currentPage = selection.pageIndex
        }
        if totalPages != selection.totalPages {
            totalPages = selection.totalPages
        }
        visibleChapterContext = ReaderVisibleChapterContext(selection: selection)
        if let confirmed {
            currentVisiblePageText = confirmed.location.pageText
            currentPageLocation = confirmed.location
            currentPageLocationChapterID = confirmed.chapterID
        }
    }

    private func applyPendingScrollSelectionIfNeeded() {
        guard let pending = scrollRuntime.pendingSettledSelection else { return }
        let confirmed = scrollRuntime.pendingConfirmedSelection
        scrollRuntime.pendingSettledSelection = nil
        scrollRuntime.pendingConfirmedSelection = nil
        applyVisiblePageUIState(pending, confirmed: confirmed)
    }

    private func handleVisiblePageSelection(_ selection: ReaderVisiblePageSelection) {
        guard selection.bookID == viewModel.bookID else { return }
        if !hasRenderedFirstPage {
            hasRenderedFirstPage = true
        }
        liveScrollStatus.update(
            chapterTitle: selection.chapterTitle,
            chapterIndex: selection.chapterIndex,
            pageIndex: selection.pageIndex,
            totalPages: selection.totalPages
        )
        if let edge = scrollEdgeLoad, edge.sourceID != selection.chapterID, !selection.isRestoringClampedPosition {
            edge.task.cancel()
            scrollEdgeLoad = nil
            viewportReader.host?.cancelEdgeTap()
        }
        let defersSwiftUIState = readerPreferences.turnPageType == 3
            && selection.isActivelyScrolling
            && barsHidden
            && activePanel == nil
            && activeCatalogJump == nil
            && pendingBookmarkJump == nil
            && textNavigation.pending == nil
        maybeAcceleratePrefetch(
            chapterIndex: selection.chapterIndex,
            pageIndex: selection.pageIndex,
            totalPages: selection.totalPages
        )
        completeCatalogJumpIfVisible(selection: selection)
        let selectionKey = "\(selection.id.id)|\(selection.totalPages)|\(selection.location.textOffset)|\(ReaderScrollSublinePosition.quantizedLineOffsetFraction(selection.location.lineOffsetFraction) ?? -1)|\(ReaderScrollSublinePosition.quantizedChapterHeaderOffset(selection.location.chapterHeaderOffset) ?? -1)|\(selection.isRestoringClampedPosition ? 1 : 0)"
        let isDuplicateSelection = selectionKey == scrollRuntime.lastVisiblePageSelectionKey
        scrollRuntime.lastVisiblePageSelectionKey = selectionKey
        if !isDuplicateSelection {
            logReaderEvent("pageChanged chapterIndex=\(selection.chapterIndex) page=\(selection.pageIndex + 1)/\(max(selection.totalPages, 1)) title=\(selection.chapterTitle)")
        }
        if let target = activeCatalogJump, !isCatalogJumpTargetVisible(target, selection: selection) {
            applyVisiblePageUIState(selection, confirmed: nil)
            return
        }
        if pendingBookmarkJump != nil || textNavigation.pending != nil {
            applyVisiblePageUIState(selection, confirmed: nil)
            return
        }
        var confirmedSelection: ReaderVisiblePageSelection?
        switch scrollRuntime.progressCommitGate.receive(selection) {
        case .suppress:
            break
        case .deferWhileScrolling(let confirmed), .commit(let confirmed):
            confirmedSelection = confirmed
            viewModel.confirmActualReadingIfVisible(
                bookID: selection.bookID,
                sourceID: selection.sourceID,
                deferTimestampRefresh: confirmed.isActivelyScrolling
            )
            let update = progressUpdate(for: confirmed)
            viewportReader.confirm(confirmed.viewportIdentity, layoutSignature: update.layoutSignature)
            viewModel.acceptConfirmedProgress(
                chapterID: confirmed.chapterID,
                chapterURL: confirmed.chapterURL,
                chapterTitle: confirmed.chapterTitle,
                chapterIndex: confirmed.chapterIndex,
                sourceID: confirmed.sourceID,
                update: update,
                deferWrite: confirmed.isActivelyScrolling
            )
        }
        if defersSwiftUIState {
            scrollRuntime.pendingSettledSelection = selection
            if let confirmedSelection {
                scrollRuntime.pendingConfirmedSelection = confirmedSelection
            }
        } else {
            scrollRuntime.pendingSettledSelection = nil
            scrollRuntime.pendingConfirmedSelection = nil
            applyVisiblePageUIState(selection, confirmed: confirmedSelection)
        }
        if !isDuplicateSelection || !selection.isActivelyScrolling {
            recenterPageWindowIfNeeded(
                around: selection.chapterIndex,
                keep: selection.id,
                isActivelyScrolling: selection.isActivelyScrolling
            )
        }
    }

    private func maybeAcceleratePrefetch(chapterIndex: Int, pageIndex: Int, totalPages: Int) {
        if readerPreferences.turnPageType == 3, pageIndex <= 1 {
            viewModel.ensurePreviousChapterVisible(before: chapterIndex)
        }
        if (totalPages > 1 || readerPreferences.turnPageType == 3), pageIndex >= max(totalPages - 2, 0) {
            viewModel.ensureNextChapterVisible(after: chapterIndex)
        }
        if totalPages > 1, pageIndex >= max(totalPages - 3, 0) {
            viewModel.acceleratePrefetchForFastReading()
        }
        let now = Date()
        defer {
            scrollRuntime.lastPageTurnAcceleration = (page: pageIndex, at: now)
        }
        guard let previous = scrollRuntime.lastPageTurnAcceleration else { return }
        guard previous.page != pageIndex else { return }
        guard now.timeIntervalSince(previous.at) < 2 else { return }
        viewModel.acceleratePrefetchForFastReading()
    }

    private func resetReaderPageStateForChapter() {
        scrollRuntime.pendingSettledSelection = nil
        scrollRuntime.pendingConfirmedSelection = nil
        liveScrollStatus.reset()
        if currentPage != 0 {
            currentPage = 0
        }
        if totalPages != 1 {
            totalPages = 1
        }
        currentPageLocationChapterID = nil
    }

    private func persistCurrentReaderProgress() async {
        flushVisibleProgressInBackground(reason: "persistCurrent")
    }

    private func progressUpdate(
        for selection: ReaderVisiblePageSelection, sample: MTSKReadScrollContainer.ViewportSample? = nil
    ) -> ReaderProgressUpdate {
        let resolvedLocation = selection.location
        let resolvedPage = selection.pageIndex
        let resolvedTotal = max(selection.totalPages, 1)
        let screenSize = resolvedLocation.screenSize.isUsable
            ? resolvedLocation.screenSize
            : currentReaderScreenSize()
        let mode: ReaderReadingMode = readerPreferences.turnPageType == 3 ? .verticalScroll : .paged
        let layoutSignature: String?
        if mode == .verticalScroll, screenSize.width > 0 {
            let revision = selection.displayedRevision.isEmpty
                ? ReaderScreenRevision.displayed(viewModel.contentRevision, mode: effectiveFanjianMode)
                : selection.displayedRevision
            layoutSignature = readerPreferences.scrollSublineLayoutSignature(
                fontName: readerFontName,
                screenWidth: screenSize.width,
                contentRevision: revision
            )
        } else {
            layoutSignature = nil
        }
        return ReaderProgressUpdate(
            pageIndex: resolvedPage,
            totalPages: resolvedTotal,
            paragraphIndex: resolvedLocation.paragraphIndex,
            textOffset: sample?.textOffset ?? resolvedLocation.textOffset,
            scrollOffset: Double(max(resolvedPage, 0)),
            progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: resolvedPage, totalPages: resolvedTotal),
            fontSize: fontSize,
            lineHeight: fontSize + lineSpacing,
            screenSize: screenSize,
            readingMode: mode,
            lineOffsetFraction: mode == .verticalScroll ? (sample.map { $0.lineOffsetFraction.map(Double.init) } ?? resolvedLocation.lineOffsetFraction) : nil,
            chapterHeaderOffset: mode == .verticalScroll ? (sample.map { $0.headerOffset.map(Double.init) } ?? resolvedLocation.chapterHeaderOffset) : nil,
            layoutSignature: layoutSignature
        )
    }

    private var currentVisibleChapterContext: ReaderVisibleChapterContext {
        visibleChapterContext ?? ReaderVisibleChapterContext(
            chapterID: viewModel.currentChapter.id,
            chapterURL: viewModel.currentChapter.url,
            chapterTitle: viewModel.currentChapter.title,
            chapterIndex: viewModel.chapterIndex,
            sourceID: viewModel.currentChapter.sourceID
        )
    }

    private var visibleChapterID: String {
        currentVisibleChapterContext.chapterID
    }

    private var visibleChapterIndex: Int {
        currentVisibleChapterContext.chapterIndex
    }

    private var visibleChapterTitle: String {
        currentVisibleChapterContext.chapterTitle
    }

    private func flushVisibleProgressInBackground(
        reason: String,
        notifyBookshelf: Bool = false,
        protectInBackground: Bool = false
    ) {
        guard let confirmed = scrollRuntime.progressCommitGate.selectionForFlush(), confirmed.bookID == viewModel.bookID else {
            return
        }
        logReaderEvent("\(reason) flushVisibleProgress chapterIndex=\(confirmed.chapterIndex) page=\(confirmed.pageIndex + 1)/\(max(confirmed.totalPages, 1))")
        if readerPreferences.turnPageType == 3, !scrollRuntime.progressCommitGate.isRestoringClampedPosition,
           activeCatalogJump == nil, pendingBookmarkJump == nil, textNavigation.pending == nil,
           confirmed.viewportIdentity == viewportReader.confirmed,
           let sample = viewportReader.sample(chapterID: confirmed.chapterID, pageIndex: confirmed.pageIndex,
                                              signature: progressUpdate(for: confirmed).layoutSignature) {
            viewModel.acceptConfirmedProgress(
                chapterID: confirmed.chapterID, chapterURL: confirmed.chapterURL, chapterTitle: confirmed.chapterTitle,
                chapterIndex: confirmed.chapterIndex, sourceID: confirmed.sourceID,
                update: progressUpdate(for: confirmed, sample: sample), deferWrite: true
            )
        }
        guard let saveTask = viewModel.flushConfirmedProgressInBackground(
            notifyBookshelfWhenSaved: notifyBookshelf
        ) else { return }
        #if canImport(UIKit)
        if protectInBackground {
            AppBackgroundTaskLease.run(name: "mtsk.reader.flush") {
                await saveTask.value
            }
        }
        #endif
    }

    private func recenterPageWindowIfNeeded(
        around chapterIndex: Int,
        keep pageID: ReaderPageID,
        isActivelyScrolling: Bool = false
    ) {
        guard chapterIndex != viewModel.pageWindowCenterChapterIndex else { return }
        if isActivelyScrolling,
           readerPreferences.turnPageType == 3,
           viewportReader.host?.hasScrollNeighborsLoaded(around: chapterIndex) == true {
            return
        }
        scrollRuntime.pageWindowRecenterTask?.cancel()
        logReaderEvent("recenterWindow scheduled center=\(chapterIndex) keep=\(pageID.id)")
        scrollRuntime.pageWindowRecenterTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            await viewModel.recenterPageWindow(around: chapterIndex)
            guard !Task.isCancelled else { return }
            logReaderEvent("recenterWindow done keep=\(pageID.id)")
        }
    }

    private func currentReaderScreenSize() -> ReaderScreenSize {
        #if canImport(UIKit)
        let size = activeScreen?.bounds.size ?? CGSize(width: 390, height: 844)
        return ReaderScreenSize(width: Double(size.width), height: Double(size.height))
        #else
        return .zero
        #endif
    }

    /// 书籍/章节 ID 可能是几 KB 的 base64（聚合书源），逐条日志拼接会拖慢主线程，
    /// 日志里只放前 24 个字符加一个稳定的短哈希，足够区分又不占空间。
    private static func shortLogID(_ id: String) -> String {
        guard id.count > 32 else { return id }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return "\(id.prefix(24))…#\(String(hash, radix: 16))"
    }

    private func logReaderEvent(_ message: String, storeInMemory: Bool = false) {
        container.logger.log(
            "bookID=\(Self.shortLogID(viewModel.bookID)) chapterIndex=\(visibleChapterIndex) chapterID=\(Self.shortLogID(visibleChapterID)) \(message)",
            category: "reader",
            storeInMemory: storeInMemory
        )
    }

    private func logReaderPageEvent(_ message: @autoclosure () -> String) {
        guard Self.isPageEventLoggingEnabled else { return }
        logReaderEvent(message(), storeInMemory: false)
    }

    private var timeText: String {
        ReaderPageInfoText.clock(clockTick)
    }

    private var shouldShowCompactStatus: Bool {
        // 分页/仿真/上下平移模式由 UIKit 阅读页自己画标题与页脚，这里必须让位，
        // 否则会出现两套页内信息（旧版重复显示 6/32 的根因）。
        usesSwiftUIStatusOverlay
            && barsHidden
            && activePanel == nil
            && catalogJumpPhase == nil
            && viewModel.content != nil
            && blockingIssue == nil
    }

    private var shouldShowTutorialNudge: Bool {
        false
    }

    private var readerGesturesEnabled: Bool {
        let enabled = barsHidden
            && activePanel == nil
            && catalogJumpPhase == nil
            && blockingIssue == nil
            && !viewModel.isLoading
            && !viewModel.isSwitchingSource
            && !isHandlingChapterTurn
        return enabled
    }

    private var blockingIssue: ReaderIssue? {
        guard let issue = viewModel.issue, issue.presentation == .blocking else { return nil }
        return issue
    }

    private var bannerIssue: ReaderIssue? {
        guard activePanel == nil, catalogJumpPhase == nil else { return nil }
        guard let issue = viewModel.issue, issue.presentation == .banner else { return nil }
        return issue
    }

    private func issueActions(for issue: ReaderIssue) -> [ReaderActionDescriptor] {
        issue.actions.map { action in
            ReaderActionDescriptor(
                title: action.rawValue,
                systemImage: issueSystemImage(for: action),
                role: action == .closeReader ? .destructive : nil,
                prominence: issueProminence(for: action)
            ) {
                handleIssueAction(action)
            }
        }
    }

    private func issueSystemImage(for action: ReaderRecoveryAction) -> String? {
        switch action {
        case .retryFailedLoad:
            return "arrow.clockwise"
        case .skipFailedChapter:
            return "forward.end"
        case .reloadCatalog:
            return "list.bullet.rectangle"
        case .openCatalog:
            return "list.bullet"
        case .switchSource:
            return "arrow.triangle.2.circlepath"
        case .recoverFirstChapter:
            return "text.book.closed"
        case .openLogin:
            return "person.crop.circle.badge.key"
        case .openPayment:
            return "cart"
        case .dismiss:
            return "xmark"
        case .closeReader:
            return "chevron.left"
        case .copyDiagnostics:
            return "doc.on.doc"
        }
    }

    private func issueProminence(for action: ReaderRecoveryAction) -> ReaderActionProminence {
        switch action {
        case .retryFailedLoad, .skipFailedChapter, .openCatalog, .switchSource, .openLogin, .openPayment:
            return .primary
        case .closeReader:
            return .plain
        default:
            return .secondary
        }
    }

    private func handleIssueAction(_ action: ReaderRecoveryAction) {
        switch action {
        case .retryFailedLoad:
            Task {
                // 用户在问题卡片上显式点重试：意图自证有效，不做代次校验。
                let success = await viewModel.retryLastFailedOperation(requireCurrentGeneration: false)
                if success, activePanel == .catalog {
                    closeChrome()
                }
            }
        case .reloadCatalog:
            Task {
                _ = await viewModel.reloadCatalog()
            }
        case .skipFailedChapter:
            Task {
                let success = await viewModel.skipFailedChapter()
                if success {
                    closeChrome()
                } else {
                    await showToast("暂无可跳过章节")
                }
            }
        case .openCatalog:
            openPanel(.catalog)
        case .switchSource:
            presentSourceSwitchPanel()
        case .recoverFirstChapter:
            Task {
                let success = await viewModel.recoverToFirstChapter()
                if success {
                    closeChrome()
                }
            }
        case .openLogin:
            presentLoginFlow()
        case .openPayment:
            presentPaymentConfirmation()
        case .dismiss:
            withAnimation(AppMotion.standard) {
                viewModel.dismissIssue()
            }
        case .closeReader:
            exitReader(reason: "issueClose")
        case .copyDiagnostics:
            copyDiagnosticsToPasteboard()
        }
    }

    private func issueURL(from message: String, prefix: String) -> URL? {
        guard let range = message.range(of: prefix) else { return nil }
        let tail = message[range.upperBound...]
        let raw = tail
            .split(whereSeparator: { $0.isWhitespace || $0 == "，" || $0 == "," })
            .first
            .map(String.init) ?? ""
        guard !raw.isEmpty else { return nil }
        return URL(string: raw)
    }

    private func presentLoginFlow() {
        Task {
            do {
                let source = try await currentStoredSource()
                // 恢复执行体随请求登记，由 SourceAuthenticationHost 凭一次性
                // 令牌执行；本页不再拥有 .sheet。
                let bookID = viewModel.bookID
                let chapterID = viewModel.currentChapter.id
                authCoordinator.requestLoginAndResume(
                    source: source,
                    reason: "正文加载需要登录或验证",
                    intent: AuthResumeIntent(
                        context: AuthResumeContext(bookID: bookID, chapterID: chapterID),
                        action: AuthResumeAction(kind: .retryReaderFailedOperation) { token in
                            // 令牌书源与实时书源不一致（已切换上下文）时跳过；
                            // 已自行 toast，Host 不再打扰。
                            do {
                                let current = try await currentStoredSource()
                                guard current.alias == token.sourceAlias else {
                                    await showToast("已切换上下文，不恢复之前的登录操作")
                                    return .skipped
                                }
                            } catch {
                                // 当前书源无法确认时仍尝试恢复失败章节；
                                // ReaderStore 的书籍绑定会拦截跨书旧记录。
                            }
                            let success = await viewModel.retryLastFailedOperation()
                            if success {
                                if catalogJumpPhase != nil {
                                    completeCatalogJumpAfterExternalRecovery()
                                } else if activePanel == .catalog {
                                    closeChrome()
                                }
                                return .resumed
                            }
                            if case .failed(let title, _) = catalogJumpPhase,
                               let updated = viewModel.issue?.message.trimmingCharacters(in: .whitespacesAndNewlines),
                               !updated.isEmpty {
                                catalogJumpPhase = .failed(title: title, message: updated)
                            }
                            return .failed
                        }
                    )
                )
            } catch {
                await showToast("无法打开登录：\(error.localizedDescription)")
            }
        }
    }

    private func presentPaymentConfirmation() {
        Task {
            do {
                let source = try await currentStoredSource()
                let paymentChapter: ChapterItem = {
                    if let failedJump = activeCatalogJump,
                       viewModel.issue?.failedChapterID == failedJump.chapter.id {
                        return failedJump.chapter
                    }
                    return viewModel.currentChapter
                }()
                let nextURL = nextChapterURLForAccessAction()
                // 对标 Android: AnalyzeRule.evalJS(payAction)
                // 在 JS 引擎中执行 payAction 脚本（可能包含 startBrowserAwait 等调用）
                let jsResult = try container.legadoAccessActionService.evaluatePayActionViaJS(
                    source: source.normalized,
                    chapterURL: paymentChapter.url,
                    chapterTitle: paymentChapter.title,
                    nextChapterURL: nextURL
                )
                // fallback：也预构建 HTTP 请求信息用于显示
                let request = try? container.legadoAccessActionService.payActionRequest(
                    source: source.normalized,
                    chapterURL: paymentChapter.url,
                    chapterTitle: paymentChapter.title,
                    nextChapterURL: nextURL
                )
                let issuePayURL = viewModel.issue
                    .flatMap { issueURL(from: $0.underlyingMessage, prefix: "payUrl=")?.absoluteString }
                pendingPaymentPayload = ReaderPaymentActionPayload(
                    source: source,
                    chapter: paymentChapter,
                    nextChapterURL: nextURL,
                    bookID: viewModel.bookID,
                    generation: viewModel.currentGeneration,
                    jsEvalResult: jsResult.rawResult.isEmpty ? nil : jsResult.rawResult,
                    requestURL: request?.url ?? issuePayURL,
                    method: request?.method
                )
            } catch {
                await showToast("无法准备购买/解锁：\(error.localizedDescription)")
            }
        }
    }

    private func handleReaderInlineAction(_ script: String, sourceID: String, chapterURL: String, chapterTitle: String) {
        autoReadSession.pause()
        let bookID = viewModel.bookID
        let bookTitle = viewModel.bookTitle
        let bookURL = viewModel.readerActionBookURL
        let selectedSourceID = viewModel.currentChapter.sourceID
        Task {
            do {
                let source = try await currentStoredSource()
                guard bookID == viewModel.bookID, selectedSourceID == viewModel.currentChapter.sourceID,
                      let legado = source.source.legadoSource,
                      [source.alias, source.bookSourceUrl, legado.bookSourceUrl, selectedSourceID].contains(sourceID) else { return }
                let service = container.legadoAccessActionService
                // A source action can perform synchronous HTTP; keep it off the UI thread.
                try await Task.detached(priority: .userInitiated) {
                    try service.performReaderInlineAction(source: legado, script: script,
                        bookURL: bookURL, bookTitle: bookTitle, chapterURL: chapterURL, chapterTitle: chapterTitle)
                }.value
            } catch {
                await showToast("无法打开评论：\(error.localizedDescription)")
            }
        }
    }

    private func currentStoredSource() async throws -> StoredSource {
        let sourceID = viewModel.currentChapter.sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sourceID.isEmpty,
           let source = try await container.sourceRepository.fetchSource(alias: sourceID) {
            return source
        }
        if !sourceID.isEmpty,
           let source = try await container.sourceRepository.fetchSource(bookSourceUrl: sourceID) {
            return source
        }
        throw ReaderError.invalidSource("找不到当前章节对应的书源")
    }

    /// 阅读期间把当前书源登记为前台书源，正文等规则里的 java.toast 才会显示
    /// （对标 Android toastOnUi）；后台搜索、书源检测仍只写日志。换源后跟随新书源。
    private func refreshReaderSourceContext() async {
        bookReviewContext = nil
        paragraphSource = nil
        legadoContentSource = nil
        let stored = try? await currentStoredSource()
        guard !Task.isCancelled else { return }
        let key = stored.map { stored in
            SourceScriptToastCenter.scopeKey(
                bookSourceUrl: stored.source.legadoSource?.bookSourceUrl ?? stored.bookSourceUrl,
                bookSourceName: stored.source.legadoSource?.bookSourceName ?? stored.source.sourceName
            )
        }
        updateSourceToastScope(key)
        guard let stored else { return }
        legadoContentSource = stored.normalized.legadoSource
        let context = await XBSCommunityContext.load(stored: stored, container: container)
        guard !Task.isCancelled else { return }
        bookReviewContext = context?.source.supportsBookReviews == true ? context : nil
        if let provider = container.jsSourceAwareRunner.paragraphProvider(stored.normalized) {
            paragraphSource = ReaderParagraphSource(sourceID: viewModel.currentChapter.sourceID, context: provider)
        } else if let context, context.source.paragraphRules != nil {
            paragraphSource = ReaderParagraphSource(sourceID: viewModel.currentChapter.sourceID, context: context)
        }
    }

    /// 段评目标：可见章 + 下一可读章。连续翻页不更新 currentChapter，
    /// 只绑当前章会让后续章节永远不发计数请求，所以目标必须跟可见章走；
    /// 下一章提前查好，跨章瞬间气泡就在。上一章不预查，靠缓存或翻回去时再查。
    private var paragraphReviewTargets: [ReaderParagraphReviewTarget] {
        guard let source = paragraphSource,
              source.sourceID == viewModel.currentChapter.sourceID else { return [] }
        let candidates = displayedPageWindowCandidates().filter {
            $0.bookID == viewModel.bookID && $0.sourceID == source.sourceID
        }
        let targetIndexes = Set(ReaderParagraphPrefetchPolicy.targetChapterIndexes(
            visibleIndex: visibleChapterIndex,
            currentIndex: viewModel.chapterIndex,
            candidateIndexes: candidates.map(\.chapterIndex)
        ))
        var targets: [ReaderParagraphReviewTarget] = []
        var seenChapterIDs: Set<String> = []
        for candidate in candidates where targetIndexes.contains(candidate.chapterIndex) {
            let layerChapterID = candidate.nativeChapterID ?? candidate.chapter.id
            guard seenChapterIDs.insert(layerChapterID).inserted else { continue }
            let text = candidate.nativeDisplayText ?? candidate.displayContent
            guard !text.isEmpty else { continue }
            targets.append(ReaderParagraphReviewTarget(
                entry: candidate.chapter,
                layerChapterID: layerChapterID,
                sourceID: candidate.sourceID,
                chapterIndex: candidate.chapterIndex,
                text: text,
                key: "\(viewModel.bookID)|\(source.sourceID)|\(layerChapterID)|\(candidate.contentRevision)|\(effectiveFanjianMode)"
            ))
        }
        // 页面窗口还没收录当前章时（刚打开、繁简转换未就绪）用已渲染正文兜底，
        // 保持首章段评的旧行为不退化；当前章已在候选里时不兜底，
        // 避免连续阅读后把打开时的首章又拉回目标。
        if targets.isEmpty,
           !candidates.contains(where: { $0.chapter.id == viewModel.currentChapter.id }),
           readerDisplayKey == readerTextUpdateKey, !readerDisplayText.isEmpty {
            let entry = viewModel.currentChapter
            targets.append(ReaderParagraphReviewTarget(
                entry: entry,
                layerChapterID: entry.id,
                sourceID: entry.sourceID,
                chapterIndex: viewModel.chapterIndex,
                text: readerDisplayText,
                key: "\(viewModel.bookID)|\(source.sourceID)|\(entry.id)|\(viewModel.contentRevision)|\(effectiveFanjianMode)"
            ))
        }
        return targets.sorted { $0.chapterIndex < $1.chapterIndex }
    }

    private var paragraphRequestID: String? {
        let targets = paragraphReviewTargets
        guard !targets.isEmpty else { return nil }
        return targets.map(\.key).joined(separator: "\n") + "#\(paragraphRetryNonce)"
    }

    private func loadParagraphReviews() async {
        guard let source = paragraphSource,
              source.sourceID == viewModel.currentChapter.sourceID else {
            paragraphLayers = [:]
            paragraphLayerKeys = [:]
            paragraphLayerOrder = []
            titleReviewsByChapter = [:]
            paragraphSelection = nil
            return
        }
        let targets = paragraphReviewTargets
        // 目标暂时为空（正文/转换未就绪）时保留缓存，等窗口就绪后任务会重跑。
        guard !targets.isEmpty else { return }
        let targetIDs = Set(targets.map(\.layerChapterID))
        // 跨书/换源的旧缓存直接清掉，避免气泡串书；同书最近读过的章节保留。
        let cachePrefix = "\(viewModel.bookID)|\(source.sourceID)|"
        paragraphLayerKeys = paragraphLayerKeys.filter { $0.value.hasPrefix(cachePrefix) }
        paragraphLayerOrder = ReaderParagraphPrefetchPolicy.updatedOrder(
            paragraphLayerOrder.filter { paragraphLayerKeys[$0] != nil || targetIDs.contains($0) },
            touching: targets.map(\.layerChapterID),
            keeping: targetIDs
        )
        let cachedIDs = Set(paragraphLayerOrder)
        paragraphLayers = paragraphLayers.filter { cachedIDs.contains($0.key) && $0.value.sourceID == source.sourceID }
        paragraphLayerKeys = paragraphLayerKeys.filter { cachedIDs.contains($0.key) }
        titleReviewsByChapter = titleReviewsByChapter.filter { cachedIDs.contains($0.key) }
        if let selection = paragraphSelection,
           !targets.contains(where: { $0.entry.url == selection.chapter.url && $0.chapterIndex == selection.chapter.index }) {
            paragraphSelection = nil
        }
        let context = source.context
        // 可见章优先，下一章随后预查，慢请求不挡眼前这一章的气泡。
        let orderedTargets = targets.sorted {
            let left = abs($0.chapterIndex - visibleChapterIndex)
            let right = abs($1.chapterIndex - visibleChapterIndex)
            return left == right ? $0.chapterIndex < $1.chapterIndex : left < right
        }
        for target in orderedTargets where paragraphLayerKeys[target.layerChapterID] != target.key {
            // 埋点：复测日志能直接核对每章是否发了计数请求、发的是哪一章。
            logReaderEvent("[paragraph] load chapterIndex=\(target.chapterIndex) chapterID=\(Self.shortLogID(target.layerChapterID)) visibleIndex=\(visibleChapterIndex) currentIndex=\(viewModel.chapterIndex)")
            let entry = target.entry
            let chapter = ParagraphReviewChapter(
                url: entry.url, title: entry.title, index: target.chapterIndex,
                book: viewModel.readerBookReviewMetadata, variables: entry.ruleVariables
            )
            // 计数失败不阻塞正文，也不记已成功：任务 id 只随目标章集合或手动刷新变化，
            // 所以失败章翻入可见、或点「刷新段评」时会重试，但不会原地无界重试。
            // 任务被窗口变化取消时同样不记，新任务会重试这一章。
            let counts: [ParagraphReviewChapter.Count]
            do {
                counts = try await context.counts(for: chapter)
            } catch {
                guard !Task.isCancelled else { return }
                paragraphLayers[target.layerChapterID] = nil
                titleReviewsByChapter[target.layerChapterID] = nil
                logReaderEvent("[paragraph] failed chapterIndex=\(target.chapterIndex) error=\(error.localizedDescription)")
                continue
            }
            guard !Task.isCancelled else { return }
            let byIndex = Dictionary(counts.map { ($0.index, $0) }, uniquingKeysWith: { _, last in last })
            titleReviewsByChapter[target.layerChapterID] = byIndex[-1].map {
                .summary(context: context, chapter: chapter, count: $0)
            }
            let marks = await ReaderParagraphMark.resolve(in: target.text, indexes: Set(byIndex.keys),
                                                          counts: byIndex.compactMapValues(\.count))
            guard !Task.isCancelled else { return }
            paragraphLayerKeys[target.layerChapterID] = target.key
            if marks.isEmpty {
                paragraphLayers[target.layerChapterID] = nil
            } else {
                let selected = $paragraphSelection
                paragraphLayers[target.layerChapterID] = ReaderParagraphLayer(
                    chapterID: target.layerChapterID, sourceID: target.sourceID, marks: marks
                ) { mark in
                    var tapped = mark
                    tapped.data = byIndex[mark.index]?.data
                    selected.wrappedValue = ReaderParagraphSelection(context: context, chapter: chapter, mark: tapped)
                }
            }
            logReaderEvent("[paragraph] loaded chapterIndex=\(target.chapterIndex) counts=\(counts.count) marks=\(marks.count)")
        }
    }

    private func openSourceChapterReviews() {
        guard !isOpeningSourceReviews, let source = legadoContentSource else { return }
        let service = container.legadoAccessActionService
        let book = viewModel.readerBookReviewMetadata
        let chapter = viewModel.currentChapter
        let chapterContext = ["url": chapter.url, "title": chapter.title, "index": String(chapter.index)]
        let failure = ShushanLoginProfile.isV6(source)
            ? String(localized: "暂时无法打开章评") : String(localized: "暂时无法打开书源功能")
        isOpeningSourceReviews = true
        Task {
            defer { isOpeningSourceReviews = false }
            let handled = (try? await Task.detached(priority: .userInitiated) {
                try service.performContentEvent(.clickCustomButton, source: source, book: book, chapter: chapterContext)
            }.value) == true
            if !handled { await showToast(failure) }
        }
    }

    private func updateSourceToastScope(_ key: String?) {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let desired: String? = trimmed.isEmpty ? nil : trimmed
        guard desired != sourceToastScopeKey else { return }
        if let sourceToastScope {
            container.sourceScriptToastCenter.endForegroundScope(sourceToastScope)
        }
        sourceToastScope = desired.map { container.sourceScriptToastCenter.beginForegroundScope(sourceKey: $0) }
        sourceToastScopeKey = desired
    }

    private func nextChapterURLForAccessAction() -> String? {
        let index = viewModel.chapterIndex + 1
        guard viewModel.chapters.indices.contains(index) else {
            return nil
        }
        let url = viewModel.chapters[index].url.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.isEmpty ? nil : url
    }

    private func paymentConfirmationMessage(for payload: ReaderPaymentActionPayload) -> String {
        var lines = [
            "章节：\(payload.chapter.title)",
            "书源：\(payload.source.normalized.sourceName)"
        ]
        if let jsResult = payload.jsEvalResult, !jsResult.isEmpty {
            // JS eval 返回了结果（对标 Android AnalyzeRule.evalJS 的返回值）
            if payload.jsResultIsAbsUrl {
                lines.append("脚本返回支付网址：\(jsResult)")
                lines.append("点击「在浏览器中完成支付」继续")
            } else if payload.jsResultIsTrue {
                lines.append("脚本执行成功，可刷新章节")
                lines.append("点击「已购买，刷新章节」继续")
            } else {
                lines.append("脚本结果：\(jsResult)")
            }
        } else if let requestURL = payload.requestURL, !requestURL.isEmpty {
            let method = payload.method?.rawValue ?? "GET"
            lines.append("请求：\(method) \(requestURL)")
        }
        lines.append("该操作可能触发扣费或解锁，请确认后执行。")
        return lines.joined(separator: "\n")
    }

    private func paymentConfirmationOptions(for payload: ReaderPaymentActionPayload) -> [ReaderActionChoiceOption] {
        // 对标 Android payAction() 的结果分支处理：
        //   isAbsUrl() → WebViewActivity（内置浏览器完成支付）
        //   isTrue()   → delContent + loadChapterList（自动刷新章节）
        if payload.jsResultIsAbsUrl {
            return [
                ReaderActionChoiceOption(
                    id: "openPayBrowser",
                    title: "在浏览器中完成支付",
                    systemImage: "safari",
                    action: {
                        deferredPaymentAction = .openBrowser(payload)
                        pendingPaymentPayload = nil
                    }
                )
            ]
        }
        if payload.jsResultIsTrue {
            return [
                ReaderActionChoiceOption(
                    id: "refreshPaidChapter",
                    title: "已购买，刷新章节",
                    systemImage: "arrow.clockwise",
                    action: {
                        deferredPaymentAction = .refreshAfterPaySuccess(payload)
                        pendingPaymentPayload = nil
                    }
                )
            ]
        }
        var options: [ReaderActionChoiceOption] = [
            ReaderActionChoiceOption(
                id: "executePayAction",
                title: isExecutingPaymentAction ? "执行中" : "执行 payAction",
                role: .destructive,
                isDisabled: isExecutingPaymentAction,
                action: {
                    deferredPaymentAction = .executePayAction(payload)
                    pendingPaymentPayload = nil
                }
            )
        ]
        if let url = payload.requestURL.flatMap(URL.init(string:)) {
            options.append(
                ReaderActionChoiceOption(
                    id: "openExternalPayURL",
                    title: "打开付款网页",
                    systemImage: "arrow.up.right.square",
                    action: {
                        deferredPaymentAction = .openExternalURL(url)
                        pendingPaymentPayload = nil
                    }
                )
            )
        }
        return options
    }

    private func runDeferredPaymentAction() {
        guard let action = deferredPaymentAction else { return }
        deferredPaymentAction = nil
        switch action {
        case .openBrowser(let payload):
            Task { await presentPayActionBrowser(payload) }
        case .refreshAfterPaySuccess(let payload):
            Task { await refreshChapterAfterPaySuccess(payload) }
        case .executePayAction(let payload):
            Task { await executePaymentAction(payload) }
        case .openExternalURL(let url):
            #if canImport(UIKit)
            UIApplication.shared.open(url)
            #endif
        }
    }

    private func executePaymentAction(_ payload: ReaderPaymentActionPayload) async {
        guard !isExecutingPaymentAction else { return }
        isExecutingPaymentAction = true
        pendingPaymentPayload = nil
        defer {
            isExecutingPaymentAction = false
        }
        do {
            let result = try await container.legadoAccessActionService.performPayAction(
                source: payload.source.normalized,
                chapterURL: payload.chapter.url,
                chapterTitle: payload.chapter.title,
                nextChapterURL: payload.nextChapterURL
            )
            let status = result.statusCode.map { "（\($0)）" } ?? ""
            await showToast("购买/解锁请求已执行\(status)")
            // 显式购买流程后的刷新：先验支付打开时的上下文（见下）。
            guard await shouldRefreshAfterPayment(payload) else { return }
            let success = await viewModel.retryLastFailedOperation(requireCurrentGeneration: false)
            if success {
                if catalogJumpPhase != nil {
                    completeCatalogJumpAfterExternalRecovery()
                } else if activePanel == .catalog {
                    closeChrome()
                }
            }
        } catch {
            await showToast("购买/解锁失败：\(error.localizedDescription)")
        }
    }

    // MARK: - payAction JS 闭环方法（对标 Android 完整流程）

    /// JS 返回 URL → 弹出内置浏览器完成支付（对标 Android startActivity<WebViewActivity>）
    ///
    /// 闭环：
    /// ```
    /// JS eval → URL result
    ///   → present SourceBrowserViewController (WKWebView)
    ///     → 用户完成支付操作
    ///       → 点击"确定"
    ///         → refetch 重请求 / outerHTML 回传
    ///           → 自动刷新章节内容
    /// ```
    @MainActor
    private func presentPayActionBrowser(_ payload: ReaderPaymentActionPayload) async {
        guard let urlString = payload.jsEvalResult ?? payload.requestURL else {
            await showToast("无法获取支付网址")
            return
        }
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let activeWindow = activeScene?.windows.first { $0.isKeyWindow } ?? activeScene?.windows.first
        guard let rootVC = activeWindow?.rootViewController else {
            await showToast("无法显示支付页面")
            return
        }
        let sourceKey = payload.source.cookiePartitionKey
        let sourceName = payload.source.normalized.sourceName

        // 使用与验证码相同的 SourceBrowserViewController，但标记为支付场景
        let vc = SourceBrowserViewController(
            url: urlString,
            title: "购买 - \(payload.chapter.title)",
            sourceKey: sourceKey.isEmpty ? nil : sourceKey,
            sourceName: sourceName,
            verificationEnable: true,
            refetchAfterSuccess: true,  // 支付完成后自动重试
            httpHandler: { rawURL in
                let service = self.container.legadoAccessActionService
                do {
                    let descriptor = try service.payActionRequest(
                        source: payload.source.normalized,
                        chapterURL: rawURL,
                        chapterTitle: nil,
                        nextChapterURL: nil
                    )
                    guard let urlRequest = payActionURLRequest(from: descriptor) else {
                        return SourceBrowserHTTPResult(body: "", headers: [:], statusCode: nil, finalURL: rawURL)
                    }
                    return performSynchronousPayActionRequest(
                        urlRequest,
                        descriptor: descriptor,
                        fallbackURL: rawURL
                    )
                } catch {
                    return SourceBrowserHTTPResult(body: "", headers: [:], statusCode: nil, finalURL: rawURL)
                }
            },
            completion: { _, action in
                Task { @MainActor in
                    switch action {
                    case .confirm:
                        // 支付完成 → 自动刷新章节（对标 Android delContent + loadChapterList）
                        await self.refreshChapterAfterPaySuccess(payload)
                    case .cancel:
                        break
                    default:
                        break
                    }
                }
            }
        )

        let nc = UINavigationController(rootViewController: vc)
        nc.modalPresentationStyle = UIModalPresentationStyle.fullScreen
        rootVC.present(nc, animated: true)
        #else
        await showToast("当前平台不支持内置浏览器")
        #endif
    }

    private func payActionURLRequest(from descriptor: RequestDescriptor) -> URLRequest? {
        guard var components = URLComponents(string: descriptor.url) else { return nil }
        if descriptor.method == .get, !descriptor.queryItems.isEmpty {
            let existing = components.queryItems ?? []
            components.queryItems = existing + descriptor.queryItems.map {
                URLQueryItem(name: $0.key, value: $0.value)
            }
        }
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = descriptor.method.rawValue
        request.timeoutInterval = container.environment.requestTimeout
        var headers = descriptor.headers.filter {
            $0.key.caseInsensitiveCompare(CookieManager.cookieJarHeader) != .orderedSame
        }
        headers = SourceCredentialPolicy.sanitizedHeaders(
            headers,
            for: descriptor,
            targetURL: url,
            environment: container.environment,
            cookieManager: CookieManager.shared
        )
        headers.forEach { key, value in
            request.setValue(value, forHTTPHeaderField: key)
        }
        if SourceCredentialPolicy.allowsCredentialAccess(
            to: url,
            request: descriptor,
            environment: container.environment,
            cookieManager: CookieManager.shared
        ) {
            CookieManager.shared.jar(for: descriptor.cookieOwner).applyCookies(to: &request, for: url)
        }
        if descriptor.method != .get {
            if let bodyData = descriptor.bodyData {
                request.httpBody = bodyData
            } else if !descriptor.bodyParams.isEmpty {
                var bodyComponents = URLComponents()
                bodyComponents.queryItems = descriptor.bodyParams.map {
                    URLQueryItem(name: $0.key, value: $0.value)
                }
                request.httpBody = bodyComponents.percentEncodedQuery?.data(using: .utf8)
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
                }
            }
        }
        return request
    }

    private func performSynchronousPayActionRequest(
        _ request: URLRequest,
        descriptor: RequestDescriptor,
        fallbackURL: String
    ) -> SourceBrowserHTTPResult {
        let semaphore = DispatchSemaphore(value: 0)
        let resultLock = NSLock()
        var result = SourceBrowserHTTPResult(body: "", headers: [:], statusCode: nil, finalURL: fallbackURL)
        let timeout = max(container.environment.requestTimeout, 1)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request) { data, response, _ in
            var resultBody = ""
            var resultHeaders: [String: String] = [:]
            var statusCode: Int?
            var finalURL = fallbackURL
            if let httpResponse = response as? HTTPURLResponse {
                resultHeaders = httpResponse.allHeaderFields.reduce(into: [String: String]()) { partial, entry in
                    partial[String(describing: entry.key)] = String(describing: entry.value)
                }
                statusCode = httpResponse.statusCode
                finalURL = httpResponse.url?.absoluteString ?? fallbackURL
                if let url = httpResponse.url ?? request.url,
                   SourceCredentialPolicy.allowsCredentialAccess(
                       to: url,
                       request: descriptor,
                       environment: container.environment,
                       cookieManager: CookieManager.shared
                   ) {
                    CookieManager.shared.jar(for: descriptor.cookieOwner).extractAndStoreCookies(from: httpResponse, for: url)
                }
            }
            if let data {
                let gb18030 = String.Encoding(
                    rawValue: CFStringConvertEncodingToNSStringEncoding(
                        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
                    )
                )
                resultBody = String(data: data, encoding: .utf8) ?? String(data: data, encoding: gb18030) ?? ""
            }
            resultLock.lock()
            result = SourceBrowserHTTPResult(
                body: resultBody,
                headers: resultHeaders,
                statusCode: statusCode,
                finalURL: finalURL
            )
            resultLock.unlock()
            semaphore.signal()
        }
        task.resume()
        if semaphore.wait(timeout: .now() + .milliseconds(Int(timeout * 1000))) == .timedOut {
            task.cancel()
        }
        resultLock.lock()
        let output = result
        resultLock.unlock()
        return output
    }

    /// JS 返回 truthy 或浏览器确认后 → 自动重试章节（对标 Android delContent + loadChapterList）
    ///
    /// Android 实现:
    /// ```kotlin
    /// ReadBook.curTextChapter = null
    /// BookHelp.delContent(book, chapter)
    /// loadChapterList(book)
    /// ```
    /// 支付回调刷新前校验：打开支付确认时捕获的书籍/代次仍是当前上下文
    /// 才允许自动刷新。支付确认是非瞬时操作（用户可能停留数分钟），期间
    /// 一次导航即应取消自动刷新，避免把旧章节内容重放到新上下文。
    private func shouldRefreshAfterPayment(_ payload: ReaderPaymentActionPayload) async -> Bool {
        guard viewModel.bookID == payload.bookID,
              viewModel.currentGeneration == payload.generation else {
            await showToast("已切换上下文，不自动刷新支付章节")
            return false
        }
        return true
    }

    private func refreshChapterAfterPaySuccess(_ payload: ReaderPaymentActionPayload) async {
        // 对标 Android BookHelp.delContent — 清除当前章节缓存
        // iOS 端通过强制重新加载实现等效行为：先刷新目录，再重试加载当前章节
        // 支付是非瞬时显式操作：先验打开时的上下文，已导航则跳过自动刷新。
        guard await shouldRefreshAfterPayment(payload) else { return }
        await showToast("购买成功，正在刷新章节...")
        // 先刷新目录（对标 Android loadChapterList）
        guard await viewModel.reloadCatalog(preservingFailedOperation: true) else { return }
        // 然后重试当前章节（对标 Android delContent 后自动加载）
        // 上下文已在入口校验；此处是同一支付回调内的显式刷新。
        let success = await viewModel.retryLastFailedOperation(requireCurrentGeneration: false)
        if success {
            presentToast("章节已刷新")
            if catalogJumpPhase != nil {
                completeCatalogJumpAfterExternalRecovery()
            } else if activePanel == .catalog {
                closeChrome()
            }
        } else {
            presentToast("刷新失败，请手动重试")
        }
    }

    private func toggleChrome(emitHaptic: Bool = true) {
        applyPendingScrollSelectionIfNeeded()
        if barsHidden, activePanel == nil, autoReadSession.revealCollapsedControls() { return }
        if !barsHidden || activePanel != nil {
            logReaderEvent("interaction centerTap hideChrome")
            closeChrome()
        } else {
            logReaderEvent("interaction centerTap revealChrome")
            revealChrome(emitHaptic: emitHaptic)
        }
    }

    private func revealChrome(emitHaptic: Bool = true) {
        autoReadSession.pause()
        showTutorialNudge = false
        updateSwipeGestureHint(nil)
        if emitHaptic {
            AppHaptics.light()
        }
        withAnimation(readerChromeAnimation) {
            barsHidden = false
        }
    }

    private func hideChrome() {
        guard activePanel == nil else { return }
        AppHaptics.light()
        withAnimation(readerChromeAnimation) {
            barsHidden = true
        }
    }

    private func closeCatalogToReading() {
        guard panelState.rendered == .catalog else { return }
        guard panelState.beginCatalogExit(
            catalogPanel: .catalog,
            intent: .returnToCurrent,
            session: &catalogSession
        ) != nil else { return }
        cancelCatalogJump()
        ReaderPerformance.event("PanelClose")
        readerPreferences.setTypographyEditing(false)
        barsHidden = true
    }

    @discardableResult
    private func closeCatalogToReadingForJump() -> Bool {
        guard panelState.rendered == .catalog else { return false }
        guard panelState.beginCatalogExit(
            catalogPanel: .catalog,
            intent: .selectTarget,
            session: &catalogSession
        ) != nil else { return false }
        ReaderPerformance.event("PanelClose")
        readerPreferences.setTypographyEditing(false)
        barsHidden = true
        return true
    }

    private func commitInteractiveCatalogDismissToReading() -> Int? {
        guard let closeToken = panelState.beginCatalogExit(
            catalogPanel: .catalog,
            intent: .returnToCurrent,
            session: &catalogSession
        ) else { return nil }
        cancelCatalogJump()
        frozenCatalogChapterID = nil
        ReaderPerformance.event("PanelClose")
        readerPreferences.setTypographyEditing(false)
        barsHidden = true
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

    private func closeChrome() {
        let closingPanel = activePanel ?? renderedPanel
        if closingPanel == .catalog {
            closeCatalogToReading()
            return
        }
        sourceSearchLaunchTask?.cancel()
        sourceSearchLaunchTask = nil
        isPreparingSourceSwitchSearch = false
        let animation = panelState.closingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        var transition = 0
        withAnimation(animation) {
            transition = panelState.applyClose()
            barsHidden = true
        }
        ReaderPanelTransitionState.scheduleRetirement(
            token: transition,
            reduceMotion: reduceMotion,
            isFullScreen: false,
            state: $panelState,
            navigation: $panelNavigation
        )
        restoreCatalogJumpFailureAfterCancelledSourceSwitchIfNeeded(closingPanel: closingPanel)
    }

    private func openPanel(_ panel: ReaderPanel, returningToParent: Bool = false) {
        applyPendingScrollSelectionIfNeeded()
        autoReadSession.pause()
        showTutorialNudge = false
        updateSwipeGestureHint(nil)
        let preservesJumpBackdrop = panel == .sourceSwitch && isSwitchingSourceFromCatalogJump
        if catalogJumpTitle != nil, !preservesJumpBackdrop { cancelCatalogJump() }
        if panel != .sourceSwitch {
            sourceSearchLaunchTask?.cancel()
            sourceSearchLaunchTask = nil
            isPreparingSourceSwitchSearch = false
        }
        if panel == .catalog {
            pendingCatalogJumpSourceSwitch = nil
            frozenCatalogChapterID = nil
            viewModel.cancelBackgroundChapterWork()
            catalogSegmentSelection = 0
            catalogSearchText = ""
            isCatalogInteractiveDismissing = false
            let direction = ReaderCatalogDismissDirectionPreference.resolved()
            panelContentDirection = panelNavigation.open(panel, asDetail: false)
            ReaderPerformance.event("PanelOpen")
            panelState.openCatalog(.catalog, direction: direction, session: &catalogSession)
            barsHidden = false
            return
        }
        if catalogSession.phase != .idle {
            catalogSession.invalidate()
            isCatalogInteractiveDismissing = false
        }
        if panel == .sourceSwitch {
            sourceSearchLaunchTask?.cancel()
            isPreparingSourceSwitchSearch = true
            sourceSearchLaunchTask = Task { @MainActor in
                // 等换源面板进场动画基本落稳后再并发查询书源，避免飞行模式瞬间密集报错拖垮进场帧率。
                if !reduceMotion {
                    try? await Task.sleep(nanoseconds: 260_000_000)
                }
                guard !Task.isCancelled, activePanel == .sourceSwitch else {
                    isPreparingSourceSwitchSearch = false
                    return
                }
                isPreparingSourceSwitchSearch = false
                await viewModel.loadAlternativeSources()
            }
        }
        panelContentDirection = panelNavigation.open(panel, asDetail: returningToParent || (panel.isSettingsDetail && activePanel != nil))
        let animation = panelState.openingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        ReaderPerformance.event("PanelOpen")
        // 面板状态先落位，再按 chrome 自身曲线切换顶底栏：
        // 从沉浸态直接开面板时悬浮按钮不会中途闪出，顶底栏也不跟着面板弹簧抖动。
        if preservesJumpBackdrop, !barsHidden {
            withAnimation(readerChromeAnimation) { barsHidden = true }
        }
        withAnimation(animation) {
            panelState.applyOpen(panel)
        }
        if !preservesJumpBackdrop, barsHidden {
            withAnimation(readerChromeAnimation) { barsHidden = false }
        }
    }

    private func toggleToolsPanel(from anchor: ReaderToolsAnchor) {
        if activePanel == .tools, toolsAnchor == anchor {
            closeActivePanel()
        } else {
            toolsAnchor = anchor
            openPanel(.tools)
        }
    }

    private func togglePanel(_ panel: ReaderPanel) {
        if activePanel == panel {
            closeActivePanel()
        } else {
            openPanel(panel)
        }
    }

    private func closeActivePanel() {
        previewingThemeSlotDark = nil
        let closingPanel = activePanel ?? renderedPanel
        if closingPanel == .catalog {
            closeCatalogToReading()
            return
        }
        sourceSearchLaunchTask?.cancel()
        sourceSearchLaunchTask = nil
        isPreparingSourceSwitchSearch = false
        ReaderPerformance.event("PanelClose")
        readerPreferences.setTypographyEditing(false)
        let animation = panelState.closingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        var transition = 0
        withAnimation(animation) {
            transition = panelState.applyClose()
        }
        ReaderPanelTransitionState.scheduleRetirement(
            token: transition,
            reduceMotion: reduceMotion,
            isFullScreen: false,
            state: $panelState,
            navigation: $panelNavigation
        )
        restoreCatalogJumpFailureAfterCancelledSourceSwitchIfNeeded(closingPanel: closingPanel)
    }

    private func openTypographyEditor() {
        autoReadSession.pause()
        closeActivePanel()
        let viewportSize = windowMetrics.size
        #if canImport(UIKit)
        let safeInsets = activeWindowSafeAreaInsets
        #else
        let safeInsets = UIEdgeInsets.zero
        #endif
        let dialogueHighlight = readerPreferences.effectiveDialogueHighlight(
            for: viewModel.bookID,
            allowed: allowsDialogueHighlight
        )
        let anchorChapterID = viewModel.currentChapter.id
        let anchorOffset = currentPageLocation.textOffset
        let liveContent = viewModel.content.map { (content: $0, body: displayedContent(from: $0)) }
        let convertedTitle = ChineseConverter.convert(viewModel.currentChapter.title, mode: effectiveFanjianMode)
        let convertedContentTitle = liveContent.map {
            ChineseConverter.convert($0.content.title ?? "", mode: effectiveFanjianMode)
        }
        let context = ReaderLivePreviewContextFactory.liveOrSample(
            chapterTitle: convertedTitle,
            contentTitle: convertedContentTitle.flatMap { $0.isEmpty ? nil : $0 },
            bodyText: liveContent?.body,
            mediaHTML: liveContent?.content.cleanContent,
            textOffset: anchorOffset,
            viewportSize: viewportSize,
            safeAreaInsets: safeInsets,
            theme: readerTheme,
            dialogueHighlight: dialogueHighlight,
            allowsDoubleColumn: readerPreferences.iPadDoubleCol,
            turnPageType: readerPreferences.turnPageType,
            currentPageNumber: currentPage + 1,
            totalPageCount: max(totalPages, 1),
            bookProgress: currentToolbarProgress,
            bookTitle: ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode),
            chapterIndex: visibleChapterIndex,
            chapterCount: max(viewModel.chapters.count, 1)
        )
        typographyEditorSession = TypographyEditorSession(
            context: context,
            anchorChapterID: anchorChapterID,
            anchorTextOffset: anchorOffset
        )
    }

    private func restoreAnchorAfterTypographyCommit(chapterID: String, offset: Int) {
        guard viewModel.currentChapter.id == chapterID, offset > 0 else { return }
        textNavigation.begin(chapterID: chapterID, offset: offset)
    }

    private var readerChromeAnimation: Animation {
        ReaderChromePolicy.animation(reduceMotion: reduceMotion)
    }

    private func openTutorialPanel() {
        readerTutorialCompleted = true
        tutorialStep = 0
        openPanel(.tutorial)
    }

    private func closeTutorialPanel() {
        readerTutorialCompleted = true
        closeActivePanel()
    }

    private func disableTutorialHint() {
        readerTutorialCompleted = true
        readerTutorialNeverShow = true
        closeActivePanel()
        withAnimation(AppMotion.standard) {
            showTutorialNudge = false
        }
    }

    private var readerTextUpdateKey: String {
        "\(viewModel.currentChapter.id)|\(viewModel.contentRevision)|\(effectiveFanjianMode)"
    }

    private var readerContentLogKey: String {
        "\(viewModel.currentChapter.id)|\(viewModel.contentRevision)"
    }

    private func displayedContent(from content: ChapterContentModel) -> String {
        return readerDisplayKey == readerTextUpdateKey ? readerDisplayText : ""
    }

    private func displayedAttributedContent(from content: ChapterContentModel) -> ReaderAttributedText? {
        return readerDisplayKey == readerTextUpdateKey ? readerDisplayAttributedText : nil
    }

    private func mergedPageWindowCandidates() -> [ReaderAdjacentChapterPageCandidate] {
        var merged: [ReaderAdjacentChapterPageCandidate] = []
        var seenChapterIDs: Set<String> = []
        for candidate in viewModel.pageWindowCandidates + viewModel.adjacentPageCandidates {
            guard seenChapterIDs.insert(candidate.chapter.id).inserted else { continue }
            merged.append(candidate)
        }
        return merged
    }

    private var pageWindowConversionKey: String {
        ReaderScreenRevision.pageWindowConversionKey(mergedPageWindowCandidates(), mode: effectiveFanjianMode)
    }

    /// 相邻章要和当前章同样转换后再预排，否则跨章会翻出未转换的正文；
    /// 转换放在后台做，body 里只取缓存。
    private func displayedPageWindowCandidates() -> [ReaderAdjacentChapterPageCandidate] {
        let mode = effectiveFanjianMode
        guard mode != 0 else { return mergedPageWindowCandidates() }
        return convertedPageWindowKey == pageWindowConversionKey ? convertedPageWindowCandidates : []
    }

    private func updateConvertedPageWindowCandidates() async {
        let key = pageWindowConversionKey
        guard !key.isEmpty else {
            convertedPageWindowKey = ""
            convertedPageWindowCandidates = []
            return
        }
        let mode = effectiveFanjianMode
        let candidates = mergedPageWindowCandidates()
        let converted = await Task.detached(priority: .utility) {
            candidates.map { convertedPageCandidate($0, mode: mode) }
        }.value
        guard !Task.isCancelled, key == pageWindowConversionKey else { return }
        convertedPageWindowKey = key
        convertedPageWindowCandidates = converted
    }

    private func isDisplayedContentReady(for content: ChapterContentModel) -> Bool {
        readerDisplayKey == readerTextUpdateKey || content.cleanContent.isEmpty
    }

    private func updateReaderDisplayText() async {
        let key = readerTextUpdateKey
        guard let content = viewModel.content else {
            readerDisplayKey = key
            readerDisplayText = ""
            readerDisplayAttributedText = nil
            return
        }

        let rawText = await Task.detached(priority: .userInitiated) {
            let id = ReaderPerformance.begin("DisplayTextPreparation")
            defer { ReaderPerformance.end("DisplayTextPreparation", id: id) }
            return content.readerDisplayableText
        }.value
        guard !Task.isCancelled, key == readerTextUpdateKey else { return }
        let mode = effectiveFanjianMode
        let chapterURL = viewModel.currentChapter.url
        let sourceID = content.sourceID
        let finalURL = content.finalURL
        let cleanContent = content.cleanContent
        // 富文本准备关闭时缓存里没有这一章的条目，也没有任何引擎会消费它，直接跳过查询。
        var loadedAttributed: ReaderAttributedText?
        if ReaderRichTextPolicy.preparesDisplayAttributes {
            loadedAttributed = await RichTextCache.shared.get(
                ReaderRichTextKey.make(
                    sourceID: sourceID,
                    chapterURL: finalURL ?? chapterURL,
                    cleanContent: cleanContent
                )
            )
        }
        let cachedAttributed = loadedAttributed
        guard !Task.isCancelled, key == readerTextUpdateKey else { return }
        guard mode != 0 else {
            readerDisplayKey = key
            readerDisplayText = rawText
            readerDisplayAttributedText = cachedAttributed
            applyPendingInPlaceAnchor(for: rawText)
            return
        }

        let converted = await Task.detached(priority: .userInitiated) {
            let convertedText = convertedReaderContent(rawText, mode: mode)
            let convertedAttributedText = convertedReaderAttributedContent(
                cachedAttributed,
                expectedText: convertedText,
                mode: mode
            )
            return (convertedText, convertedAttributedText)
        }.value
        guard key == readerTextUpdateKey else { return }
        readerDisplayKey = key
        readerDisplayText = converted.0
        readerDisplayAttributedText = converted.1
        applyPendingInPlaceAnchor(for: converted.0)
    }

    private func refreshBatteryInfo() {
        #if canImport(UIKit)
        if !UIDevice.current.isBatteryMonitoringEnabled {
            UIDevice.current.isBatteryMonitoringEnabled = true
        }
        let value = UIDevice.current.batteryLevel
        if value >= 0 {
            batteryLevel = value
        }
        #endif
    }

    private func runReaderLifecycleTask() async {
        if viewModel.content != nil, readerDisplayKey == readerTextUpdateKey {
            hasAttemptedInitialLoad = true
            return
        }
        logReaderEvent("task loadIfNeeded contentReady=\(viewModel.content != nil)")
        if viewModel.content == nil {
            if viewModel.openingTrace == nil {
                viewModel.openingTrace = ReaderOpeningTrace(logger: container.logger)
            }
            await viewModel.load()
        }
        if !Task.isCancelled {
            hasAttemptedInitialLoad = true
        }
        guard !Task.isCancelled, !didRequestReaderExit else { return }
        await updateReaderDisplayText()
        logReaderEvent("task finished contentReady=\(viewModel.content != nil) loading=\(viewModel.isLoading)")
    }

    private var readerSafeAreaTopInset: CGFloat {
        #if canImport(UIKit)
        activeWindowSafeAreaInsets.top
        #else
        0
        #endif
    }

    private var readerSafeAreaBottomInset: CGFloat {
        #if canImport(UIKit)
        activeWindowSafeAreaInsets.bottom
        #else
        0
        #endif
    }

    #if canImport(UIKit)
    private var activeWindowSafeAreaInsets: UIEdgeInsets {
        ReaderViewportLayout.mergedSafeAreaInsets(viewportSafeAreaInsets)
    }

    private static var currentWindowScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? scenes.flatMap(\.windows).first
        return window?.screen
    }

    private var activeScreen: UIScreen? {
        Self.currentWindowScreen
    }
    #endif

    private func flushReaderProgressForLifecycle(reason: String) {
        logReaderEvent("\(reason) flushProgress page=\(currentPage + 1)/\(max(totalPages, 1))")
        flushVisibleProgressInBackground(reason: reason, protectInBackground: true)
    }

    /// 换源后 bookID 变了：听书进度和正在播的会话还绑在旧 bookID 上，结果底部“原进度 | 从本页听”
    /// 胶囊（要求会话 bookID == 当前 bookID）消失、“继续听”在新书上也查不到记录。
    /// 这里把旧书的听书位置映射到新书目录并落库；正在播就在新书上接着播，暂停/停止则只迁移记录。
    private func migrateReadAloudAfterBookChange(from oldBookID: String, to newBookID: String) {
        guard !oldBookID.isEmpty, oldBookID != newBookID else { return }
        Task { @MainActor in
            let repository = container.readAloudProgressRepository
            let sessionOnOldBook = readAloudSession.readAloudBookID == oldBookID
            let wasPlaying = sessionOnOldBook && readAloudSession.isPlaying
            // 正在听的实时位置优先，其次才是落库的记录。
            let live = sessionOnOldBook ? readAloudSession.currentResumeProgress : nil
            let stored = try? await repository.fetch(bookID: oldBookID)
            if sessionOnOldBook { readAloudSession.stop() }
            guard newBookID == viewModel.bookID else { return }
            guard let old = live ?? stored else {
                await refreshReadAloudResume()
                return
            }
            let source = viewModel.makeReadAloudChapterSource(
                textTransform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original
            )
            guard let target = source.resolveResumeDescriptor(for: old) else {
                logReaderEvent("readAloud migrate skipped: no matching chapter in new source old=\(old.chapterTitle)")
                await refreshReadAloudResume()
                return
            }
            let migrated = ReadAloudProgressEntry(
                bookID: newBookID,
                sourceID: target.sourceID,
                chapterID: target.chapterID,
                chapterURL: target.chapterURL,
                chapterTitle: target.title,
                chapterIndex: target.index,
                textOffset: old.textOffset,
                cueID: nil,
                anchorText: old.anchorText,
                anchorPrefix: old.anchorPrefix,
                chapterLength: old.chapterLength
            )
            try? await repository.revive(bookID: newBookID)
            try? await repository.save(migrated)
            readAloudResumeProgress = migrated
            logReaderEvent("readAloud migrate old=\(old.chapterTitle)@\(old.textOffset) new=\(target.title) wasPlaying=\(wasPlaying)")
            if wasPlaying {
                beginFollowingSpeech()
                startReadAloudResume(with: migrated)
            }
        }
    }

    /// 恢复跟随朗读（起播、点「原进度」「从本页听」、换源后接着听）。清掉“上次朗读所在章”，
    /// 这样接下来第一次位置更新会正常跳到朗读的那一章。
    private func beginFollowingSpeech() {
        autoReadSession.pause()
        speechFollowMode = .following
        lastFollowedSpeechChapterIndex = nil
        speechFollowTask?.cancel()
        speechFollowTask = nil
        speechFollowTargetChapterIndex = nil
    }

    /// 用户手动翻页/滚动：进入“自由浏览”。音频继续，页面不再被拉回，
    /// 直到用户点“回到朗读”（参照 Readest 的做法：自己翻阅后手动回到朗读位置，而不是几秒后自动拉回）。
    private func handleUserPageNavigation() {
        if readerPreferences.turnPageType == 3 {
            viewModel.cancelPendingDebouncedProgressSave()
        }
        if catalogJumpTask != nil || catalogJumpPhase != nil { cancelCatalogJump() }
        if textNavigation.pending != nil { textNavigation.cancel() }
        pendingBookmarkJump = nil
        pendingBookmarkShouldMaterialize = true
        // 听书进行中（含暂停、含下一句还在合成的空档）都算：只认 activeSpeechPosition 的话，
        // 空档里翻页不会进入自由浏览，下一句一到页面又被拉回，表现为“听书时不能随便翻”。
        guard readAloudSession.readAloudBookID == viewModel.bookID,
              readAloudSession.isPlaying || readAloudSession.isMiniPillVisible
                || readAloudSession.activeSpeechPosition != nil else {
            if readAloudSession.isPlaying || readAloudSession.isMiniPillVisible {
                logReaderEvent("speechFollow navigation ignored: sessionBook=\(readAloudSession.readAloudBookID == viewModel.bookID ? "same" : "different") playing=\(readAloudSession.isPlaying)")
            }
            return
        }
        guard speechFollowMode != .browsing else { return }
        speechFollowMode = .browsing
        speechFollowTask?.cancel()
        speechFollowTask = nil
        speechFollowTargetChapterIndex = nil
        logReaderEvent("speechFollow mode=browsing (user navigated)")
    }

    /// “回到朗读”：恢复跟随，并立刻跳到正在朗读的章节/页。
    private func returnToReadAloudPosition() {
        beginFollowingSpeech()
        logReaderEvent("speechFollow mode=following (user returned)")
        handleReadAloudSpeechPositionChange(readAloudSession.activeSpeechPosition)
    }

    private var isCurrentContentReadyForReadingSession: Bool {
        viewModel.content.map(isDisplayedContentReady(for:)) == true
    }

    private func canTrackOnlineReadingSession(phase: ScenePhase? = nil) -> Bool {
        ReadingSessionPolicy.canTrack(
            isSceneActive: (phase ?? scenePhase) == .active,
            isViewVisible: isReaderVisible && typographyEditorSession == nil,
            isClosing: didRequestReaderExit,
            hasBlockingError: blockingIssue != nil,
            hasReadableContent: isCurrentContentReadyForReadingSession
        )
    }

    private func syncOnlineReadingSession(phase: ScenePhase? = nil) {
        readingSession.sync(
            bookID: viewModel.bookID,
            bookTitle: viewModel.bookTitle,
            canTrack: canTrackOnlineReadingSession(phase: phase)
        )
    }

    /// 自由翻看时的底部胶囊（对标番茄小说的“原进度 | 从本页听”）：
    /// 左边回到正在朗读的位置并继续跟随，右边从当前看到的这一页重新开始听。
    private var returnToSpeechButton: some View {
        ReaderReturnToSpeechCapsule(
            widgetInsets: widgetInsets,
            visibility: pageInfoVisibility,
            onReturn: returnToReadAloudPosition,
            onListenFromHere: listenFromCurrentPage
        )
    }

    /// 听书入口。这本书选过模式和服务且服务仍可用时直接开播（与设置页点「开始朗读」的效果相同：
    /// 先启用上次的服务，再开播）；否则或 `alwaysShowSetup` 时弹听书设置页。
    private func chooseListeningMode(alwaysShowSetup: Bool = false, onStart: @escaping () -> Void) {
        autoReadSession.pause()
        let source = viewModel.makeReadAloudChapterSource(textTransform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original)
        if !alwaysShowSetup, let profile = SpeechListeningQuickStart.readyProfile(forBook: source.context.bookID) {
            logReaderEvent("readAloud quickStart profile=\(profile.kind.rawValue)")
            ttsProfileStore.selectQuickStartProfile(profile)
            onStart()
            return
        }
        listeningRequest = SpeechListeningRequest(bookID: source.context.bookID, source: source, chapter: visibleChapterIndex, startPlayback: onStart)
    }

    private func listenFromCurrentPage() {
        chooseListeningMode { startReadAloudFromCurrentLocation() }
    }

    private func handleReadAloudSpeechPositionChange(_ position: ReadAloudSpeechPosition?) {
        guard let position = speechPositionInCurrentCatalog(position),
              speechFollowMode == .following else { return }
        autoReadSession.pause()
        if let startedAt = readAloudStartRequestedAt {
            readAloudStartRequestedAt = nil
            logReaderEvent("speechFollow firstPosition afterMs=\(Int(Date().timeIntervalSince(startedAt) * 1000)) speechChapter=\(position.chapterIndex)")
        }
        let previousSpeechChapter = lastFollowedSpeechChapterIndex
        lastFollowedSpeechChapterIndex = position.chapterIndex
        switch ReadAloudFollowPolicy.decide(
            speechChapterID: position.chapterID,
            speechChapterIndex: position.chapterIndex,
            currentChapterID: viewModel.currentChapter.id,
            visibleChapterIndex: visibleChapterIndex,
            previousHandledSpeechChapterIndex: previousSpeechChapter,
            pendingSpeechChapterIndex: speechFollowTargetChapterIndex
        ) {
        case .awaitingChapter:
            return
        case .alreadyVisible:
            // 连续翻页跨章后，阅读器已经停在朗读的这一章，只是 store 的“当前章”还没跟上：
            // 这时再 jumpToChapter 会重载并重置页码，表现为点了“从本页听”要等几秒、翻页后才刷新。
            return
        case .enterBrowsing:
            speechFollowMode = .browsing
            speechFollowTask?.cancel()
            speechFollowTask = nil
            speechFollowTargetChapterIndex = nil
            logReaderEvent("speechFollow mode=browsing (reader left speech chapter \(position.chapterIndex), readerChapter=\(visibleChapterIndex))")
            return
        case .jumpToSpeech:
            break
        }

        let matchingOffset = viewModel.catalogSnapshot.firstOffsetByID[position.chapterID]
        let target = matchingOffset.map { viewModel.chapters[$0] }
            ?? viewModel.chapters.first(where: { $0.index == position.chapterIndex })
        guard let target else {
            logReaderEvent("speechFollow no target chapterIndex=\(position.chapterIndex) idEmpty=\(position.chapterID.isEmpty) readerChapter=\(viewModel.chapterIndex)")
            return
        }
        logReaderEvent("speechFollow jump speechChapter=\(position.chapterIndex) readerChapter=\(viewModel.chapterIndex) matchedByID=\(matchingOffset != nil)")

        speechFollowTask?.cancel()
        slideLoad.pending = nil
        speechFollowTargetChapterIndex = position.chapterIndex
        speechFollowTask = Task { @MainActor in
            let success = await viewModel.jumpToChapter(target)
            guard !Task.isCancelled else { return }
            speechFollowTargetChapterIndex = nil
            speechFollowTask = nil
            if !success {
                logReaderEvent("speechFollow failed chapter=\(position.chapterIndex) id=\(position.chapterID)")
            }
        }
    }

    private var canStartAutoRead: Bool {
        !viewModel.isLoading && !isHandlingChapterTurn && viewModel.content.map(isDisplayedContentReady(for:)) == true
    }

    private func startAutoRead() {
        guard canStartAutoRead, scenePhase == .active else { return }
        handleUserPageNavigation()
        closeChrome()
        autoReadSession.start()
    }

    private func openAutoReadChapter(after index: Int, targetIndex: Int, retry: Bool) async -> Bool {
        guard viewModel.chapters.indices.contains(targetIndex) else { return false }
        return await switchChapter(previous: false, jumpToLastInTarget: false, from: index, retry: retry,
                                   autoReadTargetID: viewModel.chapters[targetIndex].id)
    }

    @discardableResult
    private func switchChapter(
        previous: Bool, jumpToLastInTarget: Bool, from baseIndex: Int? = nil, retry: Bool = false,
        autoReadTargetID: String? = nil,
        preserveSlideRequest: ReaderPageTurnPolicy.SlideChapterLoad.Request? = nil
    ) async -> Bool {
        if slideLoad.pending !== preserveSlideRequest { slideLoad.pending = nil }
        guard !isHandlingChapterTurn, !Task.isCancelled else { return false }
        applyPendingScrollSelectionIfNeeded()
        isHandlingChapterTurn = true
        defer { isHandlingChapterTurn = false }

        // PR-D：阅读器内翻章不打断全局听书（调用方如需跟随，见听书面板上一章/下一章）
        logReaderEvent("switchChapter start direction=\(previous ? "previous" : "next")")
        let initialBookID = viewModel.bookID
        let previousPage = currentPage
        let previousTotalPages = totalPages
        let previousPageLocation = currentPageLocation
        let previousPageLocationChapterID = currentPageLocationChapterID
        let previousVisiblePageText = currentVisiblePageText
        let previousCommitGate = scrollRuntime.progressCommitGate
        flushVisibleProgressInBackground(reason: "switchChapterBefore")

        let previousPendingJump = pendingJumpToLastPage
        pendingJumpToLastPage = jumpToLastInTarget

        // Step from the *visible* chapter, not the store's base chapter:
        // after continuous page turning the two can differ, and stepping
        // from the base would send the user backwards.
        let sourceIndex = baseIndex ?? visibleChapterIndex
        let succeeded = previous
            ? await viewModel.goToPreviousChapter(from: sourceIndex)
            : await viewModel.goToNextChapter(from: sourceIndex, retry: retry, autoReadTargetID: autoReadTargetID)

        guard !Task.isCancelled else { return false }
        if succeeded {
            logReaderEvent("switchChapter success direction=\(previous ? "previous" : "next")")
            showTutorialNudge = false
        } else {
            logReaderEvent("switchChapter failed direction=\(previous ? "previous" : "next")")
            if viewModel.bookID == initialBookID {
                pendingJumpToLastPage = previousPendingJump
                restoreReaderPageState(
                    page: previousPage,
                    totalPages: previousTotalPages,
                    location: previousPageLocation,
                    locationChapterID: previousPageLocationChapterID,
                    visiblePageText: previousVisiblePageText,
                    commitGate: previousCommitGate
                )
            }
        }
        return succeeded
    }

    private func restoreReaderPageState(
        page: Int,
        totalPages: Int,
        location: ReaderPageLocation,
        locationChapterID: String?,
        visiblePageText: String,
        commitGate: ReaderProgressCommitStateMachine
    ) {
        var transaction = Transaction()
        transaction.animation = nil
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            currentPage = page
            self.totalPages = max(totalPages, 1)
            currentPageLocation = location
            currentPageLocationChapterID = locationChapterID
            currentVisiblePageText = visiblePageText
            scrollRuntime.progressCommitGate = commitGate
        }
    }

    private func handleChapterEdge(previous: Bool) {
        let request = slideLoad.pending
        // 连点跨越预排章节时 SwiftUI 的可见章节可能还没收到中间报告，
        // 以分页容器创建请求时的章号为准。
        let source = request?.source ?? visibleChapterIndex
        let direction: ReaderChapterDirection = previous ? .previous : .next
        let window = viewModel.chapterWindow(around: source)
        let neighbor = previous ? window.previous : window.next
        guard let target = neighbor.index, viewModel.chapters.indices.contains(target) else {
            viewportReader.host?.cancelEdgeTap()
            slideLoad.pending = nil
            Task { await showToast(previous ? "已经是第一章" : "已经是最后一章") }
            return
        }
        if readerPreferences.turnPageType == 3, request == nil {
            guard viewModel.chapters.indices.contains(source) else { return }
            let sourceID = viewModel.chapters[source].id
            let targetID = viewModel.chapters[target].id
            if scrollEdgeLoad?.sourceID == sourceID, scrollEdgeLoad?.targetID == targetID { return }
            scrollEdgeLoad?.task.cancel()
            let loadID = UUID()
            let task = Task { @MainActor in
                guard !Task.isCancelled, scrollEdgeLoad?.id == loadID else { return }
                defer { if scrollEdgeLoad?.id == loadID { scrollEdgeLoad = nil } }
                guard viewModel.chapters.indices.contains(source), viewModel.chapters[source].id == sourceID,
                      visibleChapterID == sourceID,
                      case let .chapter(_, candidate) = viewModel.readableAdjacentChapter(direction: direction, from: source),
                      candidate.id == targetID else {
                    viewportReader.host?.cancelEdgeTap()
                    return
                }
                let loaded = await viewModel.loadAdjacentChapterIntoWindow(previous: previous, from: source)
                if !loaded, scrollEdgeLoad?.id == loadID { viewportReader.host?.cancelEdgeTap() }
            }
            scrollEdgeLoad = (loadID, sourceID, targetID, task)
            return
        }
        request?.target = target
        Task {
            guard slideLoad.pending === request else { return }
            if request == nil, visibleChapterIndex != source { return }
            let success = await switchChapter(
                previous: previous, jumpToLastInTarget: previous, from: source, preserveSlideRequest: request
            )
            if let request { slideLoad.finish(request, success: success) }
        }
    }

    private func cacheUpcomingChapters(limit: Int?) {
        guard chapterCacheTask == nil else { return }
        if let limit {
            let requests = viewModel.chapterCacheRequests(after: visibleChapterIndex, limit: limit)
            if requests.count == limit {
                startChapterCacheBatch(requests)
                return
            }
        }
        let anchor = viewModel.chapters.indices.contains(visibleChapterIndex)
            ? viewModel.chapters[visibleChapterIndex] : viewModel.currentChapter
        startChapterCacheBatch { try await viewModel.completeChapterCacheRequests(after: anchor, limit: limit) }
    }

    private func startChapterCacheBatch(_ requests: [ReaderChapterCacheRequest]) {
        startChapterCacheBatch { requests }
    }

    private func startChapterCacheBatch(loadRequests: @escaping @MainActor () async throws -> [ReaderChapterCacheRequest]) {
        guard chapterCacheTask == nil else { return }
        let useCase = container.fetchChapterContentUseCase
        let runID = UUID()
        chapterCacheRunID = runID
        chapterCacheReport = nil
        chapterCachePreparationError = nil
        chapterCacheTask = Task {
            defer {
                if chapterCacheRunID == runID {
                    chapterCacheTask = nil
                    chapterCacheProgress = nil
                }
            }
            let requests: [ReaderChapterCacheRequest]
            do {
                requests = try await loadRequests()
                try Task.checkCancellation()
            } catch {
                guard chapterCacheRunID == runID else { return }
                chapterCachePreparationError = Task.isCancelled ? String(localized: "已停止缓存。") : error.localizedDescription
                return
            }
            let report = await ReaderChapterCacheBatch.run(
                requests: requests, cachedIDs: { await useCase.markExistingOfflineChapters(for: $0) },
                cache: { try await useCase.cacheForOfflineReading($0) }
            ) { progress in
                if chapterCacheRunID == runID { chapterCacheProgress = progress }
            }
            guard chapterCacheRunID == runID else { return }
            chapterCacheReport = report
            if activePanel != .cache, !Task.isCancelled { Task { await showToast(report.message) } }
        }
    }

    private func clearChapterCacheBatch() {
        chapterCacheRunID = nil
        chapterCacheTask?.cancel()
        chapterCacheTask = nil
        chapterCacheProgress = nil
        chapterCacheReport = nil
        chapterCachePreparationError = nil
        showsCacheFailures = false
        confirmsRemainingCache = false
    }

    private func copyDiagnosticsToPasteboard() {
        #if canImport(UIKit)
        UIPasteboard.general.string = viewModel.diagnosticSummary
        #endif
        presentToast("已复制诊断信息")
    }

    /// 阅读器工具栏的「加入书架」：成功提示并同步书源事件，失败保留原因弹窗。
    private func saveToBookshelf() {
        guard !viewModel.isAddingToBookshelf else { return }
        Task { @MainActor in
            guard !viewModel.isPersistedBookshelfEntry else { return }
            let source = legadoContentSource
            let book = viewModel.readerBookReviewMetadata
            do {
                try await viewModel.addToBookshelf()
                if let source {
                    container.legadoAccessActionService.enqueueBookshelfEvent(.addBookShelf, source: source, book: book)
                }
                await showToast("已加入书架")
            } catch {
                bookshelfSaveError = error.localizedDescription
            }
        }
    }

    private func presentToast(_ message: String) {
        toastTask?.cancel()
        toastTask = Task { @MainActor in
            await showToast(message)
        }
    }

    private func showToast(_ message: String) async {
        withAnimation(AppMotion.standard) {
            uiStore.cacheToast = message
        }
        // 1:1 香色闺阁 LCCommonTool showHudText:delay:view: 默认 delay 为 2.0s (0x1000108bc)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard !Task.isCancelled else { return }
        withAnimation(AppMotion.standard) {
            if uiStore.cacheToast == message {
                uiStore.cacheToast = nil
            }
        }
    }

    private var currentBookmarkPageRange: ReaderPageRange? {
        let ranges = currentBookmarkPageRanges
        if ranges.indices.contains(currentPage), ranges[currentPage].length > 0 {
            return ranges[currentPage]
        }
        let context = currentVisibleChapterContext
        return viewportReader.host?.bookmarkPageRange(
            forChapterID: context.chapterID,
            chapterIndex: context.chapterIndex,
            pageIndex: currentPage
        )
    }

    private var currentPageBookmark: BookmarkEntry? {
        let context = currentVisibleChapterContext
        return ReaderBookmarkController.visibleEntry(
            in: bookmarks,
            canonicalChapterURL: canonicalBookmarkChapterURL(for: context),
            alternateChapterURL: context.chapterURL,
            pageIndex: currentPage,
            pageRange: currentBookmarkPageRange
        )
    }

    private var isCurrentPageBookmarked: Bool { currentPageBookmark != nil }

    private func toggleBookmark() {
        guard !bookmarkWriteInProgress else { return }
        guard bookmarksLoaded, let range = currentBookmarkPageRange else {
            syncBookmarkState()
            Task { await showToast("书签或分页加载中，请稍后重试") }
            return
        }
        let context = currentVisibleChapterContext
        let canonicalURL = canonicalBookmarkChapterURL(for: context)
        // 在点击时固定目标，避免写库前翻页导致页码、正文和偏移来自不同页面。
        let existing = ReaderBookmarkController.visibleEntry(
            in: bookmarks,
            canonicalChapterURL: canonicalURL,
            alternateChapterURL: context.chapterURL,
            pageIndex: currentPage,
            pageRange: range
        )
        let entry: BookmarkEntry
        if let existing {
            entry = existing
        } else {
            guard let payload = visibleBookmarkAddPayload(for: context) else {
                syncBookmarkState()
                Task { await showToast("书签或分页加载中，请稍后重试") }
                return
            }
            entry = ReaderBookmarkController.makeEntry(
                bookID: viewModel.bookID, bookTitle: viewModel.bookTitle,
                chapterURL: canonicalURL, chapterTitle: context.chapterTitle,
                pageIndex: currentPage,
                anchor: BookmarkAnchorResolver.capture(in: payload.text, utf16Offset: payload.range.location)
            )
        }
        bookmarkWriteInProgress = true
        Task { @MainActor in
            defer { bookmarkWriteInProgress = false }
            do {
                if existing != nil {
                    try await container.bookmarkRepository.remove(
                        bookID: entry.bookID, chapterURL: entry.chapterURL,
                        pageIndex: entry.pageIndex, utf16Offset: entry.anchor.utf16Offset
                    )
                } else {
                    try await container.bookmarkRepository.save(entry)
                }
                guard viewModel.bookID == entry.bookID else { return }
                bookmarks.removeAll { $0.id == entry.id }
                if existing == nil { bookmarks.insert(entry, at: 0) }
                await showToast(existing == nil ? "已添加书签" : "已移除书签")
            } catch {
                await showToast("书签保存失败：\(error.localizedDescription)")
            }
        }
    }

    private func syncBookmarkState() {
        guard !bookmarksLoaded else { return }
        Task { await loadBookmarks() }
    }

    private func deleteBookmark(_ bookmark: BookmarkEntry) {
        guard bookmark.bookID == viewModel.bookID else { return }
        Task {
            do {
                try await container.bookmarkRepository.remove(
                    bookID: bookmark.bookID,
                    chapterURL: bookmark.chapterURL,
                    pageIndex: bookmark.pageIndex,
                    utf16Offset: bookmark.anchor.utf16Offset
                )
                guard viewModel.bookID == bookmark.bookID else { return }
                bookmarks.removeAll { $0.id == bookmark.id }
                await showToast("已移除书签")
            } catch {
                await showToast("书签删除失败：\(error.localizedDescription)")
            }
        }
    }

    private func loadBookmarks() async {
        let bookID = viewModel.bookID
        let previous = bookmarks
        guard let entries = try? await container.bookmarkRepository.fetch(bookID: bookID),
              bookID == viewModel.bookID, previous == bookmarks else { return }
        bookmarks = entries
        bookmarksLoaded = true
    }

    private func presentSourceSwitchPanel() {
        openPanel(.sourceSwitch)
    }

    private var currentTitleReviews: ReaderParagraphSelection? {
        // 章评跟可见章走：连续翻页后打开段评来源，看到的应是眼前这一章的章评。
        guard let titleReviews = titleReviewsByChapter[visibleChapterID],
              titleReviews.context.reviewSourceID == paragraphSource?.context.reviewSourceID,
              paragraphRequestID != nil else { return nil }
        return titleReviews
    }

    private func openReviewsPanel() {
        openPanel(.reviews)
        viewModel.loadChapterReviews(chapterIndex: visibleChapterIndex)
    }
}

/// 香色主题色块：54pt 圆角方块，选中时右下角红底白勾。






/// Bottom-bar building blocks split out of `ReaderScreen.bottomOverlay`.
///
/// The bar used to be a single opaque `some View` chain (stepper subtree +
/// six buttons + chrome wrappers, additionally wrapped by the generic
/// `ReaderChromeView`). Three device crash reports hit a main-thread STACK
/// GUARD (`KERN_PROTECTION_FAILURE`) while resolving type metadata inside
/// `ReaderScreen.bottomOverlay` (`decodeMangledType` → `HStack`/`VStack` →
/// `bottomOverlay` → `readerChrome` → `body`). Each piece below is therefore
/// its own shallow view type evaluated as a separate graph node, which keeps
/// the per-getter mangled-type depth small. Note: the crash reports' dylib
/// UUIDs do not match this workspace build, so the split still needs a
/// true-device close-out with the installing build's UUID recorded — it must
/// not be treated as proven fixed by inspection alone.








private enum ReaderAdjacentChapterSide: Equatable, Sendable {
    case previous
    case next
}

private struct ReaderStableColorSchemeModifier: ViewModifier {
    let requestedScheme: ColorScheme?
    @Environment(\.colorScheme) private var inheritedScheme

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, requestedScheme ?? inheritedScheme)
    }
}

/// Keep the availability branch inside a modifier. Putting the branch around
/// `self` at every call site wraps the whole existing subtree in an availability
/// conditional. The reader chains many observers, so keep those wrappers local.
private struct ReaderChangeObserver<Value: Equatable>: ViewModifier {
    let value: Value
    let action: (Value) -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.onChange(of: value) { _, newValue in action(newValue) }
        } else {
            content.onChange(of: value, perform: action)
        }
    }
}

private extension View {
    func readerOnChange<Value: Equatable>(of value: Value, perform action: @escaping (Value) -> Void) -> some View {
        modifier(ReaderChangeObserver(value: value, action: action))
    }

    /// Applies the reader color scheme without changing view identity.
    ///
    /// The previous `@ViewBuilder if let/else` form produced a different view
    /// type when the scheme flipped between nil and a value (e.g. tapping
    /// the middle to reveal chrome resolves nil → .dark). Every view below —
    /// including the paginator holding cross-chapter `selectedPageID` — was
    /// then rebuilt from scratch and fell back to the base chapter. A fixed
    /// `ViewModifier` keeps the type (and all `@State`) stable; only the
    /// environment value changes.
    func readerScopedColorScheme(_ scheme: ColorScheme?) -> some View {
        modifier(ReaderStableColorSchemeModifier(requestedScheme: scheme))
    }

}



private func convertedReaderContent(_ text: String, mode: Int) -> String {
    ChineseConverter.convert(text, mode: mode)
}

/// 繁简转换后的正文与原文不是同一份分页：版本号带上模式，既不会复用未转换的页面，
/// 又保持非空——空版本号会让内核放弃「刚读完的章留作相邻章」，跨章往回翻就不能卷页。
enum ReaderScreenRevision {
    static func displayed(_ revision: String, mode: Int) -> String {
        mode == 0 ? revision : "\(revision)|fj\(mode)"
    }

    static func pageWindowConversionKey(_ candidates: [ReaderAdjacentChapterPageCandidate], mode: Int) -> String {
        guard mode != 0 else { return "" }
        return "\(mode)|" + candidates.map {
            "\($0.id)|\($0.contentRevision)|\(ReaderContentFingerprint.make(for: $0.chapter.title))|\(ReaderContentFingerprint.make(for: $0.contentTitle))"
        }.joined(separator: ",")
    }
}

/// 与当前章同一套转换：正文、标题都转，版本号与 `ReaderScreenRevision.displayed` 同规则。
/// 转换目录标题的呈现副本，保留章节身份及原始附件，让空内容标题也能正确回退。
func convertedPageCandidate(_ candidate: ReaderAdjacentChapterPageCandidate, mode: Int) -> ReaderAdjacentChapterPageCandidate {
    guard mode != 0 else { return candidate }
    let chapter = candidate.chapter
    let displayedChapter = ChapterItem(sourceID: chapter.sourceID,
        title: convertedReaderContent(chapter.title, mode: mode), url: chapter.url,
        baseUrl: chapter.baseUrl, detailUrl: chapter.detailUrl, bookUrl: chapter.bookUrl,
        index: chapter.index, isVolume: chapter.isVolume, updateTime: chapter.updateTime, ruleVariables: chapter.ruleVariables)
    var converted = ReaderAdjacentChapterPageCandidate(
        id: "\(candidate.id)|fj\(mode)",
        bookID: candidate.bookID,
        chapter: displayedChapter,
        chapterIndex: candidate.chapterIndex,
        contentRevision: ReaderScreenRevision.displayed(candidate.contentRevision, mode: mode),
        sourceID: candidate.sourceID,
        finalURL: candidate.finalURL,
        cleanContent: candidate.cleanContent
    )
    let title = candidate.contentTitle.isEmpty ? candidate.chapter.title : candidate.contentTitle
    converted.contentTitle = convertedReaderContent(title, mode: mode)
    converted.nativeDisplayText = convertedReaderContent(candidate.nativeDisplayText ?? candidate.displayContent, mode: mode)
    converted.nativeChapterID = candidate.nativeChapterID
    return converted
}

func convertedReaderAttributedContent(
    _ attributedText: ReaderAttributedText?,
    expectedText: String,
    mode: Int
) -> ReaderAttributedText? {
    guard mode != 0, let attributedText else { return attributedText }
    let copy = attributedText.copyAttributedString()
    guard copy.string.utf16.count == expectedText.utf16.count else {
        return nil
    }
    let mutable = NSMutableAttributedString(attributedString: copy)
    mutable.mutableString.setString(expectedText)
    // Replacing the whole backing string inherits only the first run's
    // attributes. Restore every run when UTF-16 offsets remain compatible.
    copy.enumerateAttributes(in: NSRange(location: 0, length: copy.length)) { attributes, range, _ in
        mutable.setAttributes(attributes, range: range)
    }
    return ReaderAttributedText(mutable)
}

private extension ScenePhase {
    var readerLogName: String {
        switch self {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        guard indices.contains(index) else { return nil }
        return self[index]
    }
}
