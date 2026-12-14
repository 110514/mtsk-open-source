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

private struct ReaderPaginationLayoutInputs: Equatable {
    let width: Int
    let height: Int
    let fontName: String
    let fontSize: Int
    let lineSpacing: Int
    let alignment: Int
    let typographySignature: String
    let horizontalPadding: Int
    let topMargin: Int
    let bottomMargin: Int
    let widgetBottom: Int
    let widgetTitleLeft: Int
    let widgetTitleTop: Int

    init(
        size: CGSize,
        fontName: String,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        alignment: NSTextAlignment,
        typography: ReaderTypographySettings,
        horizontalPadding: CGFloat,
        topMargin: CGFloat,
        bottomMargin: CGFloat,
        widgetBottom: CGFloat,
        widgetTitleLeft: CGFloat,
        widgetTitleTop: CGFloat
    ) {
        self.width = Int(size.width.rounded())
        self.height = Int(size.height.rounded())
        self.fontName = fontName
        self.fontSize = Int((fontSize * 10).rounded())
        self.lineSpacing = Int((lineSpacing * 10).rounded())
        self.alignment = alignment.rawValue
        self.typographySignature = typography.cacheSignature
        self.horizontalPadding = Int((horizontalPadding * 10).rounded())
        self.topMargin = Int((topMargin * 10).rounded())
        self.bottomMargin = Int((bottomMargin * 10).rounded())
        self.widgetBottom = Int((widgetBottom * 10).rounded())
        self.widgetTitleLeft = Int((widgetTitleLeft * 10).rounded())
        self.widgetTitleTop = Int((widgetTitleTop * 10).rounded())
    }
}

@MainActor
private final class ReaderUIStore: ObservableObject {
    @Published var barsHidden = true
    @Published var activePanel: ReaderPanel?
    @Published var cacheToast: String?
    @Published var readerBrightness: Double
    @Published var tutorialStep = 0
    @Published var showTutorialNudge = false
    @Published var didOfferTutorialHint = false

    init(readerBrightness: Double) {
        self.readerBrightness = readerBrightness
    }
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
    @StateObject private var uiStore: ReaderUIStore
    @StateObject private var readerPreferences = ReaderPreferencesStore()
    @StateObject private var autoReadSession = ReaderAutoReadSession()
    @ObservedObject private var appearance = ReaderAppearanceLibrary.shared
    @State private var allowsDialogueHighlight = PremiumGate.current?.allows(.dialogueHighlight) ?? true
    @State private var showsAppearanceManager = false
    @State private var wallpaperPaywallFeature: PremiumFeature?
    @State private var wallpaperActionTask: Task<Void, Never>?
    @State private var showsContentFilter = false
    @State private var showsTapZoneEditor = false
    @State private var showsSwipeGestureEditor = false
    @State private var showsBookFanjianDialog = false
    @AppStorage("tr_useLongPress") private var longPressSelectText = true
    /// 听书进度与当前阅读位置不在同一章时，让用户选从哪里听（参照 Kindle/Audible 的 Whispersync 做法）。
    @State private var readAloudPositionChoice: ReadAloudPositionChoice?
    /// 最近一次请求开始听书的时间，只用来记录“点击到第一句朗读”的耗时。
    @State private var readAloudStartRequestedAt: Date?
    @State private var contentFilterRevisionAtOpen = 0
    @State private var filteredCatalog: (key: CatalogFilterKey, snapshot: ChapterCatalogSnapshot)?
    private struct CatalogFilterKey: Equatable {
        let generation: UUID
        let revision: Int
        let bookKey: String?
    }
    @StateObject private var readAloudSession = ReadAloudSessionStore.shared
    @ObservedObject private var ttsProfileStore = TTSProfileStore.shared
    @State private var pendingCloudConsent: TTSProviderProfile?
    @State private var afterCloudConsent: (() -> Void)?
    @State private var cloudConsentApproved = false
    @State private var isShowingTTSConfigSheet = false
    @State private var listeningRequest: SpeechListeningRequest?
    @State private var paibanSection: ReaderTypographySection = .body
    @State private var didRequestReaderExit = false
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
    @State private var pendingAnnotationJump: (chapterID: String, offset: Int)?
    @State private var annotationJumpRevision = 0
    /// 阅读统计 PR2：这次打开阅读器对应的计时会话；onAppear 开始，onDisappear 结束，
    /// scenePhase 切后台/回前台只暂停/恢复，不结束整个会话（翻回来接着算同一段阅读）。
    @State private var readingSessionHandle: ReadingSessionTracker.Handle?
    @State private var catalogReversed = false
    /// 新版：底栏「进度」是否展开章节进度行。
    @State private var cachedChapterIDs: Set<String> = []
    @State private var isHandlingChapterTurn = false
    @AppStorage(SourceSwitchPreferences.relaxAuthorMatchKey) private var relaxSourceAuthorMatch = false
    @State private var sourceSwitchTask: Task<Void, Never>?
    @State private var sourceSwitchingSourceID: String?
    @State private var sourceSwitchCancellationMessage = "已取消换源"
    @State private var sourceToastScope: UUID?
    @State private var sourceToastScopeKey: String?
    @State private var bookReviewContext: XBSCommunityContext?
    @State private var legadoContentSource: LegadoBookSource?
    @State private var isOpeningSourceReviews = false
    @State private var showsBookReviews = false
    @State private var showsReviewSources = false
    @State private var readerDisplayKey = ""
    /// 繁简转换开启时的相邻章候选（异步转换后缓存）。键是「模式 + 候选 id」，id 已含正文指纹。
    @State private var convertedPageWindowKey = ""
    @State private var convertedPageWindowCandidates: [ReaderAdjacentChapterPageCandidate] = []
    @State private var readerDisplayText = ""
    @State private var readerDisplayAttributedText: ReaderAttributedText?
    @State private var originalScreenBrightness: Double?
    @State private var isAppChangingBrightness = false
    @State private var appBrightnessWriteDeadline = Date.distantPast
    @State private var pendingPaymentPayload: ReaderPaymentActionPayload?
    @State private var isExecutingPaymentAction = false
    @State private var progressCommitTask: Task<Void, Never>?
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
    @State private var chapterCacheProgress: ReaderChapterCacheProgress?
    @State private var chapterCacheReport: ReaderChapterCacheReport?
    @State private var confirmsRemainingCache = false
    @State private var showsCacheFailures = false
    @State private var catalogJumpTask: Task<Void, Never>?
    @State private var catalogJumpTitle: String?
    @State private var showsBookSearch = false
    @State private var lastPageTurnAcceleration: (page: Int, at: Date)?
    @State private var visibleChapterContext: ReaderVisibleChapterContext?
    @State private var pageWindowRecenterTask: Task<Void, Never>?
    /// 从目录点了某条书签后，等目标章节落定再把阅读位置摆回书签页码。
    @State private var bookmarkRestoreTask: Task<Void, Never>?
    @State private var pendingEdgeRecenter: ReaderEdgeRecenterRequest?
    @State private var lastVisiblePageSelectionKey = ""
    @State private var panelNavigation = ReaderPanelNavigation()
    @State private var panelContentDirection = ReaderPanelNavigation.Direction.replace
    @State private var renderedPanel: ReaderPanel?
    @State private var isRenderedPanelVisible = false
    /// speech-resume：本书上次听到的位置（有则主入口显示“继续听”）。
    @State private var readAloudResumeProgress: ReadAloudProgressEntry?
    /// 换源会换掉 bookID；记住上一个 bookID，才能把听书进度和正在播的会话一起迁到新书上。
    @State private var readAloudTrackedBookID: String?
    /// speech-resume 启动请求代次：双击/换源/播放状态变化时，旧异步结果直接丢弃（P1 stale-result）。
    @State private var readAloudStartGeneration: UInt64 = 0
    /// Panel transition generation: every open/close bumps it, and deferred
    /// cleanup only retires the panel when its own generation is still
    /// current. A rapid close A → open B → close B can no longer let A's
    /// cleanup task touch B's lifecycle.
    @State private var panelTransitionID = 0

    private var thermalStateChanges: NotificationCenter.Publisher {
        _ = ProcessInfo.processInfo.thermalState
        return NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
    }
    #if DEBUG
    private static let isPageEventLoggingEnabled = ProcessInfo.processInfo.environment["MTSK_READER_PAGE_LOGS"] == "1"
    #else
    private static let isPageEventLoggingEnabled = false
    #endif

    private static var initialScreenBrightness: Double {
        #if canImport(UIKit)
        return Double(currentWindowScreen?.brightness ?? 0.5)
        #else
        return 0.5
        #endif
    }

    init(viewModel: ReaderViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
        _uiStore = StateObject(wrappedValue: ReaderUIStore(readerBrightness: Self.initialScreenBrightness))
    }

    private var barsHidden: Bool {
        get { uiStore.barsHidden }
        nonmutating set { uiStore.barsHidden = newValue }
    }

    private var activePanel: ReaderPanel? {
        get { uiStore.activePanel }
        nonmutating set { uiStore.activePanel = newValue }
    }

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

    private var themeIndex: Int {
        get { readerPreferences.themeIndex }
        nonmutating set { readerPreferences.themeIndex = newValue }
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
            titleParagraphSpacing: readerPreferences.titleParagraphSpacing,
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
        get { readerPreferences.autoDarkMode }
        nonmutating set { readerPreferences.autoDarkMode = newValue }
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

    /// 页内信息可见性。六个开关收敛成一份配置，同时喂给 SwiftUI 外层状态栏与
    /// UIKit 阅读内核，避免两边各画一套。
    private var pageInfoVisibility: ReaderPageInfoVisibility {
        ReaderPageInfoVisibility(
            showChapterTitle: showChapterTitle,
            showChapterProgress: showChapterProgress,
            showBookProgress: showBookProgress,
            showTime: showTime,
            showBattery: showBatteryView,
            showBatteryLevel: showBatteryLabel,
            headerStyle: readerPreferences.headerStyle
        )
    }

    /// 页内挂件位置契约。与可见性同源，一起下发给阅读内核。
    private var widgetInsets: ReaderPageWidgetInsets {
        ReaderPageWidgetInsets(
            left: CGFloat(readerPreferences.widgetLeft),
            right: CGFloat(readerPreferences.widgetRight),
            bottom: CGFloat(readerPreferences.widgetBottom),
            titleLeft: CGFloat(readerPreferences.widgetTitleLeft),
            titleTop: CGFloat(readerPreferences.widgetTitleTop)
        )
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

    private var layoutPresetBinding: Binding<String> {
        Binding(
            get: { readerPreferences.layoutPresetID },
            set: { id in
                let preset = ReaderLayoutPreset.preset(
                    id: id,
                    deviceClass: ReaderPreferencesStore.defaultDeviceClass
                )
                readerPreferences.applyLayoutPreset(preset)
            }
        )
    }

    private var layoutPresetID: String {
        get { readerPreferences.layoutPresetID }
        nonmutating set {
            let preset = ReaderLayoutPreset.preset(
                id: newValue,
                deviceClass: ReaderPreferencesStore.defaultDeviceClass
            )
            readerPreferences.applyLayoutPreset(preset)
        }
    }

    @State private var viewportSafeAreaInsets = EdgeInsets()
    @State private var hasMeasuredViewport = false

    var body: some View {
        readerDialogs
            .premiumPaywallSheet(feature: $wallpaperPaywallFeature)
            .onReceive(PremiumGate.observedAccess(for: .dialogueHighlight)) { allowsDialogueHighlight = $0 }
            .task(id: bookAppearanceScope) { readerPreferences.bindBookAppearance(to: bookAppearanceScope) }
            .onChangeCompat(of: readerSystemColorScheme) { _ in
                readerPreferences.clearSessionAppearanceOverride()
            }
    }

    private var effectiveReaderColorScheme: ColorScheme? {
        readerPreferences.sessionAppearanceOverride ?? readerSystemColorScheme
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

            if !barsHidden && activePanel == nil && blockingIssue == nil {
                TextReaderChromeSurface(onHideChrome: closeChrome) { direction, action in
                    guard !barsHidden, canHandleReaderSwipe else { return }
                    handleCustomSwipeGesture(direction, action: action)
                }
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
                    .padding(.bottom, readerSafeAreaBottomInset + 32)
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

            if viewModel.isLoading && viewModel.content != nil {
                readerInlineLoadingOverlay
                    .zIndex(3)
            }

            if let bannerIssue {
                bannerIssueOverlay(issue: bannerIssue)
                    .zIndex(4)
            }

            if shouldShowTutorialNudge {
                tutorialNudgeOverlay
                    .zIndex(5)
            }

            if let renderedPanel {
                if renderedPanel != .catalog {
                    ReaderDimmedBackdrop(
                        isVisible: isRenderedPanelVisible,
                        opacity: readerBackdropOpacity(for: renderedPanel),
                        onTap: closeActivePanel
                    )
                    .zIndex(renderedPanel == .tutorial ? 22 : 7)
                }

                activePanelOverlay
                    .zIndex(renderedPanel == .catalog || renderedPanel == .tutorial ? 25 : 8)
            }

            // 错误页上点「换源 / 目录」会打开面板；面板打开期间让出整屏错误页，
            // 否则面板压在错误页下面，看起来点了没反应。关掉面板错误页再回来。
            if let blockingIssue, renderedPanel == nil {
                blockingIssueOverlay(issue: blockingIssue)
                    .zIndex(30)
            }

            if let cacheToast = uiStore.cacheToast {
                toastOverlay(message: cacheToast)
                    .zIndex(40)
            }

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
        .sheet(isPresented: $showsBookSearch) {
            ReaderBookSearchSheet(requests: { try await viewModel.completeBookRequests() }, fetch: { request in
                try await fetchReaderChapter(request).readerDisplayableText
            }, onSelect: { chapter in
                showsBookSearch = false
                jumpFromCatalogOverlay(chapter)
            })
            .id(viewModel.bookID)
        }
        .sheet(item: $exportPrompt, onDismiss: continueExportAfterPrompt) { prompt in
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
        .confirmationDialog("缓存剩余章节", isPresented: $confirmsRemainingCache, titleVisibility: .visible) {
            Button("开始缓存") { cacheUpcomingChapters(limit: nil) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("先读取完整目录，再缓存当前阅读位置之后的章节。已缓存的章节会跳过。")
        }
        .sheet(isPresented: $showsCacheFailures) {
            if let failures = chapterCacheReport?.failures {
                ReaderChapterCacheFailuresSheet(failures: failures)
            }
        }
        .sheet(isPresented: $showsAppearanceManager) {
            ReaderAppearanceManager(fontName: preferenceBinding(\.fontName), themeIndex: preferenceBinding(\.themeIndex),
                                    bookPreferences: readerPreferences)
        }
        .sheet(isPresented: $showsReviewSources) {
            ReaderReviewSourcesSheet(viewModel: viewModel) {
                showsReviewSources = false
                openReviewsPanel()
            }
                .id(viewModel.currentChapter.id)
        }
        .sheet(isPresented: $showsBookReviews) {
            if let bookReviewContext {
                XBSBookReviewSheet(context: bookReviewContext, detailURL: viewModel.readerActionBookURL,
                                   book: viewModel.readerBookReviewMetadata, title: viewModel.bookTitle)
            }
        }
        .listeningSetup($listeningRequest)
        .sheet(isPresented: $isShowingTTSConfigSheet) {
            CompatibleNavigationRoot {
                TTSConfigSettingsView()
            }
        }
        .sheet(item: $pendingCloudConsent, onDismiss: {
            let action = afterCloudConsent
            afterCloudConsent = nil
            let approved = cloudConsentApproved
            cloudConsentApproved = false
            if approved { action?() }
        }) { profile in
            CloudTTSConsentView(profile: profile) {
                ttsProfileStore.selectProfile(profile)
                cloudConsentApproved = true
            }
        }
        .sheet(isPresented: $showsContentFilter, onDismiss: reloadContentAfterFilterEdit) {
            ReaderContentFilterView(bookScope: viewModel.readerFilterBookScope)
        }
        .sheet(isPresented: $showsTapZoneEditor) {
            ReaderTapZoneEditor()
        }
        .sheet(isPresented: $showsSwipeGestureEditor) {
            CompatibleNavigationRoot {
                ReaderSwipeGestureEditor(
                    showsDoneButton: true,
                    onShowTutorial: {
                        showsSwipeGestureEditor = false
                        openTutorialPanel()
                    }
                )
            }
        }
        .sheet(item: $annotationController.activeNoteDraft) { draft in
            ReaderNoteEditorSheet(
                draft: draft,
                onSave: { updated in
                    Task {
                        await annotationController.saveDraft(
                            updated,
                            repository: container.bookAnnotationRepository,
                            onToast: { msg in Task { await showToast(msg) } }
                        )
                    }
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
        }
        .sheet(item: $annotationController.activeSharePayload) { payload in
            ReaderQuoteShareSheet(payload: payload) {
                Task { await showToast("已复制") }
            }
        }
        .hidesNavigationBarCompat(allowsBackGesture: false)
        .alert("加入书架失败", isPresented: Binding(
            get: { bookshelfSaveError != nil },
            set: { if !$0 { bookshelfSaveError = nil } }
        )) {
            Button("知道了", role: .cancel) { bookshelfSaveError = nil }
        } message: { Text(bookshelfSaveError ?? "请稍后重试。") }
        .readerScopedColorScheme(readerPreferredColorScheme)
        .readerSystemStatusBar(isExiting: didRequestReaderExit, followsSystemAppearance: autoDarkMode,
                               menuVisible: isReaderChromeVisible, backgroundColor: readerBackgroundColor)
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
        .task(id: pageWindowConversionKey) {
            await updateConvertedPageWindowCandidates()
        }
        .onDisappear {
            autoReadSession.end()
            wallpaperActionTask?.cancel()
            exportTask?.cancel()
            chapterCacheTask?.cancel()
            exportFollowUp = nil
            exportPrompt = nil
            logReaderEvent("disappear flushProgress+cancelPrefetch page=\(currentPage + 1)/\(max(totalPages, 1))")
            dismissRecap()
            progressCommitTask?.cancel()
            progressCommitTask = nil
            if let handle = readingSessionHandle {
                readingSessionHandle = nil
                Task { await ReadingSessionTracker.shared.end(handle) }
            }
            pageWindowRecenterTask?.cancel()
            pageWindowRecenterTask = nil
            bookmarkRestoreTask?.cancel()
            bookmarkRestoreTask = nil
            pendingEdgeRecenter = nil
            sourceSwitchTask?.cancel()
            sourceSwitchTask = nil
            sourceSwitchingSourceID = nil
            speechFollowTask?.cancel()
            speechFollowTask = nil
            speechFollowTargetChapterIndex = nil
            updateSourceToastScope(nil)
            // PR-D：全局听书不再随页面消失停止；终止权只属于用户主动关闭/播完/数据失效
            flushVisibleProgressInBackground(reason: "disappear", notifyBookshelf: true)
            viewModel.stopAutoSave()
            #if canImport(UIKit)
            restoreOriginalBrightness()
            UIApplication.shared.isIdleTimerDisabled = false
            UIDevice.current.isBatteryMonitoringEnabled = false
            #endif
        }
        .readerOnChange(of: keepScreenOn) { value in
            #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = value || autoReadSession.phase.isAdvancing
            #endif
        }
        .readerOnChange(of: autoReadSession.phase.isAdvancing) { advancing in
            UIApplication.shared.isIdleTimerDisabled = keepScreenOn || advancing
        }
        .readerOnChange(of: readerPreferences.turnPageType) { autoReadSession.readingModeChanged(to: $0) }
        .readerOnChange(of: viewModel.bookID) { newBookID in
            clearChapterCacheBatch()
            let oldBookID = readAloudTrackedBookID ?? ""
            readerPreferences.inheritDialogueHighlight(from: oldBookID, to: newBookID)
            if !oldBookID.isEmpty {
                readerPreferences.inheritBookAppearance(from: ReaderBookAppearanceScope.onlineBookID(oldBookID),
                                                        to: ReaderBookAppearanceScope.onlineBookID(newBookID))
            }
            readAloudTrackedBookID = newBookID
            migrateReadAloudAfterBookChange(from: oldBookID, to: newBookID)
            // 阅读统计 PR2：同一页面内换到另一本书（非换源），旧书的计时到此为止，新书重新计时。
            if let handle = readingSessionHandle {
                readingSessionHandle = nil
                Task { await ReadingSessionTracker.shared.end(handle) }
            }
            readingSessionHandle = ReadingSessionTracker.shared.begin(
                bookID: newBookID, bookTitle: viewModel.bookTitle, mediaType: .text
            )
        }
        .readerOnChange(of: viewModel.currentChapter.id) { _ in
            logReaderEvent("chapterChanged title=\(viewModel.currentChapter.title) index=\(viewModel.chapterIndex)")
            logReaderEvent("chapterChanged resetPageState")
            resetReaderPageStateForChapter()
            currentPageLocation = .initial
            visibleChapterContext = nil
            pendingEdgeRecenter = nil
            lastVisiblePageSelectionKey = ""
            if currentBookmarkPageRangeSnapshot.chapterURL != normalizedChapterURLMatchText(viewModel.currentChapter.url) {
                currentBookmarkPageRangeSnapshot = ReaderBookmarkPageLayout(chapterURL: "", pageRanges: [])
            }
            syncBookmarkState()
            showTutorialNudge = false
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
            scheduleProgressCommit(pageIndex: currentPage, totalPages: totalPages)
        }
        .readerOnChange(of: scenePhase) { phase in
            if phase != .active { autoReadSession.pause() }
            if phase == .active {
                viewModel.resumeAutomaticChapterWork()
                if let handle = readingSessionHandle { ReadingSessionTracker.shared.resume(handle) }
                return
            }
            if phase == .background {
                viewModel.cancelAlternativeSourceSearch()
                sourceSwitchCancellationMessage = "已暂停换源，请返回后重新选择书源"
                sourceSwitchTask?.cancel()
            }
            if let handle = readingSessionHandle { Task { await ReadingSessionTracker.shared.pause(handle) } }
            guard phase == .inactive || phase == .background else { return }
            logReaderEvent("scenePhase=\(phase.readerLogName) flushProgress+pausePrefetch page=\(currentPage + 1)/\(max(totalPages, 1))")
            viewModel.pauseAutomaticChapterWorkForBackground()
            flushVisibleProgressInBackground(reason: "scenePhase")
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
            didRequestReaderExit = false
            #if canImport(UIKit)
            UIApplication.shared.isIdleTimerDisabled = keepScreenOn
            UIDevice.current.isBatteryMonitoringEnabled = true
            #endif
            refreshBatteryInfo()
            syncReaderBrightness()
            syncBookmarkState()
            viewModel.startAutoSave(intervalSeconds: 30)
            if readingSessionHandle == nil {
                readingSessionHandle = ReadingSessionTracker.shared.begin(
                    bookID: viewModel.bookID, bookTitle: viewModel.bookTitle, mediaType: .text
                )
            }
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
                    await viewModel.openExistingTargetBook(conflict)
                    closeChrome()
                    await showToast("已打开已有书籍")
                }
            }
            Button("覆盖现有书籍", role: .destructive) {
                Task {
                    do {
                        let message = try await viewModel.forceSwitchToSource(conflict)
                        closeChrome()
                        await showToast(message)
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
        .confirmationDialog(
            "确认购买或解锁",
            isPresented: Binding(
                get: { pendingPaymentPayload != nil },
                set: { isPresented in
                    if !isPresented {
                        pendingPaymentPayload = nil
                    }
                }
            ),
            titleVisibility: .visible
        ) {
            // 对标 Android payAction() 的结果分支处理：
            //   isAbsUrl() → WebViewActivity（内置浏览器完成支付）
            //   isTrue()   → delContent + loadChapterList（自动刷新章节）
            if let payload = pendingPaymentPayload, payload.jsResultIsAbsUrl {
                // JS 返回了 URL → 需要打开支付网页（对标 Android startActivity<WebViewActivity>）
                Button("在浏览器中完成支付") {
                    guard let payload = pendingPaymentPayload else { return }
                    Task {
                        await presentPayActionBrowser(payload)
                    }
                    pendingPaymentPayload = nil
                }
            } else if let payload = pendingPaymentPayload, payload.jsResultIsTrue {
                // JS 返回 truthy → 购买已完成，自动刷新（对标 Android delContent + loadChapterList）
                Button("已购买，刷新章节", role: .none) {
                    guard let payload = pendingPaymentPayload else { return }
                    Task {
                        await refreshChapterAfterPaySuccess(payload)
                    }
                    pendingPaymentPayload = nil
                }
            } else {
                // 降级模式：直接执行 HTTP 请求（原始行为）
                Button(isExecutingPaymentAction ? "执行中" : "执行 payAction", role: .destructive) {
                    guard let payload = pendingPaymentPayload else { return }
                    Task {
                        await executePaymentAction(payload)
                    }
                }
                .disabled(isExecutingPaymentAction)
                if let url = pendingPaymentPayload?.requestURL.flatMap(URL.init(string:)) {
                    Button("打开付款网页") {
                        #if canImport(UIKit)
                        UIApplication.shared.open(url)
                        #endif
                        pendingPaymentPayload = nil
                    }
                }
            }
            Button("取消", role: .cancel) {
                pendingPaymentPayload = nil
            }
        } message: {
            if let payload = pendingPaymentPayload {
                Text(paymentConfirmationMessage(for: payload))
            }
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
                Task { await showToast("导出失败：\(error.localizedDescription)") }
            }
            readerExportDocument = nil
        }
        .sheet(isPresented: Binding(get: { recapState != nil }, set: { if !$0 { dismissRecap() } })) {
            if let state = recapState {
                ReaderRecapSheet(bookTitle: viewModel.bookTitle, presentation: state, onDismiss: dismissRecap)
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
        ReaderPageRestoreResolver.initialTextOffset(
            chapterID: viewModel.currentChapter.id,
            pendingAdjacentChapterID: pendingAnnotationJump?.chapterID,
            pendingAdjacentTextOffset: pendingAnnotationJump?.offset,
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

    private var readerBody: some View {
        Group {
            if let content = viewModel.content {
                if isDisplayedContentReady(for: content) {
                    ReaderRendererHost(
                        bookID: viewModel.bookID,
                        chapterID: viewModel.currentChapter.id,
                        chapterIndex: viewModel.chapterIndex,
                        chapterURL: viewModel.currentChapter.url,
                        chapterSourceID: viewModel.currentChapter.sourceID,
                        bookTitle: ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode),
                        chapterTitle: ChineseConverter.convert(viewModel.currentChapter.title, mode: effectiveFanjianMode),
                        text: displayedContent(from: content),
                        contentRevision: ReaderScreenRevision.displayed(viewModel.contentRevision, mode: effectiveFanjianMode),
                        attributedText: displayedAttributedContent(from: content),
                        adjacentPageCandidates: displayedPageWindowCandidates(),
                        initialPage: rendererInitialPage,
                        initialTextOffset: rendererInitialTextOffset,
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
                        },
                        onPaginationComplete: { pageCount in
                            logReaderPageEvent("paginationReady totalPages=\(pageCount)")
                            viewModel.openingTrace?.mark("paginationReady", count: pageCount)
                            if pendingAnnotationJump?.chapterID == viewModel.currentChapter.id {
                                DispatchQueue.main.async {
                                    if pendingAnnotationJump?.chapterID == viewModel.currentChapter.id {
                                        pendingAnnotationJump = nil
                                    }
                                }
                            }
                        },
                        isChromeVisible: !barsHidden,
                        onCenterTap: {
                            toggleChrome()
                        },
                        onReachLeadingEdge: {
                            Task { await handleReachLeadingEdge() }
                        },
                        onReachTrailingEdge: {
                            Task { await handleReachTrailingEdge() }
                        },
                        speechPosition: readerSpeechPosition,
                        speechFollowMode: speechFollowMode,
                        onUserPageNavigation: handleUserPageNavigation,
                        restoreTextOffset: pendingAnnotationJump != nil,
                        navigationRevision: annotationJumpRevision,
                        mediaHTML: content.cleanContent,
                        contentTitle: ChineseConverter.convert(content.title ?? "", mode: effectiveFanjianMode),
                        onInlineAction: handleReaderInlineAction,
                        backgroundTheme: readerTheme,
                        viewportInsets: activeWindowSafeAreaInsets,
                        isViewportReady: hasMeasuredViewport,
                        defersAdjacentPagination: readerPreferences.isAdjustingTypography,
                        allowsSwipeUpExit: false,
                        onSwipeUpExit: {},
                        allowsCustomSwipeGestures: allowsCustomReaderSwipeGestures,
                        onCustomSwipeGesture: { direction, action in
                            guard allowsCustomReaderSwipeGestures else { return }
                            handleCustomSwipeGesture(direction, action: action)
                        },
                        onReadFromSelection: startReadAloudFromSelection,
                        annotations: annotationController.annotations,
                        onSelectionAction: handleReaderSelectionAction,
                        autoReadNavigation: ReaderAutoReadNavigation(
                            session: autoReadSession,
                            nextChapter: viewModel.readableChapterIndex(after:),
                            openChapter: openAutoReadChapter
                        )
                    )
                    .ignoresSafeArea()
                    .accessibilityIdentifier("reader.content")
                } else {
                    ProgressView("正在转换文本…")
                        .tint(readerTextColor)
                }
            } else if viewModel.isLoading {
                ProgressView("加载正文中…")
                    .tint(readerTextColor)
            } else {
                Text("暂无正文")
                    .foregroundStyle(readerSubTextColor)
            }
        }
        .foregroundStyle(readerTextColor)
    }

    private var readerChrome: some View {
        let topHeight = readerSafeAreaTopInset + ReadingChromeStyle.topBarHeight
        let bottomHeight = readerSafeAreaBottomInset + readerBottomChromeHeight
        let showsFloatingActions = !barsHidden && activePanel == nil
        let barsYield = barsHidden || activePanel == .catalog || renderedPanel == .catalog
        // Before the renderer is ready there is no center-tap handler to reveal
        // chrome. Offer a quiet exit on the reading background while it loads.
        let showsLoadingExit = barsHidden && activePanel == nil && renderedPanel == nil && blockingIssue == nil
            && (viewModel.isLoading || (viewModel.content.map { !isDisplayedContentReady(for: $0) } ?? true))

        return ZStack {
            topOverlay
                .frame(height: topHeight, alignment: .bottom)
                .offset(y: barsYield && !reduceMotion ? -topHeight : 0)
                .opacity(barsYield ? 0 : 1)
                .animation(readerChromeAnimation, value: barsYield)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(!barsYield)
                .accessibilityHidden(barsYield)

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

            // 左上「?」看翻页区域，右侧悬浮听书/夜间；随工具栏淡入并从屏边滑入。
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
                .offset(y: barsYield && !reduceMotion ? bottomHeight : 0)
                .opacity(barsYield ? 0 : 1)
                .animation(readerChromeAnimation, value: barsYield)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(!barsYield)
                .accessibilityHidden(barsYield)
        }
        .overlay(alignment: .bottomTrailing) {
            ReaderFloatingActionColumn(items: readerFloatingActions)
                .padding(.trailing, viewportSafeAreaInsets.trailing + AppSpacing.small)
                .padding(.bottom, bottomHeight + 20)
                .offset(x: showsFloatingActions || reduceMotion ? 0 : 60)
                .opacity(showsFloatingActions ? 1 : 0)
                .animation(readerChromeAnimation, value: showsFloatingActions)
                .allowsHitTesting(showsFloatingActions)
                .accessibilityHidden(!showsFloatingActions)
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
        if AppSkinLayout.active.readerBars.isInk {
            inkTopOverlay
        } else {
            classicTopOverlay
        }
    }

    private static let inkTopIconSize: CGFloat = 44

    private var inkTopOverlay: some View {
        let spacing: CGFloat = 2
        // Keep the title centered within the window while reserving equal space on both sides.
        let titleInset = 2 * (Self.inkTopIconSize + spacing)
            + max(viewportSafeAreaInsets.leading, viewportSafeAreaInsets.trailing)
        return ZStack {
            VStack(spacing: 1) {
                Text(ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode))
                    .appChromeFont(size: 15.5, weight: .semibold)
                    .foregroundStyle(InkReader.text)
                    .lineLimit(1)
                if !visibleChapterTitle.isEmpty {
                    Text(ChineseConverter.convert(visibleChapterTitle, mode: effectiveFanjianMode))
                        .appChromeFont(size: 11)
                        .foregroundStyle(InkReader.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(viewModel.bookTitle)
            .accessibilityIdentifier("reader.chapter.title")
            .accessibilityValue(visibleChapterTitle)
            .padding(.horizontal, titleInset)

            HStack(spacing: spacing) {
                inkTopIconButton(systemImage: "chevron.left", accessibilityLabel: "返回") {
                    exitReader(reason: "backButton")
                }
                .accessibilityIdentifier("reader.back.button")
                Spacer(minLength: 0)
                inkTopIconButton(
                    systemImage: isCurrentPageBookmarked ? "bookmark.fill" : "bookmark",
                    tint: isCurrentPageBookmarked ? InkReader.accent : InkReader.text.opacity(0.88),
                    accessibilityLabel: bookmarkToggleAccessibilityLabel,
                    action: toggleBookmark
                )
                inkTopIconButton(systemImage: "ellipsis", accessibilityLabel: "更多") {
                    openPanel(.tools)
                }
                .accessibilityIdentifier("reader.toolbar.more")
            }
            .padding(.leading, viewportSafeAreaInsets.leading)
            .padding(.trailing, viewportSafeAreaInsets.trailing)
        }
        .padding(.horizontal, 6)
        .padding(.top, readerSafeAreaTopInset)
        .frame(height: readerSafeAreaTopInset + ReadingChromeStyle.topBarHeight, alignment: .bottom)
        .background(InkChrome.paperBar.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle().fill(InkReader.hairline).frame(height: 0.5)
        }
    }

    private func inkTopIconButton(systemImage: String, tint: Color = InkReader.text.opacity(0.88),
                                  accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            Image(systemName: systemImage)
                .appChromeFont(size: 17, weight: .medium)
                .foregroundStyle(tint)
                .frame(width: Self.inkTopIconSize, height: Self.inkTopIconSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel(accessibilityLabel)
    }

    private var classicTopOverlay: some View {
        HStack(spacing: 0) {
            readerChromeIconButton(assetName: "target_back", highlightedAssetName: "target_back_hl", accessibilityLabel: "返回") {
                exitReader(reason: "backButton")
            }
            .accessibilityIdentifier("reader.back.button")

            // 香色顶栏只放书名；章节名在正文页眉里。标识沿用 reader.chapter.title，
            // value 仍是当前章节（UI 测试按 value 断言章节）。
            Text(ChineseConverter.convert(viewModel.bookTitle, mode: effectiveFanjianMode))
                .appChromeFont(size: 17)
                .foregroundStyle(ReadingChromeStyle.iconTint)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("reader.chapter.title")
                .accessibilityValue(visibleChapterTitle)

            readerChromeIconButton(
                assetName: isCurrentPageBookmarked ? "target_shoucang_hl" : "target_shoucang",
                highlightedAssetName: "target_shoucang_hl",
                accessibilityLabel: bookmarkToggleAccessibilityLabel,
                action: toggleBookmark
            )

            readerChromeIconButton(assetName: "target_more", highlightedAssetName: "target_more_hl", accessibilityLabel: "更多") {
                openPanel(.tools)
            }
            .accessibilityIdentifier("reader.toolbar.more")
        }
        .padding(.horizontal, 6)
        .padding(.leading, viewportSafeAreaInsets.leading)
        .padding(.trailing, viewportSafeAreaInsets.trailing)
        .padding(.top, readerSafeAreaTopInset)
        .frame(height: readerSafeAreaTopInset + ReadingChromeStyle.topBarHeight, alignment: .bottom)
        .background(readerChromeBackground.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.black.opacity(0.55))
                .frame(height: 1)
        }
    }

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

    private func exitReader(reason: String) {
        guard !didRequestReaderExit, !viewModel.isAddingToBookshelf else { return }
        autoReadSession.end()
        AppHaptics.light()
        didRequestReaderExit = true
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
            && !viewModel.isAddingToBookshelf
            && renderedPanel == nil
            && blockingIssue == nil
            && !viewModel.isLoading
            && !viewModel.isSwitchingSource
            && !isPreparingReaderExport
            && !didRequestReaderExit
    }

    private func handleCustomSwipeGesture(_ direction: ReaderSwipeDirection, action: ReaderSwipeGestureAction) {
        guard action != .none else { return }
        AppHaptics.light()
        switch action {
        case .none:
            break
        case .exitReader:
            exitReader(reason: "customSwipe_\(direction.rawValue)")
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
            toggleChrome()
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

    @ViewBuilder
    private var bottomOverlay: some View {
        if AppSkinLayout.active.readerBars.isInk {
            inkBottomOverlay
        } else {
            classicBottomOverlay
        }
    }

    private var readerToolbarItems: [ReaderBottomToolbar.Item] {
        [
            .init(id: "catalog", title: "目录", assetName: "target_mulu", selectedAssetName: "target_mulu_hl", isSelected: activePanel == .catalog) {
                togglePanel(.catalog)
            },
            // target_yudu 是「预读」图标，即香色底栏的「缓存」。
            .init(id: "cache", title: "缓存", assetName: "target_yudu", selectedAssetName: "target_yudu_hl", isSelected: activePanel == .cache) {
                togglePanel(.cache)
            },
            .init(id: "settings", title: "设置", assetName: "target_zihao", selectedAssetName: "target_zihao_hl", isSelected: activePanel == .settings || activePanel == .typography || activePanel == .theme || activePanel == .paging || activePanel == .fonts || activePanel == .interaction) {
                togglePanel(.settings)
            },
            .init(id: "sourceSwitch", title: "换源", assetName: "target_shuaxin", selectedAssetName: "target_shuaxin_hl", isSelected: activePanel == .sourceSwitch) {
                togglePanel(.sourceSwitch)
            },
        ]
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

    /// 进度控制随底栏出现，二级面板打开时为面板内容让出空间。
    private var inkBottomOverlay: some View {
        VStack(spacing: 0) {
            if inkShowsProgressStrip {
                readerChapterStepper
                    .frame(height: Self.inkProgressHeight)
                    .padding(.horizontal, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(spacing: 0) {
                InkReaderBarIcon(systemImage: "list.bullet", accessibilityLabel: "目录",
                                 isSelected: activePanel == .catalog) {
                    togglePanel(.catalog)
                }
                InkReaderBarIcon(systemImage: "arrow.down.circle", accessibilityLabel: "缓存",
                                 isSelected: activePanel == .cache) {
                    togglePanel(.cache)
                }
                InkReaderBarIcon(systemImage: nil, text: "A", accessibilityLabel: "设置",
                                 isSelected: activePanel == .settings || activePanel == .typography || activePanel == .theme || activePanel == .paging || activePanel == .fonts || activePanel == .interaction) {
                    togglePanel(.settings)
                }
                InkReaderBarIcon(systemImage: "arrow.triangle.2.circlepath", accessibilityLabel: "换源",
                                 isSelected: activePanel == .sourceSwitch) {
                    togglePanel(.sourceSwitch)
                }
            }
            .frame(height: Self.inkBarHeight)
        }
        .padding(.horizontal, 6)
        .padding(.leading, viewportSafeAreaInsets.leading)
        .padding(.trailing, viewportSafeAreaInsets.trailing)
        .padding(.bottom, readerSafeAreaBottomInset)
        .background(InkChrome.paperBar.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.onChrome(0.07))
                .frame(height: 0.5)
                .opacity(activePanel == nil ? 1 : 0)
        }
        .animation(readerChromeAnimation, value: inkShowsProgressStrip)
    }

    private var classicBottomOverlay: some View {
        VStack(spacing: 0) {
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
            .frame(height: ReadingChromeStyle.stepperHeight)
            .background(readerChromeControlBackground)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(ReadingChromeStyle.subtleFill)
                    .frame(height: 1)
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(ReadingChromeStyle.wellFill)
                    .frame(height: 1)
            }

            ReaderBottomToolbar(
                items: [
                    .init(id: "catalog", title: "目录", assetName: "target_mulu", selectedAssetName: "target_mulu_hl", isSelected: activePanel == .catalog) {
                        togglePanel(.catalog)
                    },
                    // target_yudu 是「预读」图标，即香色底栏的「缓存」。
                    .init(id: "cache", title: "缓存", assetName: "target_yudu", selectedAssetName: "target_yudu_hl", isSelected: activePanel == .cache) {
                        togglePanel(.cache)
                    },
                    .init(id: "settings", title: "设置", assetName: "target_zihao", selectedAssetName: "target_zihao_hl", isSelected: activePanel == .settings || activePanel == .typography || activePanel == .theme || activePanel == .paging || activePanel == .fonts || activePanel == .interaction) {
                        togglePanel(.settings)
                    },
                    .init(id: "sourceSwitch", title: "换源", assetName: "target_shuaxin", selectedAssetName: "target_shuaxin_hl", isSelected: activePanel == .sourceSwitch) {
                        togglePanel(.sourceSwitch)
                    },
                ],
                accent: readerChromeAccent,
                animation: readerChromeAnimation
            )
            .padding(.horizontal, AppSpacing.xSmall)
            .frame(height: readerMainToolbarHeight)
            .background(readerChromeBackground)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(ReadingChromeStyle.hairline)
                    .frame(height: 1)
            }
        }
        .padding(.leading, viewportSafeAreaInsets.leading)
        .padding(.trailing, viewportSafeAreaInsets.trailing)
        .padding(.bottom, readerSafeAreaBottomInset)
        .background(readerChromeBackground.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.black.opacity(0.50))
                .frame(height: 1)
        }
    }

    private var currentToolbarProgress: Double {
        ReaderPaginationController.progress(currentPage: currentPage, totalPages: totalPages)
    }

    private var bottomToolbarSafePadding: CGFloat {
        max(viewportSafeAreaInsets.bottom, 10)
    }

    private var readerToolbarPanelBottomOffset: CGFloat {
        readerBottomChromeHeight + readerSafeAreaBottomInset
    }

    private var isReaderChromeVisible: Bool {
        !barsHidden
    }

    private var readerChromeBackground: Color {
        ReadingChromeStyle.background
    }

    private var readerChromeControlBackground: Color {
        ReadingChromeStyle.controlBackground
    }

    private var readerChromeAccent: Color {
        ReadingChromeStyle.accent
    }

    private func readerBackdropOpacity(for panel: ReaderPanel) -> Double {
        switch panel {
        case .settings, .paging, .typography, .fonts, .theme, .interaction, .tools, .sourceSwitch, .speech, .cache, .reviews:
            return 0.10
        case .catalog:
            return 0.28
        case .tutorial:
            return AppSkinLayout.active.readerTutorial.isInk ? 0.42 : 0.28
        }
    }

    private func readerChromeIconButton(
        assetName: String,
        highlightedAssetName: String,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(assetName)
                .resizable()
                .scaledToFit()
                .frame(width: 34, height: 34)
                .frame(width: 44, height: ReadingChromeStyle.topBarHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(ReaderAssetButtonStyle(highlightedAssetName: highlightedAssetName, imageSize: 34))
        .accessibilityLabel(accessibilityLabel)
    }

    private var compactStatusOverlay: some View {
        GeometryReader { geometry in
            // Share full-page coordinates with the UIKit canvas, so widget
            // offsets and the space reserved for them follow one contract.
            let layout = ReaderViewportLayout(
                bounds: CGRect(origin: .zero, size: geometry.size),
                safeAreaInsets: activeWindowSafeAreaInsets,
                horizontalPadding: 0, topMargin: 0, bottomMargin: 0,
                widgetInsets: widgetInsets, visibility: pageInfoVisibility,
                allowsDoubleColumn: false, fontSize: CGFloat(fontSize), isScroll: true
            )
            ZStack(alignment: .topLeading) {
                if showChapterTitle {
                    Text(ReaderInlineMedia.displayTitle(contentTitle: "", chapterTitle: visibleChapterTitle))
                        .font(Font(pageInfoVisibility.headerStyle.font))
                        .foregroundStyle(readerSubTextColor.opacity(0.62))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: layout.title.width, height: layout.title.height, alignment: .leading)
                        .position(x: layout.title.midX, y: layout.title.midY)
                        .accessibilityIdentifier("reader.page.title")
                }
                if pageInfoVisibility.showsFooter {
                    compactStatusFooter
                        .frame(width: layout.footer.width, height: layout.footer.height)
                        .position(x: layout.footer.midX, y: layout.footer.midY)
                }
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private var compactStatusFooter: some View {
        HStack(alignment: .center, spacing: 0) {
            HStack(spacing: 6) {
                if showTime {
                    Text(timeText)
                        .monospacedDigit()
                }

                // 电量未知（模拟器等）时与阅读内核保持一致：图标与百分比都不渲染，
                // 而不是显示一个假的 0%。
                if showBatteryView, validBatteryLevel != nil {
                    batteryIndicator
                }

                if showBatteryLabel, validBatteryLevel != nil {
                    Text(batteryText)
                        .monospacedDigit()
                }
            }
            .appChromeFont(size: 11, weight: .regular)
            .foregroundStyle(readerSubTextColor.opacity(0.62))

            Spacer(minLength: 8)

            if !progressDisplayText.isEmpty {
                Text(progressDisplayText)
                    .appChromeFont(size: 11, weight: .regular)
                    .foregroundStyle(readerSubTextColor.opacity(0.62))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .accessibilityIdentifier("reader.progress")
            }
        }
    }

    private var readerInlineLoadingOverlay: some View {
        VStack {
            HStack(spacing: AppSpacing.small) {
                ProgressView()
                    .controlSize(.small)
                    .tint(readerSubTextColor)
                Text("正在打开章节…")
                    .appChromeFont(size: 13, weight: .medium)
                    .foregroundStyle(readerSubTextColor.opacity(0.92))
            }
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, AppSpacing.small)
            .background(readerBackgroundColor.opacity(0.86))
            .clipShape(Capsule())
            .padding(.top, 18)
            Spacer()
        }
        .allowsHitTesting(false)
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

    @ViewBuilder
    private var activePanelOverlay: some View {
        if let renderedPanel {
            switch renderedPanel {
            case .catalog:
                if isRenderedPanelVisible {
                    catalogFullScreenOverlay
                        .transition(AppSkinBehavior.active.readerCatalogSlidesUp ? .appMove(edge: .bottom) : .appMove(edge: .leading))
                }
            case .tutorial:
                tutorialPanelOverlay
            case .settings, .paging, .theme, .interaction, .tools, .speech, .cache, .reviews, .typography, .fonts, .sourceSwitch:
                toolbarExtensionOverlay(for: renderedPanel)
            default:
                // .catalog/.tutorial are handled by dedicated branches above.
                EmptyView()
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
                toolbarHeight: readerBottomChromeHeight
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

    /// One shell for every secondary route. Only the content region scrolls;
    /// the complete foreground chrome and home indicator are reserved once.
    private func toolbarExtensionOverlay(for panel: ReaderPanel) -> some View {
        GeometryReader { proxy in
            let allocation = ReaderPanelLayoutPolicy.allocate(
                idealContentHeight: toolbarExtensionIdealHeight(for: panel),
                containerHeight: proxy.size.height,
                safeBottom: readerSafeAreaBottomInset,
                toolbarHeight: readerBottomChromeHeight,
                chromeReserve: 44
            )
            bottomMovingPanel(height: allocation.outerHeight) {
                VStack(spacing: 0) {
                    ReaderToolbarPanelHeader(
                        title: panel.title,
                        backTitle: panelNavigation.parent?.title,
                        onBack: panelNavigation.parent.map { parent in { openPanel(parent, returningToParent: true) } },
                        onClose: closeActivePanel
                    )
                    ScrollView(.vertical, showsIndicators: true) {
                        toolbarExtensionPanelContent(for: panel)
                            .frame(maxWidth: .infinity, alignment: .top)
                            .id(panel.id)
                            .transition(panelContentTransition)
                    }
                    .frame(height: allocation.contentHeight, alignment: .top)
                    .clipped()
                    .accessibilityIdentifier("reader.panel.content")
                }
                .modifier(InkPanelCardShell())
                .padding(.leading, viewportSafeAreaInsets.leading)
                .padding(.trailing, viewportSafeAreaInsets.trailing)
                .padding(.bottom, readerToolbarPanelBottomOffset)
            }
            .animation(readerChromeAnimation, value: allocation.outerHeight)
            .clipped()
        }
        .ignoresSafeArea(edges: .bottom)
        .transition(reduceMotion ? .opacity : .offset(y: toolbarExtensionIdealHeight(for: panel) + 44))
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

    private var readerMainToolbarHeight: CGFloat { ReadingChromeStyle.toolbarHeight }
    private var readerBottomChromeHeight: CGFloat {
        guard AppSkinLayout.active.readerBars.isInk else { return readerMainToolbarHeight + ReadingChromeStyle.stepperHeight }
        // 面板打开时收起进度行，保持面板的可用高度。
        return Self.inkBarHeight + (inkShowsProgressStrip ? Self.inkProgressHeight : 0)
    }

    private static let inkBarHeight: CGFloat = 56
    private static let inkProgressHeight: CGFloat = 56

    private var inkShowsProgressStrip: Bool {
        activePanel == nil && renderedPanel == nil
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
        case .typography:
            readerPaibanDrawer
        case .fonts:
            readerFontDrawer
        case .theme:
            if ReaderChromeAppearanceKind.active.offersPaperBackgrounds {
                // 灯下和夜阑各自展示配套纸张，纯色栏不混入另一套主题的纸。
                let paperIDs = ReaderChromeAppearanceKind.active == .yelan
                    ? ReaderThemeOption.yelanPaperIDs
                    : ReaderThemeOption.dengxiaPaperIDs
                DengxiaPaperPanel(
                    selected: readerTheme,
                    papers: paperIDs.map { readerThemeOption(id: $0) },
                    plain: ReaderThemeOption.presets.filter {
                        !$0.isYelanPaper && !ReaderThemeOption.dengxiaPaperIDs.contains($0.id)
                    },
                    imported: appearance.themeOptions.filter { $0.isCustom },
                    onSelect: selectReaderTheme,
                    onImport: {
                        performWallpaperAction {
                            try await appearance.requireWallpaperAccess()
                            showsAppearanceManager = true
                        }
                    }
                )
            } else {
                readerThemeToolbarPanel
            }
        case .interaction:
            readerInteractionToolbarPanel
        case .tools:
            readerToolsToolbarPanel
        case .speech:
            readerSpeechToolbarPanel
        case .cache:
            readerCacheToolbarPanel
        case .reviews:
            readerReviewsToolbarPanel
        case .sourceSwitch:
            sourceSwitchPanelContent.padding(18)
        default:
            EmptyView()
        }
    }

    /// Ideal content heights for toolbar-extension panels. These are starting
    /// points for the layout policy, not hard limits: short containers shrink
    /// the budget and the content scrolls.
    private func toolbarExtensionIdealHeight(for panel: ReaderPanel) -> CGFloat {
        switch panel {
        case .settings:
            return 368
        case .paging:
            return 278
        case .typography:
            return 410
        case .fonts:
            return 348
        case .theme:
            return ReaderChromeAppearanceKind.active.themePanelHeight
        case .interaction:
            return 320
        case .tools:
            return 264
        case .speech:
            return 214
        case .cache:
            return 132
        case .reviews:
            return 286
        case .sourceSwitch:
            return viewModel.availableSources.isEmpty ? 206 : 360
        default:
            return 268
        }
    }

    private var toolsPanelContent: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                panelSection("快捷动作") {
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                        toolActionTile(title: String(localized: "自动阅读"), systemImage: "play.circle", action: startAutoRead)
                            .accessibilityIdentifier("reader.autoRead.start")
                            .disabled(!canStartAutoRead)
                        toolActionTile(title: "刷新正文", systemImage: "arrow.clockwise") {
                            closeActivePanel()
                            Task {
                                _ = await viewModel.reload()
                            }
                        }
                        toolActionTile(title: "换源阅读", systemImage: "arrow.triangle.2.circlepath") {
                            presentSourceSwitchPanel()
                        }
                        toolActionTile(title: "全文搜索", systemImage: "text.magnifyingglass") {
                            closeActivePanel()
                            showsBookSearch = true
                        }
                        toolActionTile(title: "章节段评", systemImage: "bubble.left.and.bubble.right") {
                            openReviewsPanel()
                        }
                        if OnDeviceReadingAIService.isAvailable {
                            toolActionTile(title: "前情回顾", systemImage: "sparkles") {
                                closeActivePanel()
                                requestRecap()
                            }
                            .accessibilityIdentifier("reader.recap.button")
                        }
                        toolActionTile(title: "缓存后续", systemImage: "square.and.arrow.down") {
                            openPanel(.cache)
                            cacheUpcomingChapters(limit: 5)
                        }
                        toolActionTile(title: readAloudSession.isPlaying ? "停止听书" : "听书当前章", systemImage: "headphones") {
                            if readAloudSession.isPlaying {
                                readAloudSession.stop()
                            } else {
                                chooseListeningMode { startReadAloudFromCurrentLocation() }
                            }
                        }
                        if readAloudResumeProgress != nil {
                            toolActionTile(title: "跳到听书进度", systemImage: "arrow.uturn.backward") {
                                jumpToSavedListeningPosition()
                            }
                        }
                        toolActionTile(title: "导出TXT", systemImage: "doc.text") {
                            exportBook(format: .txt)
                        }
                        toolActionTile(title: "导出EPUB", systemImage: "book") {
                            exportBook(format: .epub)
                        }
                    }
                }

                panelSection("阅读偏好") {
                    Toggle("阅读时屏幕常亮", isOn: preferenceBinding(\.keepScreenOn))
                        .toggleStyle(.switch)
                        .tint(.orange)
                    Toggle("阅读时自动深色模式", isOn: preferenceBinding(\.autoDarkMode))
                        .toggleStyle(.switch)
                        .tint(.orange)
                    Toggle("阅读时自动隐藏小横条", isOn: preferenceBinding(\.autoHideHomeIndicator))
                        .toggleStyle(.switch)
                        .tint(.orange)
                }

                panelSection("诊断与恢复") {
                    panelLinkRow(
                        title: "复制诊断信息",
                        subtitle: "包含书籍、章节、目录和最近一次错误信息。"
                    ) {
                        copyDiagnosticsToPasteboard()
                    }
                    if viewModel.catalogNotice != nil {
                        panelLinkRow(
                            title: "重试目录",
                            subtitle: viewModel.catalogNotice ?? ""
                        ) {
                            Task {
                                _ = await viewModel.reloadCatalog()
                            }
                        }
                    }
                }
            }
            .padding(.bottom, 4 + readerSafeAreaBottomInset)
        }
        .frame(maxHeight: 520)
    }

    private var readerSettingsPanel: some View {
        ReaderQuickSettingsPanel(
            fontSize: preferenceBinding(\.fontSize),
            fontWeight: preferenceBinding(\.fontWeight),
            horizontalPadding: preferenceBinding(\.horizontalPadding),
            lineSpacing: preferenceBinding(\.lineSpacing),
            brightness: $uiStore.readerBrightness,
            selectedTheme: readerTheme,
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
                openPanel(.typography)
            },
            onOpenFontSettings: {
                openPanel(.fonts)
            },
            onOpenMoreSettings: {
                openPanel(.interaction)
            },
            onBrightnessChange: applyReaderBrightness(_:)
        )
    }

    private var pagingPanel: some View {
        ReaderPagingPanel(
            progress: currentToolbarProgress,
            totalPages: totalPages,
            currentPage: currentPage,
            turnPageType: readerPreferences.turnPageType,
            pageTurnAnimationEnabled: readerPreferences.pageTurnAnimationEnabled,
            onBack: nil,
            onTurnPageTypeChange: { newType in
                readerPreferences.turnPageType = newType
            },
            onPageTurnAnimationChange: { enabled in
                readerPreferences.pageTurnAnimationEnabled = enabled
            },
            onProgressChange: { value in
                guard let page = ReaderPaginationController.pageIndex(forProgress: value, totalPages: totalPages) else { return }
                currentPage = page
            },
            onPreviousChapter: {
                Task { await switchChapter(previous: true, jumpToLastInTarget: false) }
            },
            onNextChapter: {
                Task { await switchChapter(previous: false, jumpToLastInTarget: false) }
            },
            onShowTutorial: openTutorialPanel
        )
    }

    private var readerPaibanDrawer: some View {
        VStack(spacing: 0) {
            ReaderTypographySectionPicker(selection: $paibanSection)
                .padding(.horizontal, AppSpacing.large)
                .padding(.vertical, AppSpacing.compact)

            ReaderSettingsDivider()

            VStack(spacing: 0) {
                if paibanSection == .body {
                    // Section 1: 排版方案预设列表 (1:1 香色闺阁 TextReadPaibanList 样式)
                    ForEach(ReaderLayoutPreset.presets(for: ReaderPreferencesStore.defaultDeviceClass), id: \.id) { preset in
                        let isSelected = layoutPresetID == preset.id
                        Button {
                            layoutPresetID = preset.id
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(preset.title)
                                        .appChromeFont(size: 16, weight: isSelected ? .semibold : .regular)
                                        .foregroundStyle(isSelected ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.88))
                                    Text("行距 \(Int(preset.lineSpacing)) · 段距 \(Int(preset.paragraphSpacing)) · 边距 \(Int(preset.horizontalMargin))")
                                        .appChromeFont(size: 12)
                                        .foregroundStyle(ReadingChromeStyle.onChrome(0.44))
                                }
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .appChromeFont(size: 15, weight: .bold)
                                        .foregroundStyle(ReaderSettingsStyle.accent)
                                }
                            }
                            .padding(.horizontal, AppSpacing.large)
                            .padding(.vertical, AppSpacing.compact)
                            .contentShape(Rectangle())
                            .background(isSelected ? ReaderSettingsStyle.accent.opacity(0.08) : Color.clear)
                        }
                        .buttonStyle(.plain)

                        ReaderSettingsDivider()
                    }
                }

                ReaderTypographyAdjustmentRows(preferences: readerPreferences, theme: readerTheme,
                                               bookID: viewModel.bookID, viewportInsets: viewportSafeAreaInsets,
                                               allowsDialogueHighlight: allowsDialogueHighlight,
                                               selectedSection: $paibanSection)
                    .padding(.horizontal, AppSpacing.large)
                    .padding(.vertical, 8)

                if paibanSection == .body {
                    Text("字距控制文字之间的留白；可按加减按钮微调。调整后保留阅读位置。")
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.44))
                        .padding(.horizontal, AppSpacing.large)
                        .padding(.bottom, AppSpacing.compact)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
    }

    @ViewBuilder
    private var readerFontDrawer: some View {
        if AppSkinLayout.active.readerFontDrawer.isInk {
            inkFontDrawer
        } else {
            classicFontDrawer
        }
    }

    /// 新版字体页：每种字体一张卡片，直接用该字体写一句样张；选中的卡片朱砂描边并带勾。
    private var inkFontDrawer: some View {
        VStack(spacing: 12) {
            appearanceManagementButton

            ReaderSettingsFontWeightStepper(fontWeight: preferenceBinding(\.fontWeight))

            VStack(spacing: 8) {
                ForEach(appearance.fontOptions) { option in
                    let isSelected = (option.fontName == readerFontName) || (option.fontName.isEmpty && readerFontName.isEmpty)
                    Button {
                        AppHaptics.selection()
                        selectReaderFont(option)
                    } label: {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("读书之乐乐何如 Aa")
                                    .font(option.fontName.isEmpty ? .system(size: 19) : .custom(option.fontName, size: 19))
                                    .foregroundStyle(InkReader.text)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                HStack(spacing: 6) {
                                    Text(option.title)
                                        .appChromeFont(size: 12, weight: .semibold)
                                        .foregroundStyle(isSelected ? InkReader.accent : InkReader.secondary)
                                    if !option.detail.isEmpty {
                                        Text(option.detail)
                                            .appChromeFont(size: 11.5)
                                            .foregroundStyle(InkReader.tertiary)
                                    }
                                }
                            }
                            Spacer(minLength: 8)
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .appChromeFont(size: 20, weight: .medium)
                                .foregroundStyle(isSelected ? InkReader.accent : InkReader.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(isSelected ? InkReader.accentSoft.opacity(0.55) : InkReader.fill)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(InkReader.accent.opacity(isSelected ? 0.8 : 0), lineWidth: 1.2)
                        )
                        .animation(reduceMotion ? nil : InkReader.selectSpring, value: isSelected)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(InkReaderPressStyle())
                    .accessibilityIdentifier("reader.font.\(option.id)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
    }

    private var classicFontDrawer: some View {
        VStack(spacing: 0) {
            appearanceManagementButton

            ReaderSettingsFontWeightStepper(fontWeight: preferenceBinding(\.fontWeight))
                .padding(.horizontal, AppSpacing.large)
                .padding(.vertical, AppSpacing.compact)

            ReaderSettingsDivider()

            VStack(spacing: 0) {
                ForEach(appearance.fontOptions) { option in
                    let isSelected = (option.fontName == readerFontName) || (option.fontName.isEmpty && readerFontName.isEmpty)
                    Button {
                        selectReaderFont(option)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.title)
                                    .font(option.fontName.isEmpty ? .system(size: 16) : .custom(option.fontName, size: 16))
                                    .foregroundStyle(isSelected ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.88))
                                if !option.detail.isEmpty {
                                    Text(option.detail)
                                        .appChromeFont(size: 12)
                                        .foregroundStyle(ReadingChromeStyle.onChrome(0.44))
                                }
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .appChromeFont(size: 15, weight: .bold)
                                    .foregroundStyle(ReaderSettingsStyle.accent)
                            }
                        }
                        .padding(.horizontal, AppSpacing.large)
                        .padding(.vertical, AppSpacing.compact)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(isSelected ? ReaderSettingsStyle.accent.opacity(0.08) : Color.clear)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("reader.font.\(option.id)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])

                    ReaderSettingsDivider()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
    }

    private var typographyPanelContent: some View {
        ScrollView(showsIndicators: true) {
            VStack(alignment: .leading, spacing: 18) {
                appearanceManagementButton
                panelSection("字体") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(appearance.fontOptions) { option in
                                fontPreviewButton(for: option)
                            }
                        }
                        .padding(.vertical, AppSpacing.xSmall)
                    }

                    Text("切换后会重新分页，但保留当前阅读位置。")
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)

                    typographyStepRow(
                        title: "字号",
                        value: preferenceBinding(\.fontSize),
                        range: ReaderTypographyLimits.fontSize,
                        step: 1
                    )

                    typographyStepRow(
                        title: "行距",
                        value: preferenceBinding(\.lineSpacing),
                        range: 0...20,
                        step: 1
                    )
                }

                panelSection("排版") {
                    Picker("香色预设", selection: layoutPresetBinding) {
                        ForEach(ReaderLayoutPreset.presets(for: ReaderPreferencesStore.defaultDeviceClass)) { preset in
                            Text(preset.title).tag(preset.id)
                        }
                    }
                    .pickerStyle(.segmented)

                    Picker("对齐", selection: preferenceBinding(\.alignmentRaw)) {
                        Text("左对齐").tag(0)
                        Text("居中").tag(1)
                        Text("右对齐").tag(2)
                        Text("两端对齐").tag(3)
                    }
                    .pickerStyle(.segmented)

                    VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                        HStack {
                            Text("繁简转换（当前书）")
                                .appChromeFont(size: 13, weight: .medium)
                                .foregroundStyle(ReadingChromeStyle.secondaryText)
                            Spacer()
                        }

                        Picker("繁简转换", selection: Binding(
                            get: { viewModel.bookExtra?.fanjianMode ?? -1 },
                            set: { newValue in
                                Task {
                                    await viewModel.setBookFanjianMode(newValue >= 0 ? newValue : nil)
                                }
                            }
                        )) {
                            ForEach(ChineseConversionMode.allCases) { mode in
                                Text(mode.title).tag(mode.rawValue)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("reader.typography.fanjianMode.picker")

                        if (viewModel.bookExtra?.fanjianMode ?? -1) < 0 {
                            Text("当前跟随全局设置（\(ChineseConversionMode(rawValue: fanjianMode)?.title ?? "保持原文")）")
                                .appChromeFont(size: 11)
                                .foregroundStyle(ReadingChromeStyle.secondaryText.opacity(0.8))
                        }
                    }

                    typographyStepRow(
                        title: "左右边距",
                        value: preferenceBinding(\.horizontalPadding),
                        range: ReaderTypographyLimits.horizontalPadding,
                        step: 1
                    )

                    typographyStepRow(
                        title: "上边距",
                        value: preferenceBinding(\.topMargin),
                        range: ReaderTypographyLimits.topMargin,
                        step: 1
                    )

                    typographyStepRow(
                        title: "下边距",
                        value: preferenceBinding(\.bottomMargin),
                        range: ReaderTypographyLimits.bottomMargin,
                        step: 1
                    )

                    typographyStepRow(
                        title: "首行缩进",
                        value: preferenceBinding(\.headIndentCharacters),
                        range: ReaderTypographyLimits.headIndentCharacters,
                        step: 1
                    )

                    typographyStepRow(
                        title: "字距",
                        value: preferenceBinding(\.wordSpacing),
                        range: -2...6,
                        step: 0.5
                    )

                    typographyStepRow(
                        title: "段间距",
                        value: preferenceBinding(\.paragraphSpacing),
                        range: 0...40,
                        step: 1
                    )

                    typographyStepRow(
                        title: "字重",
                        value: preferenceBinding(\.fontWeight),
                        range: -3...6,
                        step: 1
                    )
                }

                panelSection("页眉页脚位置") {
                    ReaderPageInfoPreview(preferences: readerPreferences, theme: readerTheme,
                                          viewportInsets: viewportSafeAreaInsets)
                    typographyStepRow(title: "页眉上边距", value: preferenceBinding(\.widgetTitleTop), range: ReaderTypographyLimits.widgetTitleTop, step: 1)
                    typographyStepRow(title: "页眉左边距", value: preferenceBinding(\.widgetTitleLeft), range: 0...200, step: 1)
                    typographyStepRow(title: "页脚下边距", value: preferenceBinding(\.widgetBottom), range: ReaderTypographyLimits.widgetBottom, step: 1)
                    typographyStepRow(title: "页脚左边距", value: preferenceBinding(\.widgetLeft), range: 0...200, step: 1)
                    typographyStepRow(title: "页脚右边距", value: preferenceBinding(\.widgetRight), range: 0...200, step: 1)
                    Text("负数让页眉上移、页脚下移，直到页面边缘。")
                        .appChromeFont(size: 11)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
                }

                panelSection("标题排版") {
                    Picker("标题对齐", selection: preferenceBinding(\.titleAlignmentRaw)) {
                        Text("靠左").tag(0)
                        Text("居中").tag(1)
                        Text("靠右").tag(2)
                    }.pickerStyle(.segmented)
                    typographyStepRow(
                        title: "标题字距",
                        value: preferenceBinding(\.titleWordSpacing),
                        range: -2...6,
                        step: 0.5
                    )

                    typographyStepRow(
                        title: "标题行距",
                        value: preferenceBinding(\.titleLineSpacing),
                        range: 0...24,
                        step: 1
                    )

                    typographyStepRow(
                        title: "标题段距",
                        value: preferenceBinding(\.titleParagraphSpacing),
                        range: 0...28,
                        step: 1
                    )

                    typographyStepRow(
                        title: "标题字重",
                        value: preferenceBinding(\.titleFontWeight),
                        range: 0...6,
                        step: 1
                    )

                    typographyStepRow(
                        title: "标题大小（相对正文）",
                        value: preferenceBinding(\.titleFontSizeOffset),
                        range: ReaderTypographyLimits.titleFontSizeOffset,
                        step: 1
                    )
                }

                panelSection("页眉页脚") {
                    ReaderHeaderTypographyControls(
                        fontSize: preferenceBinding(\.headerFontSize),
                        fontWeight: preferenceBinding(\.headerFontWeight)
                    )
                    Toggle("显示章节标题", isOn: preferenceBinding(\.showChapterTitle))
                        .toggleStyle(.switch)
                        .tint(.orange)
                        // 稳定标识：UI 验收按标识定位这六个开关，不依赖中文文案。
                        .accessibilityIdentifier("reader.pageInfo.showChapterTitle")
                    Toggle("显示章节页进度", isOn: preferenceBinding(\.showChapterProgress))
                        .toggleStyle(.switch)
                        .tint(.orange)
                        // 稳定标识：UI 验收按标识定位这六个开关，不依赖中文文案。
                        .accessibilityIdentifier("reader.pageInfo.showChapterProgress")
                    Toggle("显示全书百分比进度", isOn: preferenceBinding(\.showBookProgress))
                        .toggleStyle(.switch)
                        .tint(.orange)
                        // 稳定标识：UI 验收按标识定位这六个开关，不依赖中文文案。
                        .accessibilityIdentifier("reader.pageInfo.showBookProgress")
                    Toggle("显示时间", isOn: preferenceBinding(\.showTime))
                        .toggleStyle(.switch)
                        .tint(.orange)
                        // 稳定标识：UI 验收按标识定位这六个开关，不依赖中文文案。
                        .accessibilityIdentifier("reader.pageInfo.showTime")
                    Toggle("显示电池", isOn: preferenceBinding(\.showBatteryView))
                        .toggleStyle(.switch)
                        .tint(.orange)
                        // 稳定标识：UI 验收按标识定位这六个开关，不依赖中文文案。
                        .accessibilityIdentifier("reader.pageInfo.showBatteryView")
                    Toggle("显示电池电量", isOn: preferenceBinding(\.showBatteryLabel))
                        .toggleStyle(.switch)
                        .tint(.orange)
                        // 稳定标识：UI 验收按标识定位这六个开关，不依赖中文文案。
                        .accessibilityIdentifier("reader.pageInfo.showBatteryLabel")
                    if windowMetrics.isTabletLike {
                        Toggle("iPad横屏显示2列", isOn: preferenceBinding(\.iPadDoubleCol))
                            .toggleStyle(.switch)
                            .tint(.orange)
                    }
                }

                panelSection("状态栏") {
                    ReaderStatusBarSettings()
                }

                Text("上滑查看行距、边距等更多设置。")
                    .appChromeFont(size: 12)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 2)
            }
            .padding(.bottom, AppSpacing.xSmall)
        }
        .frame(maxHeight: 540)
    }

    private var themePanelContent: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: AppSpacing.standard) {
                appearanceManagementButton
                panelSection("主题") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: AppSpacing.standard) {
                            ForEach(appearance.themeOptions) { theme in
                                themePreviewButton(for: theme)
                            }
                        }
                        .padding(.vertical, AppSpacing.xSmall)
                    }
                }

                Text("主题会同步更新阅读背景、正文颜色和深色模式。")
                    .appChromeFont(size: 12)
                    .foregroundStyle(ReadingChromeStyle.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, AppSpacing.xSmall)
        }
        .frame(maxHeight: 180)
    }

    private var readerThemeToolbarPanel: some View {
        VStack(spacing: 0) {
            appearanceManagementButton
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 17) {
                    ForEach(appearance.themeOptions) { theme in
                        themeToolbarButton(for: theme)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, AppSpacing.standard)
            }

            ReaderSettingsDivider()

            HStack(spacing: 0) {
                toolbarTextButton("白天", isSelected: !readerTheme.isDark) {
                    if readerTheme.isDark {
                        toggleReaderNightTheme()
                    }
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("夜间", isSelected: readerTheme.isDark) {
                    if !readerTheme.isDark {
                        toggleReaderNightTheme()
                    }
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("排版", isSelected: false) {
                    openPanel(.typography)
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("更多", isSelected: false) {
                    openPanel(.tools)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }

    private var readerToolsToolbarPanel: some View {
        // Outer overlay owns the only scroller; this content lays out flat.
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { saveToBookshelf() } label: {
                    Label(viewModel.isPersistedBookshelfEntry ? "已加入书架" : (viewModel.isAddingToBookshelf ? "正在加入…" : "加入书架"),
                          systemImage: viewModel.isPersistedBookshelfEntry ? "checkmark" : "plus")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .disabled(viewModel.isPersistedBookshelfEntry || viewModel.isAddingToBookshelf || viewModel.isSwitchingSource)
                .accessibilityIdentifier("reader.addToBookshelf")
                Button {
                    openPanel(.catalog)
                    catalogSegmentSelection = 1
                } label: {
                    Label("书签", systemImage: "bookmark")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .accessibilityIdentifier("reader.bookmarks.open")
            }
            ReaderSettingsDivider()
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 4), spacing: 0) {
                toolbarActionButton(title: String(localized: "自动阅读"), systemImage: "play.circle", action: startAutoRead)
                    .accessibilityIdentifier("reader.autoRead.start")
                    .disabled(!canStartAutoRead)
                toolbarActionButton(title: "刷新", systemImage: "arrow.clockwise") {
                    closeActivePanel()
                    Task { _ = await viewModel.reload() }
                }
                toolbarActionButton(title: "全文搜索", systemImage: "text.magnifyingglass") {
                    closeActivePanel()
                    showsBookSearch = true
                }
                toolbarActionButton(title: "过滤", systemImage: "line.3.horizontal.decrease") {
                    closeActivePanel()
                    contentFilterRevisionAtOpen = ReaderContentFilterSnapshot.shared.currentRevision
                    showsContentFilter = true
                }
                toolbarActionButton(title: "繁简", systemImage: "character.book.closed") {
                    showsBookFanjianDialog = true
                }
                toolbarActionButton(title: "TXT", systemImage: "doc.text") {
                    exportBook(format: .txt)
                }
                toolbarActionButton(title: "EPUB", systemImage: "book") {
                    exportBook(format: .epub)
                }
                toolbarActionButton(title: "诊断", systemImage: "doc.on.clipboard") {
                    copyDiagnosticsToPasteboard()
                }
            }
            .padding(.top, AppSpacing.small)
            .confirmationDialog("繁简转换（仅当前书）", isPresented: $showsBookFanjianDialog, titleVisibility: .visible) {
                ForEach(ChineseConversionMode.allCases) { mode in
                    Button(mode.title) {
                        Task { await viewModel.setBookFanjianMode(mode == .followGlobal ? nil : mode.rawValue) }
                    }
                }
                Button("取消", role: .cancel) {}
            }

            ReaderSettingsDivider()

            HStack(spacing: 0) {
                toolbarTextButton("常亮", isSelected: keepScreenOn) {
                    keepScreenOn.toggle()
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("自动深色", isSelected: autoDarkMode) {
                    autoDarkMode.toggle()
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("隐藏小横条", isSelected: autoHideHomeIndicator) {
                    autoHideHomeIndicator.toggle()
                }
                if viewModel.catalogNotice != nil {
                    ReaderSettingsVerticalDivider()
                    toolbarTextButton("重试目录", isSelected: false) {
                        Task { _ = await viewModel.reloadCatalog() }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }

    private var readerInteractionToolbarPanel: some View {
        VStack(spacing: 0) {
            Button("手势操作") {
                showsSwipeGestureEditor = true
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, AppSpacing.large)
            .accessibilityIdentifier("reader.swipeGestures.settings")
            Button {
                showsTapZoneEditor = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.grid.3x3")
                        .appChromeFont(size: 16, weight: .medium)
                        .foregroundStyle(ReaderSettingsStyle.accent)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("点击区域设置")
                            .appChromeFont(size: 15, weight: .medium)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.9))
                        Text("自定义点按翻页与呼出菜单区域")
                            .appChromeFont(size: 12)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .appChromeFont(size: 12, weight: .semibold)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
                }
                .padding(.horizontal, AppSpacing.large)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.tapZones.settings")

            ReaderSettingsDivider()

            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $longPressSelectText) {
                    Label("长按选择文字", systemImage: "selection.pin.in.out")
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.9))
                }
                .toggleStyle(.switch)
                .tint(ReaderSettingsStyle.accent)
                .accessibilityIdentifier("reader.interaction.longPressSelectText")
                Text("关闭后长按正文不会弹出选字菜单，点按翻页与滑动保持正常。")
                    .appChromeFont(size: 11)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.5))
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 10)

            ReaderSettingsDivider()

            Button {
                openTutorialPanel()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "questionmark.circle")
                        .appChromeFont(size: 16, weight: .medium)
                        .foregroundStyle(ReaderSettingsStyle.accent)
                        .frame(width: 24)
                    Text("阅读手势说明")
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.9))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .appChromeFont(size: 12, weight: .semibold)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
                }
                .padding(.horizontal, AppSpacing.large)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("reader.interaction.tutorial")
        }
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
        VStack(spacing: 0) {
            // 1. Play / Pause & Speed Control
            HStack(spacing: 18) {
                Button {
                    if isReadAloudPlayingCurrentBook {
                        readAloudSession.pause()
                    } else {
                        chooseListeningMode { startReadAloudDefault() }
                    }
                } label: {
                    VStack(spacing: 6) {
                        Image(readAloudSession.isPlaying ? "target_yudu_hl" : "target_yudu")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 38, height: 38)
                        Text(isReadAloudPlayingCurrentBook ? "暂停听书" : readAloudResumeTitle)
                            .appChromeFont(size: 13, weight: .medium)
                    }
                    // 跨书播放时不高亮：橙色只属于“正在播本书”（P2）。
                    .foregroundStyle(isReadAloudPlayingCurrentBook ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.68))
                    .frame(width: 86, height: 76)
                }
                .buttonStyle(ReaderToolbarButtonStyle())

                VStack(spacing: 10) {
                    HStack(spacing: 14) {
                        Image("target_voice_slow")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 28, height: 28)
                            .opacity(0.55)

                        // 与播放器同一套 7 档（ListeningSpeed）：滑杆按档位停靠，不再是 0.5–2.0 连续值。
                        ReaderSettingsValueSlider(
                            value: ListeningSpeed.sliderFraction(for: Double(readAloudSession.playbackRate)),
                            onChange: { val in
                                let newRate = Float(ListeningSpeed.rate(forSliderFraction: val))
                                if readAloudSession.playbackRate != newRate {
                                    readAloudSession.playbackRate = newRate
                                }
                            },
                            accessibilityLabelText: "语速",
                            accessibilityValueText: "语速 \(ListeningSpeed.title(Double(readAloudSession.playbackRate)))"
                        )
                        .frame(height: 38)

                        Image("target_voice_fast")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 28, height: 28)
                            .opacity(0.55)
                    }

                    Text("语速 \(ListeningSpeed.title(Double(readAloudSession.playbackRate)))")
                        .appChromeFont(size: 12, weight: .regular)
                        .foregroundStyle(ReadingChromeStyle.onChrome(0.45))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.top, 14)
            .padding(.bottom, 10)

            ReaderSettingsDivider()

            HStack {
                toolbarTextButton("朗读模式与配音", isSelected: false) {
                    chooseListeningMode(alwaysShowSetup: true) { startReadAloudDefault() }
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("语音服务设置", isSelected: false) { isShowingTTSConfigSheet = true }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, AppSpacing.small)
            ReaderSettingsDivider()

            // speech-resume：有历史时主入口为“继续听”，此处保留显式“从当前位置听”。
            if readAloudResumeProgress != nil,
               readAloudSession.readAloudBookID != viewModel.bookID || readAloudSession.segments.isEmpty {
                HStack(spacing: 0) {
                    toolbarTextButton(readAloudResumeSubtitle, isSelected: false) {
                        // 标签只是展示缓存；明确点了“继续听”就按数据库最新记录续听，不再弹选择。
                        resumeReadAloudFromLatestRecord()
                    }
                    ReaderSettingsVerticalDivider()
                    toolbarTextButton("从当前位置听", isSelected: false) {
                        startReadAloudFromCurrentLocation()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, AppSpacing.small)
                ReaderSettingsDivider()
            }

            if readAloudResumeProgress != nil {
                toolbarTextButton("跳到听书进度", isSelected: false) {
                    jumpToSavedListeningPosition()
                }
                .accessibilityIdentifier("reader.speech.openSavedPosition")
                .padding(.vertical, AppSpacing.small)
                ReaderSettingsDivider()
            }

            // 4. Navigation & Action Buttons
            HStack(spacing: 0) {
                toolbarTextButton("上一章", isSelected: false) {
                    Task {
                        await switchChapter(previous: true, jumpToLastInTarget: false)
                        if readAloudSession.isPlaying {
                            startReadAloudFromCurrentLocation()
                        }
                    }
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("全屏播放器", isSelected: false) {
                    readAloudSession.isFullPlayerPresented = true
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("下一章", isSelected: false) {
                    Task {
                        await switchChapter(previous: false, jumpToLastInTarget: false)
                        if readAloudSession.isPlaying {
                            startReadAloudFromCurrentLocation()
                        }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }

    private var readerCacheToolbarPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                cacheToolbarButton(title: String(localized: "后 50 章"), identifier: "reader.cache.50") {
                    cacheUpcomingChapters(limit: 50)
                }
                ReaderSettingsVerticalDivider()
                cacheToolbarButton(title: String(localized: "后 100 章"), identifier: "reader.cache.100") {
                    cacheUpcomingChapters(limit: 100)
                }
                ReaderSettingsVerticalDivider()
                cacheToolbarButton(title: String(localized: "剩余全部"), identifier: "reader.cache.remaining") {
                    confirmsRemainingCache = true
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, AppSpacing.compact)

            ReaderSettingsDivider()

            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                if chapterCacheTask != nil {
                    if let progress = chapterCacheProgress {
                        ProgressView(value: Double(progress.completed), total: Double(max(progress.total, 1)))
                            .accessibilityIdentifier("reader.cache.progress")
                        Text("已处理 \(progress.completed) / \(progress.total) 章 · 已有 \(progress.alreadyCached) · 新增 \(progress.saved) · 失败 \(progress.failed)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView("正在读取目录…")
                    }
                    Button("停止缓存") { chapterCacheTask?.cancel() }
                } else if let error = chapterCachePreparationError {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                } else if let report = chapterCacheReport {
                    Text(report.message).font(.caption).foregroundStyle(.secondary)
                    HStack {
                        if !report.failures.isEmpty {
                            Button("查看失败章节") { showsCacheFailures = true }
                        }
                        if !report.retryRequests.isEmpty {
                            Button(report.wasCancelled ? "继续缓存" : "重试失败章节") {
                                startChapterCacheBatch(report.retryRequests)
                            }
                        }
                    }
                }
            }
            .buttonStyle(.borderless)
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)
            .padding(.vertical, AppSpacing.compact)
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }

    private var readerReviewsToolbarPanel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                toolbarTextButton("刷新段评", isSelected: false) {
                    viewModel.loadChapterReviews()
                }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("段评来源", isSelected: false) { showsReviewSources = true }
                ReaderSettingsVerticalDivider()
                toolbarTextButton("更多", isSelected: false) {
                    openPanel(.tools)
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
                        Text(viewModel.chapterReviewsMessage ?? "暂无段评")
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
            let chapter = viewModel.currentChapter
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

    private func themeToolbarButton(for theme: ReaderThemeOption) -> some View {
        let selected = readerTheme.id == theme.id
        return Button {
            selectReaderTheme(theme)
        } label: {
            VStack(spacing: 7) {
                ZStack(alignment: .bottomTrailing) {
                    ReaderThemeTextureView(theme: theme, isThumbnail: true)
                        .frame(width: 52, height: 52)
                        .background(theme.fallbackBackgroundColor)
                        .clipShape(Circle())
                        .overlay(
                            Image("theme_circle")
                                .resizable()
                                .scaledToFit()
                                .opacity(selected ? 1 : 0.30)
                        )

                    if selected, let selectedAssetName = theme.selectedAssetName {
                        Image(selectedAssetName)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 19, height: 19)
                            .offset(x: 1, y: 1)
                    }
                }
                .overlay(alignment: .topTrailing) { ReaderWallpaperBadge(isRequired: theme.requiresProWallpaper) }

                Text(theme.title)
                    .appChromeFont(size: 12, weight: selected ? .medium : .regular)
                    .foregroundStyle(selected ? ReadingChromeStyle.onChrome(0.86) : ReadingChromeStyle.onChrome(0.52))
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .frame(width: 58)
        }
        .buttonStyle(ReaderToolbarButtonStyle())
        .accessibilityIdentifier("reader.wallpaper.option.\(theme.storageIndex)")
    }

    private func toolbarActionButton(title: String, assetName: String, action: @escaping () -> Void) -> some View {
        ReaderToolbarActionButton(title: title, assetName: assetName, action: action)
    }

    private func toolbarActionButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        ReaderToolbarActionButton(title: title, systemImage: systemImage, action: action)
    }

    private func toolbarTextButton(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        ReaderToolbarTextButton(title: title, isSelected: isSelected, action: action)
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
            bookTitle: viewModel.bookTitle,
            chapters: viewModel.chapters,
            currentChapterID: CatalogReadingPosition.chapterID(
                visibleChapterID: visibleChapterID, bookID: viewModel.bookID,
                sourceID: viewModel.currentChapter.sourceID,
                speech: readAloudSession.activeChapterPosition, followsSpeech: speechFollowMode == .following,
                chapters: viewModel.chapters, snapshot: viewModel.catalogSnapshot),
            cachedChapterIDs: cachedChapterIDs,
            bookmarks: bookmarks,
            showsBookmarks: true,
            isLoading: viewModel.isRefreshingCatalog || (viewModel.isLoading && viewModel.chapters.isEmpty),
            errorMessage: nil,
            continuationTitle: nil,
            isReversed: $catalogReversed,
            selectedSegment: $catalogSegmentSelection,
            searchText: $catalogSearchText,
            onClose: {
                cancelCatalogJump()
                closeActivePanel()
            },
            onSelectChapter: { chapter in
                jumpFromCatalogOverlay(chapter)
            },
            onSelectBookmark: { bookmark in
                jumpToBookmark(bookmark, pageRanges: currentBookmarkPageRanges, text: readerDisplayText)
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
            showsRefreshButton: true,
            conversionMode: effectiveFanjianMode,
            annotations: annotationController.annotations,
            showsAnnotations: true,
            onSelectAnnotation: { entry in
                jumpToAnnotation(entry)
            },
            onDeleteAnnotation: { entry in
                Task {
                    await annotationController.delete(
                        id: entry.id,
                        bookID: viewModel.bookID,
                        repository: container.bookAnnotationRepository,
                        onToast: { msg in Task { await showToast(msg) } }
                    )
                }
            },
            onExportAnnotations: exportAnnotations
        )
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let catalogJumpTitle {
                HStack(spacing: AppSpacing.compact) {
                    ProgressView()
                    Text("正在加载《\(catalogJumpTitle)》")
                        .font(.callout)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button("取消", action: cancelCatalogJump)
                        .accessibilityIdentifier("reader.catalog.jump.cancel")
                }
                .padding(.horizontal, AppSpacing.standard)
                .padding(.vertical, AppSpacing.compact)
                .background(InkPaper.pageCanvas)
                .accessibilityIdentifier("reader.catalog.jump.loading")
            }
        }
        .onDisappear(perform: cancelCatalogJump)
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

    private func reloadContentAfterFilterEdit() {
        guard ReaderContentFilterSnapshot.shared.currentRevision != contentFilterRevisionAtOpen else { return }
        Task { _ = await viewModel.applyContentFilterChange() }
    }

    private func jumpToAnnotation(_ entry: BookAnnotationEntry) {
        let currentMatches = BookAnnotationAnchorResolver.belongs(
            entry,
            toChapterID: viewModel.currentChapter.id,
            chapterURL: viewModel.currentChapter.url,
            chapterIndex: viewModel.chapterIndex,
            sourceID: viewModel.currentChapter.sourceID
        )
        if currentMatches {
            let resolved = BookAnnotationAnchorResolver.resolveRange(for: entry, in: speechText)?.location ?? entry.utf16Location
            seekVisibleChapter(to: resolved)
            catalogSearchText = ""
            closeChrome()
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
        pendingAnnotationJump = (chapterID: targetChapter.id, offset: entry.utf16Location)
        annotationJumpRevision += 1
        jumpFromCatalogOverlay(targetChapter)
    }

    private func seekVisibleChapter(to offset: Int) {
        let chapterID = viewModel.currentChapter.id
        pendingAnnotationJump = (chapterID: chapterID, offset: offset)
        annotationJumpRevision += 1
        let revision = annotationJumpRevision
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            if annotationJumpRevision == revision, pendingAnnotationJump?.chapterID == chapterID {
                pendingAnnotationJump = nil
            }
        }
    }

    /// 当前章分页坐标的快照（为空表示还没分页）；书签跳转与回填都靠它换算。
    private var currentBookmarkPageRanges: [ReaderPageRange] {
        guard currentBookmarkPageRangeSnapshot.chapterURL == normalizedChapterURLMatchText(currentVisibleChapterContext.chapterURL) else {
            return []
        }
        return currentBookmarkPageRangeSnapshot.pageRanges
    }

    /// 从目录点了某条书签：已锚定的按内容坐标换算页码，旧书签先按页码兜底并在落定后回填。
    private func jumpToBookmark(_ bookmark: BookmarkEntry, pageRanges: [ReaderPageRange], text: String) {
        guard let chapter = viewModel.catalogSnapshot.firstURLMatch(bookmark.chapterURL, includingEmpty: true) else {
            Task { await showToast("书签章节不存在") }
            return
        }
        pendingJumpToLastPage = false
        let sameChapter = normalizedChapterURLMatchText(currentVisibleChapterContext.chapterURL)
            == normalizedChapterURLMatchText(bookmark.chapterURL)
        if sameChapter, !pageRanges.isEmpty {
            // 已经在目标章：直接用当前分页落页，不需要等换章。
            materializeBookmarkAnchorIfNeeded(bookmark, pageRanges: pageRanges, text: text)
            if let page = jumpPage(for: bookmark, pageRanges: pageRanges, text: text) {
                currentPage = page
            }
            return
        }
        // 换章时阅读器会把页码清成 0，所以等目标章节落定后再落页；用户中途自己翻页/换章则作废。
        let targetPage = max(bookmark.pageIndex, 0)
        let targetChapterKey = normalizedChapterURLMatchText(bookmark.chapterURL)
        bookmarkRestoreTask?.cancel()
        bookmarkRestoreTask = Task { @MainActor in
            defer { bookmarkRestoreTask = nil }
            for _ in 0 ..< 15 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
                guard normalizedChapterURLMatchText(currentVisibleChapterContext.chapterURL) == targetChapterKey else {
                    continue
                }
                let ranges = currentBookmarkPageRanges
                guard !ranges.isEmpty else { continue }
                let displayText = readerDisplayText
                let page = jumpPage(for: bookmark, pageRanges: ranges, text: displayText) ?? targetPage
                materializeBookmarkAnchorIfNeeded(bookmark, pageRanges: ranges, text: displayText)
                guard ranges.indices.contains(page) else { continue }
                // 已经翻到别的页（用户自己翻的）就不动它。
                guard currentPage == 0 else { return }
                currentPage = page
                return
            }
        }
        jumpFromCatalogOverlay(chapter)
    }

    /// 书签在当前分页下的目标页：优先内容坐标，锚点解析失败或未锚定时退回原页码。
    private func jumpPage(for bookmark: BookmarkEntry, pageRanges: [ReaderPageRange], text: String) -> Int? {
        if bookmark.anchor.isResolved,
           let offset = BookmarkAnchorResolver.resolve(bookmark.anchor, in: text) {
            return BookmarkPageResolver.page(containing: offset, in: pageRanges)
        }
        return pageRanges.indices.contains(bookmark.pageIndex) ? bookmark.pageIndex : nil
    }

    /// 旧书签（迁移后 `utf16Offset == -1`）打开时回填：用目标章当前分页把页码换算成页首偏移。
    /// 回填前仍按页码跳，与升级前一致；回填后即对排版免疫。
    private func materializeBookmarkAnchorIfNeeded(
        _ bookmark: BookmarkEntry,
        pageRanges: [ReaderPageRange],
        text: String
    ) {
        guard !bookmark.anchor.isResolved,
              normalizedChapterURLMatchText(currentVisibleChapterContext.chapterURL)
                == normalizedChapterURLMatchText(bookmark.chapterURL),
              pageRanges.indices.contains(bookmark.pageIndex) else { return }
        let anchor = BookmarkAnchorResolver.capture(
            in: text,
            utf16Offset: pageRanges[bookmark.pageIndex].location
        )
        guard anchor.isResolved else { return }
        let bookID = viewModel.bookID
        let pageIndex = bookmark.pageIndex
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
                pageIndex: pageIndex,
                utf16Offset: BookmarkContentAnchor.unresolved
            )
            await loadBookmarks()
            await MainActor.run { syncBookmarkState() }
        }
    }

    private func jumpFromCatalogOverlay(_ chapter: ChapterItem) {
        guard !chapter.isVolume else { return }
        cancelCatalogJump()
        handleUserPageNavigation()
        catalogJumpTitle = chapter.title
        catalogJumpTask = Task {
            await persistCurrentReaderProgress()
            guard !Task.isCancelled else { return }
            pendingJumpToLastPage = false
            let success = await viewModel.jumpToChapter(chapter)
            guard !Task.isCancelled, !didRequestReaderExit else { return }
            catalogJumpTask = nil
            catalogJumpTitle = nil
            catalogSearchText = ""
            if success {
                closeChrome()
            } else {
                catalogSegmentSelection = 0
                await showToast("《\(chapter.title)》暂时无法打开")
            }
        }
    }

    private func cancelCatalogJump() {
        catalogJumpTask?.cancel()
        catalogJumpTask = nil
        catalogJumpTitle = nil
    }

    private var sourceSwitchPanelContent: some View {
        ReaderSourceSwitchPanelContent(
            currentSourceID: viewModel.currentChapter.sourceID,
            bookTitle: viewModel.bookTitle,
            availableSources: viewModel.availableSources,
            unmatchedSources: viewModel.unmatchedAlternativeSources,
            isLoadingSources: viewModel.isLoadingSources,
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
                        closeChrome()
                        await showToast(message)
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
                    container: container,
                    onMessage: { message in Task { await showToast(message) } },
                    onCompleted: {
                        await viewModel.loadAlternativeSources(forceRefresh: true)
                    }
                )
            },
            onOpenOriginWebPage: { sourceID, preferredURL in
                SourceSwitchAuthLauncher.openOriginWebPage(
                    sourceID: sourceID,
                    preferredURL: preferredURL,
                    container: container,
                    onMessage: { message in Task { await showToast(message) } },
                    onDisableSource: {
                        try await viewModel.disableAlternativeSource(sourceID: sourceID)
                    },
                    onCompleted: {
                        await viewModel.loadAlternativeSources(forceRefresh: true)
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
            }
        )
    }

    private func fontPreviewButton(for option: ReaderFontOption) -> some View {
        let isSelected = selectedFontOption.fontName == option.fontName
        return Button {
            selectReaderFont(option)
        } label: {
            VStack(spacing: AppSpacing.small) {
                ZStack {
                    RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                        .fill(ReadingChromeStyle.onChrome(isSelected ? 0.13 : 0.08))

                    if let previewImage = option.previewImage {
                        Image(previewImage)
                            .resizable()
                            .scaledToFit()
                            .padding(AppSpacing.small)
                    } else {
                        Text("Aa")
                            .appChromeFont(size: 27, weight: .semibold)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.84))
                    }
                }
                .frame(width: 86, height: 62)
                .overlay(
                    RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                        .stroke(isSelected ? XiangseStyle.readerAccent : ReadingChromeStyle.onChrome(0.16), lineWidth: isSelected ? 2 : 1)
                )

                Text(option.title)
                    .appChromeFont(size: 12, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? ReadingChromeStyle.onChrome(1) : ReadingChromeStyle.onChrome(0.66))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(width: 88)
        }
        .buttonStyle(.plain)
    }

    private func themePreviewButton(for theme: ReaderThemeOption) -> some View {
        let isSelected = readerTheme.id == theme.id
        return Button {
            selectReaderTheme(theme)
        } label: {
            VStack(spacing: AppSpacing.small) {
                ZStack(alignment: .bottomTrailing) {
                    ReaderThemeTextureView(theme: theme, isThumbnail: true)
                        .frame(width: 54, height: 54)
                        .background(theme.fallbackBackgroundColor)
                        .clipShape(Circle())

                    if isSelected, let selectedAssetName = theme.selectedAssetName {
                        Image(selectedAssetName)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                    }
                }
                .overlay(
                    Image("theme_circle")
                        .resizable()
                        .scaledToFit()
                        .opacity(isSelected ? 1 : 0.32)
                )
                .frame(width: 54, height: 54)
                .overlay(alignment: .topTrailing) { ReaderWallpaperBadge(isRequired: theme.requiresProWallpaper) }
                .shadow(color: Color.black.opacity(0.18), radius: 3, y: 2)

                Text(theme.title)
                    .appChromeFont(size: 12, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? ReadingChromeStyle.onChrome(1) : ReadingChromeStyle.onChrome(0.66))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(width: 58)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("reader.wallpaper.option.\(theme.storageIndex)")
    }

    @ViewBuilder
    private func panelSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.compact) {
            Text(title)
                .appChromeFont(size: 13, weight: .semibold)
                .foregroundStyle(ReadingChromeStyle.secondaryText)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func toolActionTile(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: AppSpacing.small) {
                Image(systemName: systemImage)
                    .appChromeFont(size: 18, weight: .medium)
                    .foregroundStyle(Color.orange)
                Text(title)
                    .appChromeFont(size: 14, weight: .semibold)
                    .foregroundStyle(ReadingChromeStyle.onChrome(1))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(ReadingChromeStyle.onChrome(0.07))
            )
        }
        .buttonStyle(.plain)
    }

    private func panelLinkRow(title: String, subtitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.compact) {
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    Text(title)
                        .appChromeFont(size: 15, weight: .semibold)
                        .foregroundStyle(ReadingChromeStyle.onChrome(1))
                    Text(subtitle)
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .appChromeFont(size: 13, weight: .semibold)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
            }
            .contentShape(Rectangle())
            .padding(.horizontal, 14)
            .padding(.vertical, AppSpacing.compact)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                    .fill(ReadingChromeStyle.hairline)
            )
        }
        .buttonStyle(.plain)
    }

    private func panelValueRow(title: String, value: String, subtitle: String?) -> some View {
        HStack(spacing: AppSpacing.compact) {
            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                Text(title)
                    .appChromeFont(size: 15, weight: .semibold)
                    .foregroundStyle(ReadingChromeStyle.onChrome(1))
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .appChromeFont(size: 12)
                        .foregroundStyle(ReadingChromeStyle.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Text(value)
                .appChromeFont(size: 13, weight: .semibold)
                .foregroundStyle(Color.orange)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, AppSpacing.compact)
        .background(
            RoundedRectangle(cornerRadius: AppRadius.large, style: .continuous)
                .fill(ReadingChromeStyle.hairline)
        )
    }

    private func typographyStepRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        ReaderTypographyStepperRow(title: title, value: value.wrappedValue, range: range, step: step,
            onCommit: { value.wrappedValue = $0 }, onEditingChanged: readerPreferences.setTypographyEditing)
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
                message: "轻触正文中间显示或收起工具栏，轻点左上角返回。滑动正文按「手势操作」执行，只有指定为「退出阅读」的方向才会退出。"
            ),
            ReaderTutorialStep(
                title: "底部入口只做真实动作",
                message: "目录、缓存、设置、换源都在底部直达。右上角的更多里可以刷新正文、全文搜索和复制诊断，手势与点击区域可在设置→交互中调整。"
            ),
            ReaderTutorialStep(
                title: "出错后还能继续读",
                message: "如果章节、目录或换章失败，阅读器会尽量保留当前可读正文，并给出重试正文、重试目录、打开目录、复制诊断等下一步操作。"
            )
        ]
    }

    private var appearanceManagementButton: some View {
        Button("导入与管理字体、背景", systemImage: "square.and.arrow.down") {
            showsAppearanceManager = true
        }
        .appChromeFont(size: 14).foregroundStyle(ReaderSettingsStyle.accent)
        .padding(AppSpacing.compact).frame(maxWidth: .infinity)
        .accessibilityIdentifier("reader.appearance.manage")
    }

    private func selectReaderFont(_ option: ReaderFontOption) {
        guard option.isAvailable else {
            Task { await showToast("当前设备未安装这个字体，请通过导入与管理添加字体文件。") }
            return
        }
        fontName = option.fontName
    }

    private var readerTheme: ReaderThemeOption {
        appearance.readingTheme(for: readerPreferences, systemScheme: effectiveReaderColorScheme)
    }

    private func selectReaderTheme(_ theme: ReaderThemeOption) {
        performWallpaperAction {
            try await appearance.selectReadingTheme(theme, for: readerPreferences, systemScheme: readerSystemColorScheme)
            readerPreferences.clearSessionAppearanceOverride()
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
        if readerPreferences.toggleSessionAppearanceIfFollowingSystem(isDark: readerTheme.isDark) { return }
        if readerPreferences.toggleBookAppearance() { return }
        let wasDark = readerTheme.isDark
        if wasDark { readerPreferences.preferredNightThemeIndex = readerTheme.storageIndex }
        guard appearance.theme(for: themeIndex).isDark == wasDark else { return }
        if wasDark {
            // Leaving night mode restores the previously used non-dark theme
            // (day theme when nothing was recorded), never a fixed default.
            let fallback = readerThemeOption(id: ReaderChromeAppearanceKind.active.defaultDayThemeID).storageIndex
            let restored = appearance.theme(for: readerPreferences.previousThemeIndex)
            themeIndex = !restored.isDark && appearance.canRestoreTheme(restored) ? restored.storageIndex : fallback
        } else {
            readerPreferences.previousThemeIndex = themeIndex
            themeIndex = appearance.preferredNightPaper(for: readerPreferences)?.storageIndex ?? readerThemeOption(
                id: ReaderChromeAppearanceKind.active.defaultNightThemeID
            ).storageIndex
        }
    }

    private var readerQuickThemeChoices: [ReaderQuickThemeChoice] {
        if ReaderChromeAppearanceKind.active.offersPaperBackgrounds {
            return [
                ReaderQuickThemeChoice(title: "宣纸", theme: readerThemeOption(id: ReaderThemeOption.dengxiaPaperID)),
                ReaderQuickThemeChoice(title: "竹纸", theme: readerThemeOption(id: "theme_dengxia_bamboo")),
                ReaderQuickThemeChoice(title: "青瓷", theme: readerThemeOption(id: "theme_dengxia_celadon")),
                ReaderQuickThemeChoice(title: "灯下", theme: readerThemeOption(id: ReaderThemeOption.dengxiaNightID)),
                ReaderQuickThemeChoice(title: "更多", theme: readerThemeOption(id: "theme_dengxia_letter"), opensThemePanel: true)
            ]
        }
        return [
            // 香色快捷主题：推荐 / 默认 / 护眼 / 舒适 / 更多；夜间走右侧悬浮钮，烟灰等在「更多」里。
            ReaderQuickThemeChoice(title: "推荐", theme: readerThemeOption(id: "theme_yangpizhi")),
            ReaderQuickThemeChoice(title: "默认", theme: readerThemeOption(id: "theme_bg1")),
            ReaderQuickThemeChoice(title: "护眼", theme: readerThemeOption(id: "theme_huyanlv")),
            ReaderQuickThemeChoice(title: "舒适", theme: readerThemeOption(id: "theme_shushi")),
            ReaderQuickThemeChoice(title: "更多", theme: readerThemeOption(id: "theme_bg8"), opensThemePanel: true)
        ]
    }

    private func readerThemeOption(id: String) -> ReaderThemeOption {
        ReaderThemeOption.presets.first(where: { $0.id == id }) ?? ReaderThemeOption.presets[0]
    }

    private var readerChromeTitle: String {
        let trimmedBookTitle = viewModel.bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBookTitle.isEmpty {
            return trimmedBookTitle
        }
        return visibleChapterTitle
    }

    private var selectedFontOption: ReaderFontOption {
        appearance.fontOptions.first(where: { $0.fontName == readerFontName }) ?? ReaderFontOption.presets[0]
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
        guard CloudTTSConsentStore.shared.isGranted(for: ttsProfileStore.activeProfile) else {
            afterCloudConsent = { startReadAloudFromSelection(selection, text: text) }
            pendingCloudConsent = ttsProfileStore.activeProfile
            return
        }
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
        guard CloudTTSConsentStore.shared.isGranted(for: ttsProfileStore.activeProfile) else {
            afterCloudConsent = { startReadAloudFromCurrentLocation() }
            pendingCloudConsent = ttsProfileStore.activeProfile
            return
        }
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
                switch positionPreference {
                case .currentReading:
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
                case .lastListened:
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
        guard CloudTTSConsentStore.shared.isGranted(for: ttsProfileStore.activeProfile) else {
            afterCloudConsent = { startReadAloudResume(with: resume) }
            pendingCloudConsent = ttsProfileStore.activeProfile
            return
        }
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

    /// 划线导出 PR3：复用整本导出已有的 `.fileExporter`（readerExportDocument / isReaderExporterPresented），
    /// 不需要新的状态或新的 modifier——导出目标只是把当前已加载的划线/笔记渲成 Markdown。
    private func exportAnnotations() {
        let entries = annotationController.annotations
        guard !entries.isEmpty else {
            annotationController.notify("暂无划线或笔记")
            return
        }
        let markdown = BookAnnotationExportFormatter.markdown(
            bookTitle: viewModel.bookTitle, author: viewModel.bookAuthor, entries: entries
        )
        guard let data = markdown.data(using: .utf8) else { return }
        readerExportDocument = ReaderExportDocument(
            data: data,
            suggestedFilename: BookAnnotationExportFormatter.suggestedFilename(bookTitle: viewModel.bookTitle),
            contentType: UTType(filenameExtension: "md") ?? .plainText
        )
        isReaderExporterPresented = true
    }

    private func dismissRecap() {
        recapTask?.cancel()
        recapTask = nil
        recapState = nil
    }

    private func requestRecap() {
        guard OnDeviceReadingAIService.isAvailable else { return }
        recapTask?.cancel()
        recapState = .loading
        let currentIndex = visibleChapterIndex
        let chapters = viewModel.chapters
        let range = ReadingAIContextBuilder.recapChapterIndexRange(currentChapterIndex: currentIndex, lookbackChapters: 2)
        let bookTitle = viewModel.bookTitle
        let chapterID = visibleChapterID
        let currentExcerpt: String
        if currentPageLocationChapterID == chapterID, viewModel.currentChapter.id == chapterID,
           let content = viewModel.content {
            currentExcerpt = ReadingAIContextBuilder.boundedChapterExcerpt(
                displayedContent(from: content), readThroughUTF16Offset: currentPageLocation.textOffset
            )
        } else {
            currentExcerpt = ""
        }
        let bookURL = viewModel.catalogCacheBookURL
        let cacheRepository = container.cacheRepository
        recapTask = Task {
            var excerpts: [(title: String, text: String)] = []
            for index in range {
                guard chapters.indices.contains(index) else { continue }
                let chapter = chapters[index]
                guard !chapter.isVolume else { continue }
                let excerpt: String
                if index == currentIndex {
                    excerpt = chapter.id == chapterID ? currentExcerpt : ""
                } else {
                    let cached = try? await cacheRepository.fetch(
                        sourceID: chapter.sourceID, chapterURL: chapter.url, bookURL: chapter.contentCacheBookURL(fallback: bookURL)
                    )
                    excerpt = ReadingAIContextBuilder.boundedChapterExcerpt(cached?.cleanContent ?? "")
                }
                guard !Task.isCancelled else { return }
                if !excerpt.isEmpty { excerpts.append((title: chapter.title, text: excerpt)) }
            }
            guard !excerpts.isEmpty else {
                recapState = .failed(String(localized: "附近的章节还没有缓存正文，暂时无法生成前情回顾。"))
                return
            }
            do {
                let recap = try await OnDeviceReadingAIService.recap(bookTitle: bookTitle, chapterExcerpts: excerpts)
                guard !Task.isCancelled else { return }
                recapState = .result(recap)
            } catch {
                guard !Task.isCancelled else { return }
                recapState = .failed(error.localizedDescription)
            }
        }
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

    private var progressDisplayText: String {
        // 与 UIKit 阅读页脚共用同一套合成规则：两个开关都关闭时返回空串，
        // 不做任何兜底回退（旧版在这里强制回落成章节页数，是重复显示的根因之一）。
        ReaderPageInfoText.progress(
            chapterPageText: chapterPageProgressText,
            bookProgressText: bookProgressText,
            visibility: pageInfoVisibility
        )
    }

    private var chapterPageProgressText: String {
        "\(max(currentPage + 1, 1))/\(max(totalPages, 1))"
    }

    private var bookProgressText: String {
        // 与阅读内核共用同一条公式，两层的百分比才不会对不上。
        ReaderPageInfoText.bookProgress(
            chapterIndex: visibleChapterIndex,
            pageIndex: currentPage,
            totalPages: totalPages,
            chapterCount: viewModel.chapters.count
        )
    }

    private var batteryText: String {
        "\(Int(max(0, min(1, batteryLevel)) * 100))%"
    }

    private func handleVisiblePageSelection(_ selection: ReaderVisiblePageSelection) {
        maybeAcceleratePrefetch(for: selection.pageIndex)
        if currentPage != selection.pageIndex {
            currentPage = selection.pageIndex
        }
        if totalPages != selection.totalPages {
            totalPages = selection.totalPages
        }
        currentVisiblePageText = selection.location.pageText
        currentPageLocation = selection.location
        currentPageLocationChapterID = selection.chapterID
        visibleChapterContext = ReaderVisibleChapterContext(selection: selection)
        let selectionKey = "\(selection.id.id)|\(selection.totalPages)|\(selection.location.textOffset)"
        let isDuplicateSelection = selectionKey == lastVisiblePageSelectionKey
        lastVisiblePageSelectionKey = selectionKey
        if !isDuplicateSelection {
            logReaderEvent("pageChanged chapterIndex=\(selection.chapterIndex) page=\(selection.pageIndex + 1)/\(max(selection.totalPages, 1)) title=\(selection.chapterTitle)")
        }
        viewModel.scheduleProgressSave(
            chapterID: selection.chapterID,
            chapterURL: selection.chapterURL,
            chapterTitle: selection.chapterTitle,
            chapterIndex: selection.chapterIndex,
            sourceID: selection.sourceID,
            update: currentProgressUpdate(location: selection.location)
        )
        if !isDuplicateSelection {
            recenterPageWindowIfNeeded(around: selection.chapterIndex, keep: selection.id)
        }
    }

    private func maybeAcceleratePrefetch(for pageIndex: Int) {
        if totalPages > 1, pageIndex >= max(totalPages - 2, 0) {
            viewModel.ensureNextChapterVisible(after: visibleChapterIndex)
        }
        if totalPages > 1, pageIndex >= max(totalPages - 3, 0) {
            viewModel.acceleratePrefetchForFastReading()
        }
        let now = Date()
        defer {
            lastPageTurnAcceleration = (page: pageIndex, at: now)
        }
        guard let previous = lastPageTurnAcceleration else { return }
        guard previous.page != pageIndex else { return }
        guard now.timeIntervalSince(previous.at) < 2 else { return }
        viewModel.acceleratePrefetchForFastReading()
    }

    private func resetReaderPageStateForChapter() {
        if currentPage != 0 {
            currentPage = 0
        }
        if totalPages != 1 {
            totalPages = 1
        }
        currentPageLocationChapterID = nil
    }

    private func scheduleProgressCommit(pageIndex: Int, totalPages: Int) {
        progressCommitTask?.cancel()
        progressCommitTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            let context = currentVisibleChapterContext
            viewModel.scheduleProgressSave(
                chapterID: context.chapterID,
                chapterURL: context.chapterURL,
                chapterTitle: context.chapterTitle,
                chapterIndex: context.chapterIndex,
                sourceID: context.sourceID,
                update: currentProgressUpdate(pageIndex: pageIndex, totalPages: totalPages)
            )
        }
    }

    private func persistCurrentReaderProgress() async {
        flushVisibleProgressInBackground(reason: "persistCurrent")
    }

    private func currentProgressUpdate(
        pageIndex: Int? = nil,
        totalPages: Int? = nil,
        location: ReaderPageLocation? = nil
    ) -> ReaderProgressUpdate {
        let resolvedLocation = location ?? currentPageLocation
        let resolvedPage = pageIndex ?? currentPage
        let resolvedTotal = max(totalPages ?? self.totalPages, 1)
        let screenSize = resolvedLocation.screenSize.isUsable
            ? resolvedLocation.screenSize
            : currentReaderScreenSize()
        return ReaderProgressUpdate(
            pageIndex: resolvedPage,
            totalPages: resolvedTotal,
            paragraphIndex: resolvedLocation.paragraphIndex,
            textOffset: resolvedLocation.textOffset,
            scrollOffset: Double(max(resolvedPage, 0)),
            progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: resolvedPage, totalPages: resolvedTotal),
            fontSize: fontSize,
            lineHeight: fontSize + lineSpacing,
            screenSize: screenSize,
            readingMode: .paged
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

    private func flushVisibleProgressInBackground(reason: String, notifyBookshelf: Bool = false) {
        let context = currentVisibleChapterContext
        logReaderEvent("\(reason) flushVisibleProgress chapterIndex=\(context.chapterIndex) page=\(currentPage + 1)/\(max(totalPages, 1))")
        viewModel.flushProgressSaveInBackground(
            chapterID: context.chapterID,
            chapterURL: context.chapterURL,
            chapterTitle: context.chapterTitle,
            chapterIndex: context.chapterIndex,
            sourceID: context.sourceID,
            update: currentProgressUpdate(),
            notifyBookshelfWhenSaved: notifyBookshelf
        )
    }

    private func recenterPageWindowIfNeeded(around chapterIndex: Int, keep pageID: ReaderPageID) {
        guard chapterIndex != viewModel.pageWindowCenterChapterIndex else { return }
        pageWindowRecenterTask?.cancel()
        logReaderEvent("recenterWindow scheduled center=\(chapterIndex) keep=\(pageID.id)")
        pageWindowRecenterTask = Task { @MainActor in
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
            && viewModel.content != nil
            && blockingIssue == nil
    }

    private var shouldShowTutorialNudge: Bool {
        false
    }

    private var readerGesturesEnabled: Bool {
        let enabled = barsHidden
            && activePanel == nil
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
        guard activePanel == nil else { return nil }
        guard let issue = viewModel.issue, issue.presentation == .banner else { return nil }
        return issue
    }

    @ViewBuilder
    private var batteryIndicator: some View {
        WKJBatteryView(
            level: Double(max(0, min(1, batteryLevel))),
            tintColor: readerSubTextColor.opacity(0.62)
        )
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
                                if activePanel == .catalog {
                                    closeChrome()
                                }
                                return .resumed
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
                let nextURL = nextChapterURLForAccessAction()
                // 对标 Android: AnalyzeRule.evalJS(payAction)
                // 在 JS 引擎中执行 payAction 脚本（可能包含 startBrowserAwait 等调用）
                let jsResult = try container.legadoAccessActionService.evaluatePayActionViaJS(
                    source: source.normalized,
                    chapterURL: viewModel.currentChapter.url,
                    chapterTitle: viewModel.currentChapter.title,
                    nextChapterURL: nextURL
                )
                // fallback：也预构建 HTTP 请求信息用于显示
                let request = try? container.legadoAccessActionService.payActionRequest(
                    source: source.normalized,
                    chapterURL: viewModel.currentChapter.url,
                    chapterTitle: viewModel.currentChapter.title,
                    nextChapterURL: nextURL
                )
                let issuePayURL = viewModel.issue
                    .flatMap { issueURL(from: $0.underlyingMessage, prefix: "payUrl=")?.absoluteString }
                pendingPaymentPayload = ReaderPaymentActionPayload(
                    source: source,
                    chapter: viewModel.currentChapter,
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
            if success, activePanel == .catalog {
                closeChrome()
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

        // 对标 Android SourceVerificationHelp.clearResult()
        if !sourceKey.isEmpty {
            SourceVerificationHelp.shared.clearResult(sourceKey: sourceKey)
        }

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
            completion: { result, action in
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
                    // 通过 SourceVerificationHelp 唤醒可能的等待线程
                    if !sourceKey.isEmpty {
                        if let r = result {
                            SourceVerificationHelp.shared.setResult(sourceKey: sourceKey, result: r)
                        }
                        SourceVerificationHelp.shared.checkResult(sourceKey: sourceKey)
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
        _ = await viewModel.reloadCatalog()
        // 然后重试当前章节（对标 Android delContent 后自动加载）
        // 上下文已在入口校验；此处是同一支付回调内的显式刷新。
        let success = await viewModel.retryLastFailedOperation(requireCurrentGeneration: false)
        if success {
            await showToast("章节已刷新")
            if activePanel == .catalog {
                closeChrome()
            }
        } else {
            await showToast("刷新失败，请手动重试")
        }
    }

    private func toggleChrome() {
        if barsHidden, activePanel == nil, autoReadSession.revealCollapsedControls() { return }
        if !barsHidden || activePanel != nil {
            logReaderEvent("interaction centerTap hideChrome")
            closeChrome()
        } else {
            logReaderEvent("interaction centerTap revealChrome")
            revealChrome()
        }
    }

    private func revealChrome() {
        autoReadSession.pause()
        showTutorialNudge = false
        AppHaptics.light()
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

    private func closeChrome() {
        panelTransitionID += 1
        let transition = panelTransitionID
        withAnimation(readerChromeAnimation) {
            isRenderedPanelVisible = false
            activePanel = nil
            barsHidden = true
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: readerPanelCleanupDelayNanoseconds)
            if transition == panelTransitionID, activePanel == nil {
                renderedPanel = nil
                panelNavigation.clear()
            }
        }
    }

    private func openPanel(_ panel: ReaderPanel, returningToParent: Bool = false) {
        autoReadSession.pause()
        showTutorialNudge = false
        panelTransitionID += 1
        if panel == .catalog {
            viewModel.cancelBackgroundChapterWork()
            catalogSegmentSelection = 0
            catalogSearchText = ""
        } else if panel == .sourceSwitch {
            Task {
                await viewModel.loadAlternativeSources()
            }
        }
        panelContentDirection = panelNavigation.open(panel, asDetail: returningToParent || (panel.isSettingsDetail && activePanel != nil))
        let animation = renderedPanel != nil && isRenderedPanelVisible
            ? AppMotion.overlay(reduceMotion: reduceMotion) : readerChromeAnimation
        ReaderPerformance.event("PanelOpen")
        withAnimation(animation) {
            renderedPanel = panel
            activePanel = panel
            barsHidden = false
            isRenderedPanelVisible = true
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
        ReaderPerformance.event("PanelClose")
        readerPreferences.setTypographyEditing(false)
        panelTransitionID += 1
        let transition = panelTransitionID
        withAnimation(readerChromeAnimation) {
            isRenderedPanelVisible = false
            activePanel = nil
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: readerPanelCleanupDelayNanoseconds)
            if transition == panelTransitionID, activePanel == nil {
                renderedPanel = nil
                panelNavigation.clear()
            }
        }
    }

    private var readerChromeAnimation: Animation {
        AppMotion.panel(reduceMotion: reduceMotion)
    }

    /// Post-animation cleanup delay, kept in step with the chrome animation
    /// above (panel duration, shorter when motion is reduced). Business state
    /// (activePanel/renderedPanel) still drives visibility; this only retires
    /// the hidden panel's content after it slides out.
    private var readerPanelCleanupDelayNanoseconds: UInt64 {
        reduceMotion ? 120_000_000 : 320_000_000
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

    private func scheduleTutorialHintIfNeeded() {
        // 取消正文就绪时自动弹出阅读提示与引导浮层，不主动打扰阅读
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

    private func syncReaderBrightness() {
        #if canImport(UIKit)
        captureOriginalBrightnessIfNeeded()
        guard let activeScreen else { return }
        uiStore.readerBrightness = Double(activeScreen.brightness)
        #endif
    }

    private func applyReaderBrightness(_ value: Double) {
        let clamped = min(max(value, 0.05), 1)
        uiStore.readerBrightness = clamped
        #if canImport(UIKit)
        isAppChangingBrightness = true
        appBrightnessWriteDeadline = Date().addingTimeInterval(2)
        activeScreen?.brightness = CGFloat(clamped)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Date() >= appBrightnessWriteDeadline {
                isAppChangingBrightness = false
            }
        }
        #endif
    }

    private func handleScreenBrightnessDidChange() {
        #if canImport(UIKit)
        guard let activeScreen else { return }
        let current = Double(activeScreen.brightness)
        let isEchoOfAppWrite = Date() <= appBrightnessWriteDeadline
            && abs(current - uiStore.readerBrightness) < 0.005
        if isAppChangingBrightness, isEchoOfAppWrite {
            isAppChangingBrightness = false
            return
        }
        isAppChangingBrightness = false
        uiStore.readerBrightness = current
        originalScreenBrightness = current
        #endif
    }

    private func runReaderLifecycleTask() async {
        captureOriginalBrightnessIfNeeded()
        let brightnessTask = Task { @MainActor in
            await observeScreenBrightnessChanges()
        }
        defer {
            brightnessTask.cancel()
        }
        logReaderEvent("task loadIfNeeded contentReady=\(viewModel.content != nil)")
        if viewModel.content == nil {
            if viewModel.openingTrace == nil {
                viewModel.openingTrace = ReaderOpeningTrace(logger: container.logger)
            }
            await viewModel.load()
        }
        guard !Task.isCancelled, !didRequestReaderExit else { return }
        await updateReaderDisplayText()
        logReaderEvent("task finished contentReady=\(viewModel.content != nil) loading=\(viewModel.isLoading)")
        await brightnessTask.value
    }

    private func observeScreenBrightnessChanges() async {
        #if canImport(UIKit)
        let sequence = NotificationCenter.default.notifications(named: UIScreen.brightnessDidChangeNotification)
        for await _ in sequence {
            handleScreenBrightnessDidChange()
        }
        #endif
    }

    private func captureOriginalBrightnessIfNeeded() {
        #if canImport(UIKit)
        if let activeScreen, originalScreenBrightness == nil {
            originalScreenBrightness = Double(activeScreen.brightness)
        }
        #endif
    }

    private func restoreOriginalBrightness() {
        #if canImport(UIKit)
        guard let originalScreenBrightness, let activeScreen else { return }
        activeScreen.brightness = CGFloat(min(max(originalScreenBrightness, 0.05), 1))
        #endif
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
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let physical = (scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.flatMap(\.windows).first)?.safeAreaInsets ?? .zero
        return UIEdgeInsets(top: max(viewportSafeAreaInsets.top, physical.top),
                            left: max(viewportSafeAreaInsets.leading, physical.left),
                            bottom: max(viewportSafeAreaInsets.bottom, physical.bottom),
                            right: max(viewportSafeAreaInsets.trailing, physical.right))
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
        flushVisibleProgressInBackground(reason: reason)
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

    /// 自由翻看时的底部胶囊（对标番茄小说的“原进度 | 从本页听”）：
    /// 左边回到正在朗读的位置并继续跟随，右边从当前看到的这一页重新开始听。
    private var returnToSpeechButton: some View {
        GeometryReader { proxy in
            // 竖直方向与页脚（时间/电量 ↔ 进度）同一行：页脚中心距屏幕底边
            // = max(挂件底边距, 安全区 + 4) + 页脚高度的一半，与 ReaderViewportLayout 同一公式，
            // 这样不同机型（刘海 / Home 键 / iPad）都落在页脚那一行的正中。
            let safeBottom = proxy.safeAreaInsets.bottom
            let footerBottom = max(widgetInsets.bottom, safeBottom > 0 ? safeBottom + 4 : 0)
            let footerCenterFromBottom = footerBottom + ReaderViewportLayout.footerHeight / 2
            let capsuleHeight: CGFloat = 32
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    Button(action: returnToReadAloudPosition) {
                        Label("原进度", systemImage: "arrow.uturn.backward")
                            .padding(.horizontal, 12)
                            .frame(height: capsuleHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("reader.speech.returnToSpeech")
                    .accessibilityHint("跳到正在朗读的位置并继续跟随")

                    Rectangle()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: 1, height: 14)

                    Button(action: listenFromCurrentPage) {
                        Label("从本页听", systemImage: "headphones")
                            .padding(.horizontal, 12)
                            .frame(height: capsuleHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("reader.speech.listenFromPage")
                    .accessibilityHint("从当前看到的这一页开始听")
                }
                .appChromeFont(size: 13, weight: .medium)
                .labelStyle(CompactSpeechLabelStyle())
                .foregroundStyle(.white)
                // iOS 26：深色调的玻璃（白字在浅色/带图案的页面上也看得清）；低版本是不透明深灰。
                .appGlass(
                    in: Capsule(),
                    tint: Color.black.opacity(0.5),
                    fallback: Color(white: 0.16).opacity(0.94),
                    interactive: true
                )
                .shadow(color: .black.opacity(0.15), radius: 6, y: 1)
                .padding(.bottom, max(footerCenterFromBottom - capsuleHeight / 2, 2))
            }
            .frame(maxWidth: .infinity)
            .ignoresSafeArea()
        }
        .transition(.opacity)
    }

    /// 听书入口。这本书选过模式和服务且服务仍可用时直接开播（与设置页点「开始朗读」的效果相同：
    /// 先启用上次的服务，再开播）；否则或 `alwaysShowSetup` 时弹听书设置页。
    private func chooseListeningMode(alwaysShowSetup: Bool = false, onStart: @escaping () -> Void) {
        autoReadSession.pause()
        let source = viewModel.makeReadAloudChapterSource(textTransform: ReadAloudTextTransform(rawValue: effectiveFanjianMode) ?? .original)
        if !alwaysShowSetup, let profile = SpeechListeningQuickStart.readyProfile(forBook: source.context.bookID) {
            logReaderEvent("readAloud quickStart profile=\(profile.kind.rawValue)")
            ttsProfileStore.selectProfile(profile)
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
        guard viewModel.readableChapterIndex(after: index) == targetIndex else { return false }
        return await switchChapter(previous: false, jumpToLastInTarget: false, from: index, retry: retry)
    }

    @discardableResult
    private func switchChapter(
        previous: Bool, jumpToLastInTarget: Bool, from baseIndex: Int? = nil, retry: Bool = false
    ) async -> Bool {
        guard !isHandlingChapterTurn, !Task.isCancelled else { return false }
        isHandlingChapterTurn = true
        defer { isHandlingChapterTurn = false }

        // PR-D：阅读器内翻章不打断全局听书（调用方如需跟随，见听书面板上一章/下一章）
        logReaderEvent("switchChapter start direction=\(previous ? "previous" : "next")")
        let previousPage = currentPage
        let previousTotalPages = totalPages
        let previousPageLocation = currentPageLocation
        let previousPageLocationChapterID = currentPageLocationChapterID
        let previousVisiblePageText = currentVisiblePageText
        flushVisibleProgressInBackground(reason: "switchChapterBefore")

        let previousPendingJump = pendingJumpToLastPage
        pendingJumpToLastPage = jumpToLastInTarget

        // Step from the *visible* chapter, not the store's base chapter:
        // after continuous page turning the two can differ, and stepping
        // from the base would send the user backwards.
        let succeeded = previous
            ? await viewModel.goToPreviousChapter(from: visibleChapterIndex)
            : await viewModel.goToNextChapter(from: baseIndex ?? visibleChapterIndex, retry: retry)

        guard !Task.isCancelled else { return false }
        if succeeded {
            logReaderEvent("switchChapter success direction=\(previous ? "previous" : "next")")
            showTutorialNudge = false
        } else {
            logReaderEvent("switchChapter failed direction=\(previous ? "previous" : "next")")
            pendingJumpToLastPage = previousPendingJump
            restoreReaderPageState(
                page: previousPage,
                totalPages: previousTotalPages,
                location: previousPageLocation,
                locationChapterID: previousPageLocationChapterID,
                visiblePageText: previousVisiblePageText
            )
        }
        return succeeded
    }

    private func restoreReaderPageState(
        page: Int,
        totalPages: Int,
        location: ReaderPageLocation,
        locationChapterID: String?,
        visiblePageText: String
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
        }
    }

    private func handleReachLeadingEdge() async {
        guard readableChapterIndex(before: visibleChapterIndex) != nil else {
            await showToast("已经是第一章")
            return
        }
        await switchChapter(previous: true, jumpToLastInTarget: true)
    }

    private func handleReachTrailingEdge() async {
        guard readableChapterIndex(after: visibleChapterIndex) != nil else {
            await showToast("已经是最后一章")
            return
        }
        await switchChapter(previous: false, jumpToLastInTarget: false)
    }

    private func handleReachEdge(
        side: ReaderAdjacentChapterSide,
        targetIndex: Int?,
        exhaustedMessage: String,
        preparedMessage: String
    ) async {
        guard !viewModel.isLoading else { return }
        let sourceIndex = visibleChapterIndex
        guard let targetIndex else {
            await showToast(exhaustedMessage)
            return
        }
        let request = ReaderEdgeRecenterRequest(
            side: side,
            sourceChapterIndex: sourceIndex,
            targetChapterIndex: targetIndex
        )
        guard pendingEdgeRecenter != request else {
            logReaderPageEvent("edgeRecenter suppressed side=\(side) target=\(targetIndex)")
            return
        }
        pendingEdgeRecenter = request
        logReaderEvent("interaction reach\(side == .previous ? "Leading" : "Trailing")Edge target=\(targetIndex)")
        await viewModel.recenterPageWindow(around: targetIndex)
        if pendingEdgeRecenter == request {
            pendingEdgeRecenter = nil
        }
        guard visibleChapterIndex == sourceIndex else { return }
        await showToast(preparedMessage)
    }

    private func readableChapterIndex(before index: Int) -> Int? {
        guard !viewModel.chapters.isEmpty else { return nil }
        var cursor = min(max(index - 1, 0), viewModel.chapters.count - 1)
        while cursor >= 0 {
            if !viewModel.chapters[cursor].isVolume {
                return cursor
            }
            cursor -= 1
        }
        return nil
    }

    private func readableChapterIndex(after index: Int) -> Int? {
        guard !viewModel.chapters.isEmpty else { return nil }
        var cursor = max(index + 1, 0)
        while cursor < viewModel.chapters.count {
            if !viewModel.chapters[cursor].isVolume {
                return cursor
            }
            cursor += 1
        }
        return nil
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
                requests: requests, cachedIDs: { await useCase.cachedChapterIDs(for: $0) },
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
        Task {
            await showToast("已复制诊断信息")
        }
    }

    private func showToast(_ message: String) async {
        withAnimation(AppMotion.standard) {
            uiStore.cacheToast = message
        }
        // 1:1 香色闺阁 LCCommonTool showHudText:delay:view: 默认 delay 为 2.0s (0x1000108bc)
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        withAnimation(AppMotion.standard) {
            if uiStore.cacheToast == message {
                uiStore.cacheToast = nil
            }
        }
    }

    private var currentBookmarkPageRange: ReaderPageRange? {
        let ranges = currentBookmarkPageRanges
        guard ranges.indices.contains(currentPage), ranges[currentPage].length > 0 else { return nil }
        return ranges[currentPage]
    }

    private var currentPageBookmark: BookmarkEntry? {
        ReaderBookmarkController.entry(
            in: bookmarks, chapterURL: currentVisibleChapterContext.chapterURL,
            pageIndex: currentPage, pageRange: currentBookmarkPageRange,
            currentChapterURL: viewModel.currentChapter.url
        )
    }

    private var isCurrentPageBookmarked: Bool { currentPageBookmark != nil }

    private var bookmarkToggleAccessibilityLabel: String {
        isCurrentPageBookmarked ? "取消书签" : "添加书签"
    }

    private func toggleBookmark() {
        guard !bookmarkWriteInProgress else { return }
        let context = currentVisibleChapterContext
        guard bookmarksLoaded, let range = currentBookmarkPageRange,
              normalizedChapterURLMatchText(context.chapterURL) == normalizedChapterURLMatchText(viewModel.currentChapter.url),
              readerDisplayKey == readerTextUpdateKey, range.location < readerDisplayText.utf16.count else {
            syncBookmarkState()
            Task { await showToast("书签或分页加载中，请稍后重试") }
            return
        }
        // 在点击时固定目标，避免写库前翻页导致页码、正文和偏移来自不同页面。
        let existing = currentPageBookmark
        let entry = existing ?? ReaderBookmarkController.makeEntry(
            bookID: viewModel.bookID, bookTitle: viewModel.bookTitle,
            chapterURL: context.chapterURL, chapterTitle: context.chapterTitle,
            pageIndex: currentPage,
            anchor: BookmarkAnchorResolver.capture(in: readerDisplayText, utf16Offset: range.location)
        )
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
        Task {
            await viewModel.loadAlternativeSources()
        }
    }

    private func openReviewsPanel() {
        openPanel(.reviews)
        viewModel.loadChapterReviews()
    }
}





struct ReaderPagingPanel: View {
    let progress: Double
    let totalPages: Int
    let currentPage: Int
    let turnPageType: Int
    let pageTurnAnimationEnabled: Bool
    var onBack: (() -> Void)? = nil
    let onTurnPageTypeChange: (Int) -> Void
    let onPageTurnAnimationChange: (Bool) -> Void
    let onProgressChange: (Double) -> Void
    let onPreviousChapter: () -> Void
    let onNextChapter: () -> Void
    let onShowTutorial: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let onBack {
                ReaderDrawerHeader(title: "翻页方式", onBack: onBack)
            }

            HStack(spacing: AppSpacing.compact) {
                pagingStepButton("上一章", action: onPreviousChapter)

                ReaderSettingsValueSlider(
                    value: progress,
                    onChange: onProgressChange,
                    accessibilityLabelText: "阅读进度",
                    accessibilityValueText: pageText
                )
                    .frame(height: 42)

                pagingStepButton("下一章", action: onNextChapter)
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.top, 14)
            .padding(.bottom, AppSpacing.compact)

            ReaderSettingsDivider()

            HStack(spacing: 0) {
                pagingModeButton(
                    title: "平移",
                    subtitle: turnPageType == 0 ? "当前" : "左右",
                    isSelected: turnPageType == 0
                ) {
                    onTurnPageTypeChange(0)
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "仿真",
                    subtitle: turnPageType == 1 ? "当前" : "3D",
                    isSelected: turnPageType == 1
                ) {
                    onTurnPageTypeChange(1)
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "纸页",
                    subtitle: turnPageType == MTSKReadPageContainer.paperTurnPageType ? "当前" : "覆盖",
                    isSelected: turnPageType == MTSKReadPageContainer.paperTurnPageType
                ) {
                    onTurnPageTypeChange(MTSKReadPageContainer.paperTurnPageType)
                }
                .accessibilityIdentifier("reader.turnPage.paper")
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "微光",
                    subtitle: turnPageType == MTSKReadPageContainer.lightWipeTurnPageType ? "当前" : "渐隐",
                    isSelected: turnPageType == MTSKReadPageContainer.lightWipeTurnPageType
                ) {
                    onTurnPageTypeChange(MTSKReadPageContainer.lightWipeTurnPageType)
                }
                .accessibilityIdentifier("reader.turnPage.lightWipe")
            }
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, AppSpacing.compact)

            ReaderSettingsDivider()

            HStack(spacing: 0) {
                pagingModeButton(
                    title: "上下",
                    subtitle: turnPageType == 2 ? "当前" : "平移",
                    isSelected: turnPageType == 2
                ) {
                    onTurnPageTypeChange(2)
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "滚动",
                    subtitle: turnPageType == 3 ? "当前" : "连续",
                    isSelected: turnPageType == 3
                ) {
                    onTurnPageTypeChange(3)
                }
                ReaderSettingsVerticalDivider()
                pagingModeButton(
                    title: "水波纹",
                    subtitle: turnPageType == MTSKReadPageContainer.waterRippleTurnPageType ? "当前" : "左右",
                    isSelected: turnPageType == MTSKReadPageContainer.waterRippleTurnPageType
                ) {
                    onTurnPageTypeChange(MTSKReadPageContainer.waterRippleTurnPageType)
                }
                .accessibilityIdentifier("reader.turnPage.waterRipple")
            }
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, AppSpacing.compact)

            ReaderSettingsDivider()

            HStack {
                Label("轻点翻页动画", systemImage: "sparkles")
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.82))
                Spacer()
                Toggle(
                    "轻点翻页动画",
                    isOn: Binding(
                        get: { pageTurnAnimationEnabled },
                        set: onPageTurnAnimationChange
                    )
                )
                .labelsHidden()
                .tint(.orange)
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 10)

            Text(pageText)
                .appChromeFont(size: 13, weight: .regular)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.46))
                .monospacedDigit()
                .frame(maxWidth: .infinity)
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(ReadingChromeStyle.wellFill)
                .frame(height: 1)
        }
    }

    private var pageText: String {
        guard totalPages > 0 else { return "正在分页" }
        return "第 \(min(currentPage + 1, totalPages)) / \(totalPages) 页"
    }

    private func pagingStepButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .appChromeFont(size: 16, weight: .regular)
                .foregroundStyle(ReadingChromeStyle.iconTint)
                .frame(width: 62, height: 42)
        }
        .buttonStyle(ReaderToolbarButtonStyle())
    }

    private func pagingModeButton(
        title: String,
        subtitle: String,
        isSelected: Bool,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: AppSpacing.xSmall) {
                Text(title)
                    .appChromeFont(size: 18, weight: isSelected ? .semibold : .regular)
                Text(subtitle)
                    .appChromeFont(size: 11, weight: .regular)
                    .opacity(0.7)
            }
            .foregroundStyle(isSelected ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.58))
            .frame(maxWidth: .infinity, minHeight: 48)
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(ReaderSettingsStyle.accent.opacity(isSelected ? 0.10 : 0))
            }
            .opacity(isEnabled ? 1 : 0.35)
        }
        .buttonStyle(ReaderToolbarButtonStyle())
        .disabled(!isEnabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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








private struct ReaderColumnText {
    let range: ReaderPageRange
}

private enum ReaderColumnSide {
    case left
    case right
}

private struct ReaderPageLayoutMetrics: Equatable, Sendable {
    let pageSize: CGSize
    let horizontalPadding: CGFloat
    let topPadding: CGFloat
    let bottomPadding: CGFloat
    let bottomWidgetReserve: CGFloat
    let widgetTitleLeft: CGFloat
    let widgetTitleTop: CGFloat
    let titleFirstPageReserve: CGFloat
    let titleContinuingPageReserve: CGFloat
    let columnSpacing: CGFloat

    var contentSize: CGSize {
        CGSize(width: contentWidth, height: contentHeight)
    }

    var contentWidth: CGFloat {
        max(pageSize.width - horizontalPadding * 2, 1)
    }

    var contentHeight: CGFloat {
        max(pageSize.height - topPadding - bottomPadding - bottomWidgetReserve, 1)
    }

    var cacheSignature: String {
        [
            Self.signatureComponent(pageSize.width),
            Self.signatureComponent(pageSize.height),
            Self.signatureComponent(horizontalPadding),
            Self.signatureComponent(topPadding),
            Self.signatureComponent(bottomPadding),
            Self.signatureComponent(bottomWidgetReserve),
            Self.signatureComponent(widgetTitleLeft),
            Self.signatureComponent(widgetTitleTop),
            Self.signatureComponent(titleFirstPageReserve),
            Self.signatureComponent(titleContinuingPageReserve),
            Self.signatureComponent(columnSpacing)
        ].joined(separator: ",")
    }

    func textHeight(for pageIndex: Int, showChapterTitle: Bool) -> CGFloat {
        guard showChapterTitle else { return contentHeight }
        let reserve = pageIndex == 0 ? titleFirstPageReserve : titleContinuingPageReserve
        return max(contentHeight - reserve, 1)
    }

    func columnWidth() -> CGFloat {
        max((contentWidth - columnSpacing) / 2, 1)
    }

    private static func signatureComponent(_ value: CGFloat) -> String {
        guard value.isFinite else { return "invalid" }
        return String(Int((value * 10).rounded()))
    }
}

private final class ReaderColumnSplitCache {
    static let shared = ReaderColumnSplitCache()

    private let cache = NSCache<NSString, NSNumber>()

    private init() {
        cache.countLimit = 80
    }

    func value(for key: String) -> Int? {
        cache.object(forKey: key as NSString)?.intValue
    }

    func store(_ value: Int, for key: String) {
        cache.setObject(NSNumber(value: value), forKey: key as NSString)
    }
}

private struct ReaderPageContentBlock: View, Equatable {
    let index: Int
    let currentPage: Int
    let pageRange: ReaderPageRange
    let pageRanges: [ReaderPageRange]
    let text: String
    let attributedText: ReaderAttributedText?
    let textFingerprint: String
    let bookTitle: String
    let chapterTitle: String
    let showChapterTitle: Bool
    let useDoubleColumnLayout: Bool
    let layoutMetrics: ReaderPageLayoutMetrics
    let fontName: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let alignment: NSTextAlignment
    let typography: ReaderTypographySettings
    let textColor: Color
    let readerBackgroundColor: Color
    let onCurrentPageAppear: (Int, String) -> Void

    static func == (lhs: ReaderPageContentBlock, rhs: ReaderPageContentBlock) -> Bool {
        lhs.index == rhs.index
            && lhs.currentPage == rhs.currentPage
            && lhs.pageRange == rhs.pageRange
            && lhs.pageRanges == rhs.pageRanges
            && lhs.textFingerprint == rhs.textFingerprint
            && lhs.attributedText?.fingerprint == rhs.attributedText?.fingerprint
            && lhs.bookTitle == rhs.bookTitle
            && lhs.chapterTitle == rhs.chapterTitle
            && lhs.showChapterTitle == rhs.showChapterTitle
            && lhs.useDoubleColumnLayout == rhs.useDoubleColumnLayout
            && lhs.layoutMetrics == rhs.layoutMetrics
            && lhs.fontName == rhs.fontName
            && Int((lhs.fontSize * 10).rounded()) == Int((rhs.fontSize * 10).rounded())
            && Int((lhs.lineSpacing * 10).rounded()) == Int((rhs.lineSpacing * 10).rounded())
            && lhs.alignment == rhs.alignment
            && lhs.typography == rhs.typography
            && String(describing: lhs.textColor) == String(describing: rhs.textColor)
            && String(describing: lhs.readerBackgroundColor) == String(describing: rhs.readerBackgroundColor)
    }

    var body: some View {
        let displayPageText = pageText(for: pageRange)
        VStack(alignment: .leading, spacing: 0) {
            if showChapterTitle, index == 0 {
                Text(bookTitle)
                    .font(.system(size: max(fontSize - 1, 12), weight: .regular))
                    .tracking(typography.titleWordSpacing)
                    .lineSpacing(typography.titleLineSpacing)
                    .foregroundStyle(textColor.opacity(0.42))
                    .padding(.bottom, max(typography.titleParagraphSpacing, 0))

                Text(chapterTitle)
                    .font(.system(size: max(fontSize + typography.titleFontSizeOffset, 12), weight: titleFontWeight))
                    .tracking(typography.titleWordSpacing)
                    .lineSpacing(typography.titleLineSpacing)
                    .foregroundStyle(textColor.opacity(0.95))
                    .padding(.bottom, max(typography.titleParagraphSpacing, 0))
            } else if showChapterTitle, index > 0 {
                Text(chapterTitle)
                    .font(.system(size: max(fontSize - 8, 10), weight: titleFontWeight))
                    .tracking(typography.titleWordSpacing)
                    .foregroundStyle(textColor.opacity(0.32))
                    .lineLimit(1)
                    .padding(.leading, max(layoutMetrics.widgetTitleLeft - layoutMetrics.horizontalPadding, 0))
                    .padding(.top, max(layoutMetrics.widgetTitleTop - layoutMetrics.topPadding, 0))
                    .padding(.bottom, max(typography.titleLineSpacing / 2, 0))
            }

            if useDoubleColumnLayout {
                let columns = splitColumns(displayPageText, pageRange: pageRange, pageIndex: index)
                HStack(alignment: .top, spacing: layoutMetrics.columnSpacing) {
                    ReaderPageTextCanvas(
                        text: text,
                        attributedText: attributedText,
                        textFingerprint: "\(textFingerprint)-\(index)-left",
                        pageRange: columns.left.range,
                        fontName: fontName,
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        alignment: alignment,
                        typography: typography,
                        textColor: textColor,
                        readerBackgroundColor: readerBackgroundColor,
                        prefetchConfigurations: adjacentColumnRenderConfigurations(side: .left, around: index)
                    )
                    .frame(
                        width: layoutMetrics.columnWidth(),
                        height: layoutMetrics.textHeight(for: index, showChapterTitle: showChapterTitle),
                        alignment: .topLeading
                    )

                    ReaderPageTextCanvas(
                        text: text,
                        attributedText: attributedText,
                        textFingerprint: "\(textFingerprint)-\(index)-right",
                        pageRange: columns.right.range,
                        fontName: fontName,
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        alignment: alignment,
                        typography: typography,
                        textColor: textColor,
                        readerBackgroundColor: readerBackgroundColor,
                        prefetchConfigurations: adjacentColumnRenderConfigurations(side: .right, around: index)
                    )
                    .frame(
                        width: layoutMetrics.columnWidth(),
                        height: layoutMetrics.textHeight(for: index, showChapterTitle: showChapterTitle),
                        alignment: .topLeading
                    )
                }
                .frame(width: layoutMetrics.contentWidth, alignment: .leading)
            } else {
                ReaderPageTextCanvas(
                    text: text,
                    attributedText: attributedText,
                    textFingerprint: "\(textFingerprint)-\(index)",
                    pageRange: pageRange,
                    fontName: fontName,
                    fontSize: fontSize,
                    lineSpacing: lineSpacing,
                    alignment: alignment,
                    typography: typography,
                    textColor: textColor,
                    readerBackgroundColor: readerBackgroundColor,
                    prefetchConfigurations: adjacentPageRenderConfigurations(around: index)
                )
                .frame(
                    width: layoutMetrics.contentWidth,
                    height: layoutMetrics.textHeight(for: index, showChapterTitle: showChapterTitle),
                    alignment: .topLeading
                )
            }

            Spacer(minLength: 0)
        }
        .padding(.top, layoutMetrics.topPadding)
        .padding(.bottom, layoutMetrics.bottomPadding + layoutMetrics.bottomWidgetReserve)
        .padding(.horizontal, layoutMetrics.horizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            guard index == currentPage else { return }
            onCurrentPageAppear(index, displayPageText)
        }
    }

    private var titleFontWeight: Font.Weight {
        switch typography.titleFontWeight {
        case ..<1:
            return .regular
        case ..<3:
            return .medium
        case ..<5:
            return .semibold
        default:
            return .bold
        }
    }

    private func pageText(for pageRange: ReaderPageRange) -> String {
        let source = text as NSString
        let value = pageRange.text(in: source)
        if !value.isEmpty {
            return value
        }
        return String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(260))
    }

    private func splitColumns(
        _ pageText: String,
        pageRange: ReaderPageRange,
        pageIndex: Int
    ) -> (left: ReaderColumnText, right: ReaderColumnText) {
        let localText = pageText as NSString
        let localLength = localText.length
        guard localLength > 1 else {
            let emptyRight = ReaderPageRange(location: pageRange.endLocation, length: 0)
            return (ReaderColumnText(range: pageRange), ReaderColumnText(range: emptyRight))
        }
        let splitLocation = measuredColumnSplitLocation(in: localText, pageIndex: pageIndex)
            ?? columnSplitLocation(in: localText)
        let clampedSplitLocation = min(max(splitLocation, 1), localLength - 1)
        return (
            ReaderColumnText(range: ReaderPageRange(location: pageRange.location, length: clampedSplitLocation)),
            ReaderColumnText(range: ReaderPageRange(
                location: pageRange.location + clampedSplitLocation,
                length: localLength - clampedSplitLocation
            ))
        )
    }

    private func columnSplitLocation(in text: NSString) -> Int {
        var lineStarts: [Int] = [0]
        var location = 0
        while location < text.length {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            text.getLineStart(&lineStart, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: location, length: 0))
            location = max(lineEnd, location + 1)
            if location < text.length {
                lineStarts.append(location)
            }
        }
        if lineStarts.count > 1 {
            let midpoint = (lineStarts.count + 1) / 2
            return lineStarts[min(max(midpoint, 1), lineStarts.count - 1)]
        }
        return text.length / 2
    }

    #if canImport(UIKit)
    private func measuredColumnSplitLocation(in text: NSString, pageIndex: Int) -> Int? {
        let columnWidth = max(layoutMetrics.columnWidth(), 80)
        let columnHeight = max(layoutMetrics.textHeight(for: pageIndex, showChapterTitle: showChapterTitle), 120)
        guard columnWidth > 1, columnHeight > 1 else { return nil }
        let cacheKey = [
            textFingerprint,
            String(pageIndex),
            String(text.length),
            "\(Int(columnWidth.rounded()))x\(Int(columnHeight.rounded()))",
            fontName,
            String(Int((fontSize * 10).rounded())),
            String(Int((lineSpacing * 10).rounded())),
            String(alignment.rawValue),
            typography.cacheSignature
        ].joined(separator: "|")
        if let cached = ReaderColumnSplitCache.shared.value(for: cacheKey) {
            return cached
        }
        let attributed = ReaderAttributedTextFormatter.makeDisplayAttributedString(
            text: text as String,
            attributedText: nil,
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            alignment: alignment,
            typography: typography
        )
        let visibleRange = ReaderDTCoreTextLayout.visibleRange(
            in: attributed,
            rect: CGRect(x: 0, y: 0, width: columnWidth, height: columnHeight),
            range: NSRange(location: 0, length: text.length)
        )
        let splitLocation = visibleRange.location + visibleRange.length
        guard splitLocation > 0, splitLocation < text.length else { return nil }
        ReaderColumnSplitCache.shared.store(splitLocation, for: cacheKey)
        return splitLocation
    }
    #else
    private func measuredColumnSplitLocation(in text: NSString, pageIndex: Int) -> Int? {
        nil
    }
    #endif

    private func adjacentPageRenderConfigurations(around pageIndex: Int) -> [ReaderPageTextRenderConfiguration] {
        guard !useDoubleColumnLayout else { return [] }
        return adjacentPageCandidates(around: pageIndex).map { _, range in
            renderConfiguration(pageRange: range, textFingerprint: textFingerprint)
        }
    }

    private func adjacentColumnRenderConfigurations(
        side: ReaderColumnSide,
        around pageIndex: Int
    ) -> [ReaderPageTextRenderConfiguration] {
        guard useDoubleColumnLayout else { return [] }
        return adjacentPageCandidates(around: pageIndex).map { index, range in
            let pageText = pageText(for: range)
            let columns = splitColumns(pageText, pageRange: range, pageIndex: index)
            let columnRange = side == .left ? columns.left.range : columns.right.range
            let suffix = side == .left ? "left" : "right"
            return renderConfiguration(pageRange: columnRange, textFingerprint: "\(textFingerprint)-\(index)-\(suffix)")
        }
    }

    private func adjacentPageCandidates(around pageIndex: Int) -> [(index: Int, range: ReaderPageRange)] {
        [-1, 1, -2, 2].compactMap { offset in
            let index = pageIndex + offset
            guard let range = pageRanges[safe: index] else { return nil }
            return (index, range)
        }
    }

    private func renderConfiguration(
        pageRange: ReaderPageRange,
        textFingerprint: String
    ) -> ReaderPageTextRenderConfiguration {
        ReaderPageTextRenderConfiguration(
            text: text,
            attributedText: attributedText,
            textFingerprint: textFingerprint,
            pageRange: pageRange,
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            alignment: alignment,
            typography: typography,
            textColor: UIColor(textColor),
            backgroundColor: UIColor(readerBackgroundColor)
        )
    }
}

private enum ReaderAdjacentChapterSide: Equatable, Sendable {
    case previous
    case next

    var visualCoordinate: Int {
        switch self {
        case .previous:
            return -1
        case .next:
            return 1
        }
    }
}

private struct ReaderBufferedPageDescriptor: Identifiable {
    let id: String
    let pageID: ReaderPageID
    let chapterID: String
    let chapterIndex: Int
    let chapterURL: String
    let sourceID: String
    let pageIndex: Int
    let currentPageIndex: Int
    let pageRange: ReaderPageRange
    let pageRanges: [ReaderPageRange]
    let text: String
    let attributedText: ReaderAttributedText?
    let textFingerprint: String
    let bookTitle: String
    let chapterTitle: String
    let visualCoordinate: Int
    let isActivePage: Bool
    let adjacentSide: ReaderAdjacentChapterSide?

    func repositioned(visualCoordinate: Int, isActivePage: Bool) -> ReaderBufferedPageDescriptor {
        ReaderBufferedPageDescriptor(
            id: id,
            pageID: pageID,
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            chapterURL: chapterURL,
            sourceID: sourceID,
            pageIndex: pageIndex,
            currentPageIndex: currentPageIndex,
            pageRange: pageRange,
            pageRanges: pageRanges,
            text: text,
            attributedText: attributedText,
            textFingerprint: textFingerprint,
            bookTitle: bookTitle,
            chapterTitle: chapterTitle,
            visualCoordinate: visualCoordinate,
            isActivePage: isActivePage,
            adjacentSide: adjacentSide
        )
    }
}

private struct ReaderAdjacentPaginationWorkItem: Sendable {
    let cacheKey: String
    let bookID: String
    let chapterID: String
    let chapterIndex: Int
    let title: String
    let text: String
}

private struct ReaderPaginationRestoreTarget: Equatable {
    let pageIndex: Int
    let textOffset: Int
    let jumpToLastPage: Bool
}

private struct ReaderEdgeFallback: Equatable {
    let side: ReaderAdjacentChapterSide
    let chapterID: String
    let pageIndex: Int
    let firedAt: Date

    func suppresses(side: ReaderAdjacentChapterSide, chapterID: String, pageIndex: Int, now: Date) -> Bool {
        self.side == side
            && self.chapterID == chapterID
            && self.pageIndex == pageIndex
            && now.timeIntervalSince(firedAt) < 0.8
    }
}

/// PR1: gesture direction locked once past tap slop for the whole gesture.
/// A vertical-locked gesture previews nothing and commits nothing on release.
private enum ReaderGestureAxisLock {
    case horizontal
    case vertical
}

/// PR1: cross-chapter intent parked while adjacent pagination runs off the
/// main thread. The current page stays visible; fulfillment rechecks
/// book/chapter/layout identity before committing.
private struct ReaderPendingAdjacentTurn: Equatable {
    let side: ReaderAdjacentChapterSide
    let bookID: String
    let sourceChapterID: String
    let targetChapterID: String
    let layoutSignature: String
}

struct PagedTextReaderView: View {
    let bookID: String
    let chapterID: String
    let chapterIndex: Int
    let chapterURL: String
    let chapterSourceID: String
    let bookTitle: String
    let chapterTitle: String
    let text: String
    let attributedText: ReaderAttributedText?
    let adjacentPageCandidates: [ReaderAdjacentChapterPageCandidate]
    let initialPage: Int
    let initialTextOffset: Int
    let jumpToLastPage: Bool
    let gesturesEnabled: Bool
    let fontName: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let alignment: NSTextAlignment
    let typography: ReaderTypographySettings
    let showChapterTitle: Bool
    let useDoubleColumnOnPad: Bool
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let topMargin: CGFloat
    let bottomMargin: CGFloat
    let widgetBottom: CGFloat
    let widgetTitleLeft: CGFloat
    let widgetTitleTop: CGFloat
    let textColor: Color
    let readerBackgroundColor: Color
    @Binding var currentPage: Int
    @Binding var totalPages: Int
    let onConsumeJumpToLast: () -> Void
    let onPageSelectionChange: (ReaderVisiblePageSelection) -> Void
    /// 分页坐标变化时回调（章节 URL + 每页字符区间）：书签按内容坐标定位需要它。
    let onPaginationComplete: (Int) -> Void
    let onCenterTap: () -> Void
    let onReachLeadingEdge: () -> Void
    let onReachTrailingEdge: () -> Void
    @State private var pageRanges: [ReaderPageRange] = [.empty]
    @State private var containerSize: CGSize = .zero
    @State private var signature = ""
    @State private var paginationTask: Task<Void, Never>?
    @State private var repaginationRequestTask: Task<Void, Never>?
    @State private var paginationGeneration = 0
    @State private var pageDirection: PageDirection = .forward
    @State private var lastTextFingerprint = ""
    @State private var pageRangesChapterID = ""
    @State private var pageRangesTextFingerprint = ""
    @State private var isPaginating = true
    @State private var hasAppliedPaginationPages = false
    @State private var isPaginationComplete = false
    @State private var showPaginationIndicator = false
    @State private var paginationIndicatorTask: Task<Void, Never>?
    @State private var adjacentPaginationTask: Task<Void, Never>?
    @State private var adjacentPaginationSignature = ""
    @State private var adjacentPaginationRevision = 0
    @State private var adjacentTurnOffset = 0
    @State private var adjacentTurnDescriptor: ReaderBufferedPageDescriptor?
    @State private var adjacentTurnCommitTask: Task<Void, Never>?
    @State private var selectedPageID: ReaderPageID?
    /// Finger-following drag state. Visual only: the commit boundary stays in
    /// `selectPage`, so a cancelled drag can never move progress or chapters.
    @State private var dragOffset: CGFloat = 0
    @State private var gestureAxisLock: ReaderGestureAxisLock?
    @State private var pendingAdjacentTurn: ReaderPendingAdjacentTurn?
    @State private var lastEdgeFallback: ReaderEdgeFallback?
    @State private var localPageRangeCache: [String: [ReaderPageRange]] = [:]

    var body: some View {
        GeometryReader { proxy in
            let baseView = ZStack {
                readerBackgroundColor
                    .ignoresSafeArea()

                pageLayer

                if showPaginationIndicator {
                    ProgressView("分页中…")
                        .appChromeFont(size: 14, weight: .medium)
                        .tint(textColor.opacity(0.72))
                        .padding(AppSpacing.compact)
                        .background(readerBackgroundColor.opacity(0.86), in: RoundedRectangle(cornerRadius: 10))
                }

                if gesturesEnabled {
                    interactionSurface(in: proxy.size)
                }
            }
            .contentShape(Rectangle())
            .onAppear {
                updateContainerSize(proxy.size)
                updatePaginationIndicator(isActive: isPaginating)
                scheduleRepagination(force: true, delayNanoseconds: 0, restoreTarget: currentRestoreTarget)
            }
            .readerOnChange(of: proxy.size) { newSize in
                updateContainerSize(newSize)
            }
            .readerOnChange(of: paginationLayoutInputs(size: proxy.size)) { _ in
                scheduleRepagination(force: true)
            }
            .readerOnChange(of: text) { _ in
                let restoreTarget = currentRestoreTarget
                selectedPageID = nil
                lastEdgeFallback = nil
                pendingAdjacentTurn = nil
                resetActiveGesture()
                clearAdjacentChapterTurn()
                resetPaginationState(preserveRenderedPages: true)
                scheduleRepagination(force: true, delayNanoseconds: 0, restoreTarget: restoreTarget)
            }
            .readerOnChange(of: attributedText?.fingerprint ?? "plain") { _ in
                scheduleRepagination(force: true, delayNanoseconds: 0, restoreTarget: currentRestoreTarget)
            }
            .readerOnChange(of: adjacentPaginationInputs(size: proxy.size)) { _ in
                scheduleAdjacentPaginationIfPossible(force: true)
            }
            .readerOnChange(of: currentPage) { _ in
                syncCurrentPageText()
            }
            .readerOnChange(of: isPaginating) { value in
                updatePaginationIndicator(isActive: value)
            }
            .readerOnChange(of: gesturesEnabled) { value in
                guard !value else { return }
                resetActiveGesture()
                pendingAdjacentTurn = nil
            }
            .readerOnChange(of: adjacentPaginationRevision) { _ in
                tryFulfillPendingAdjacentTurn()
            }
            .onDisappear {
                repaginationRequestTask?.cancel()
                repaginationRequestTask = nil
                paginationTask?.cancel()
                paginationTask = nil
                paginationIndicatorTask?.cancel()
                paginationIndicatorTask = nil
                adjacentPaginationTask?.cancel()
                adjacentPaginationTask = nil
                adjacentTurnCommitTask?.cancel()
                adjacentTurnCommitTask = nil
                lastEdgeFallback = nil
                pendingAdjacentTurn = nil
                resetActiveGesture()
                isPaginating = false
                isPaginationComplete = false
                showPaginationIndicator = false
            }
            baseView
        }
    }

    private var pageLayer: some View {
        ZStack {
            let _ = adjacentPaginationRevision
            ForEach(renderedPageDescriptors) { descriptor in
                pageContent(descriptor)
                    .offset(x: pageOffset(for: descriptor.visualCoordinate))
                    .zIndex(descriptor.isActivePage ? 1 : 0)
                    .accessibilityHidden(!descriptor.isActivePage)
            }
        }
        // Finger offset rides on top of page coordinates. It carries no
        // animation modifier, so it tracks 1:1; settle transactions below
        // animate it together with the page-coordinate change.
        .offset(x: dragOffset)
        .clipped()
        .animation(AppMotion.standard, value: selectedPageID?.id ?? "")
    }

    private var renderedPageDescriptors: [ReaderBufferedPageDescriptor] {
        let descriptors = pageWindowDescriptors
        guard !descriptors.isEmpty else { return [] }
        let selectedIndex = selectedDescriptorIndex(in: descriptors)
        return descriptors.enumerated().compactMap { index, descriptor in
            guard abs(index - selectedIndex) <= 1 else { return nil }
            return descriptor.repositioned(
                visualCoordinate: index - selectedIndex,
                isActivePage: index == selectedIndex
            )
        }
    }

    private var pageWindowDescriptors: [ReaderBufferedPageDescriptor] {
        var descriptorsByPageID: [ReaderPageID: ReaderBufferedPageDescriptor] = [:]
        for descriptor in currentChapterPageDescriptors() {
            descriptorsByPageID[descriptor.pageID] = descriptor
        }
        for candidate in adjacentPageCandidates {
            for descriptor in candidatePageDescriptors(candidate) {
                if descriptorsByPageID[descriptor.pageID] == nil {
                    descriptorsByPageID[descriptor.pageID] = descriptor
                }
            }
        }
        return descriptorsByPageID.values.sorted {
            if $0.chapterIndex == $1.chapterIndex {
                return $0.pageIndex < $1.pageIndex
            }
            return $0.chapterIndex < $1.chapterIndex
        }
    }

    private func selectedDescriptorIndex(in descriptors: [ReaderBufferedPageDescriptor]) -> Int {
        if let selectedPageID,
           let index = descriptors.firstIndex(where: { $0.pageID == selectedPageID }) {
            return index
        }
        if let index = descriptors.firstIndex(where: { $0.chapterID == chapterID && $0.pageIndex == currentPage }) {
            return index
        }
        return descriptors.firstIndex(where: { $0.chapterID == chapterID }) ?? 0
    }

    private func currentChapterPageDescriptors() -> [ReaderBufferedPageDescriptor] {
        guard !pageRanges.isEmpty, pageRangesBelongToCurrentContent else { return [] }
        return pageRanges.indices.compactMap { index in
            guard let pageRange = pageRanges[safe: index] else { return nil }
            return ReaderBufferedPageDescriptor(
                id: "current-\(chapterID)-\(lastTextFingerprint)-\(index)",
                pageID: ReaderPageID(chapterID: chapterID, pageIndex: index),
                chapterID: chapterID,
                chapterIndex: chapterIndex,
                chapterURL: chapterURL,
                sourceID: chapterSourceID,
                pageIndex: index,
                currentPageIndex: index,
                pageRange: pageRange,
                pageRanges: pageRanges,
                text: text,
                attributedText: attributedText,
                textFingerprint: lastTextFingerprint,
                bookTitle: bookTitle,
                chapterTitle: chapterTitle,
                visualCoordinate: index - currentPage,
                isActivePage: selectedPageID == nil && index == currentPage,
                adjacentSide: nil
            )
        }
    }

    private func candidatePageDescriptors(_ candidate: ReaderAdjacentChapterPageCandidate) -> [ReaderBufferedPageDescriptor] {
        guard let ranges = cachedPageRanges(for: candidate), !ranges.isEmpty else { return [] }
        let side: ReaderAdjacentChapterSide? = {
            if candidate.chapterIndex < chapterIndex { return .previous }
            if candidate.chapterIndex > chapterIndex { return .next }
            return nil
        }()
        let textFingerprint = ReaderContentFingerprint.make(for: candidate.displayContent)
        return ranges.indices.compactMap { index in
            guard let pageRange = ranges[safe: index] else { return nil }
            return ReaderBufferedPageDescriptor(
                id: "window-\(candidate.id)-\(index)",
                pageID: ReaderPageID(chapterID: candidate.chapter.id, pageIndex: index),
                chapterID: candidate.chapter.id,
                chapterIndex: candidate.chapterIndex,
                chapterURL: candidate.chapter.url,
                sourceID: candidate.chapter.sourceID,
                pageIndex: index,
                currentPageIndex: index,
                pageRange: pageRange,
                pageRanges: ranges,
                text: candidate.displayContent,
                attributedText: nil,
                textFingerprint: textFingerprint,
                bookTitle: bookTitle,
                chapterTitle: candidate.chapter.title,
                visualCoordinate: 0,
                isActivePage: false,
                adjacentSide: side
            )
        }
    }

    private func cachedPageRanges(for candidate: ReaderAdjacentChapterPageCandidate) -> [ReaderPageRange]? {
        let metrics = effectiveLayoutMetrics()
        let layoutSize = metrics.contentSize
        guard layoutSize.width > 0, layoutSize.height > 0 else { return nil }
        let reservedHeight = showChapterTitle ? metrics.titleFirstPageReserve : CGFloat(0)
        let cacheKey = adjacentPaginationCacheKey(
            for: candidate,
            layoutSize: layoutSize,
            metrics: metrics,
            reservedHeight: reservedHeight
        )
        return localPageRangeCache[cacheKey] ?? ReaderChapterPageCache.shared.cachedPageRanges(for: cacheKey)
    }

    /// PR1: the gesture path never paginates synchronously. When the neighbor
    /// page is not rendered yet, park the intent, kick the shared async
    /// adjacent-pagination task, and keep the current page visible with a
    /// local indicator. Fulfillment rechecks book/chapter/layout identity.
    private func parkPendingAdjacentTurn(side: ReaderAdjacentChapterSide) {
        guard let candidate = adjacentCandidate(for: side) else { return }
        let pending = ReaderPendingAdjacentTurn(
            side: side,
            bookID: bookID,
            sourceChapterID: chapterID,
            targetChapterID: candidate.chapter.id,
            layoutSignature: signature
        )
        if pendingAdjacentTurn == pending {
            updatePaginationIndicator(isActive: true)
            return
        }
        // A new intent (including the reverse direction) replaces the old one:
        // continuous back-and-forth never stacks chapter requests.
        pendingAdjacentTurn = pending
        scheduleAdjacentPaginationIfPossible(force: false)
        updatePaginationIndicator(isActive: true)
        tryFulfillPendingAdjacentTurn()
    }

    private func tryFulfillPendingAdjacentTurn() {
        guard let pending = pendingAdjacentTurn else { return }
        guard pending.bookID == bookID,
              pending.sourceChapterID == chapterID,
              pending.layoutSignature == signature else {
            pendingAdjacentTurn = nil
            return
        }
        guard let candidate = adjacentCandidate(for: pending.side),
              candidate.chapter.id == pending.targetChapterID else {
            if adjacentCandidate(for: pending.side) == nil {
                pendingAdjacentTurn = nil
            }
            return
        }
        guard let ranges = cachedPageRanges(for: candidate), !ranges.isEmpty else { return }
        let descriptors = pageWindowDescriptors
        guard !descriptors.isEmpty else { return }
        let selectedIndex = selectedDescriptorIndex(in: descriptors)
        let targetIndex = pending.side == .next ? selectedIndex + 1 : selectedIndex - 1
        guard descriptors.indices.contains(targetIndex) else { return }
        let descriptor = descriptors[targetIndex]
        guard descriptor.chapterID == pending.targetChapterID else { return }
        pendingAdjacentTurn = nil
        let direction: PageDirection = pending.side == .next ? .forward : .backward
        withAnimation(AppMotion.standard) {
            dragOffset = 0
            selectPage(descriptor, direction: direction)
        }
    }

    private func resetActiveGesture() {
        gestureAxisLock = nil
        dragOffset = 0
    }

    private func adjacentCandidate(for side: ReaderAdjacentChapterSide) -> ReaderAdjacentChapterPageCandidate? {
        let anchorIndex = selectedDescriptor(in: pageWindowDescriptors)?.chapterIndex ?? chapterIndex
        switch side {
        case .previous:
            return adjacentPageCandidates.first { $0.chapterIndex == anchorIndex - 1 }
        case .next:
            return adjacentPageCandidates.first { $0.chapterIndex == anchorIndex + 1 }
        }
    }

    private func selectedDescriptor(in descriptors: [ReaderBufferedPageDescriptor]) -> ReaderBufferedPageDescriptor? {
        guard !descriptors.isEmpty else { return nil }
        return descriptors[selectedDescriptorIndex(in: descriptors)]
    }

    private func pageOffset(for visualCoordinate: Int) -> CGFloat {
        CGFloat(visualCoordinate) * max(containerSize.width, 1)
    }

    @ViewBuilder
    private func pageContent(_ descriptor: ReaderBufferedPageDescriptor) -> some View {
        ReaderPageContentBlock(
            index: descriptor.pageIndex,
            currentPage: descriptor.currentPageIndex,
            pageRange: descriptor.pageRange,
            pageRanges: descriptor.pageRanges,
            text: descriptor.text,
            attributedText: descriptor.attributedText,
            textFingerprint: descriptor.textFingerprint,
            bookTitle: descriptor.bookTitle,
            chapterTitle: descriptor.chapterTitle,
            showChapterTitle: showChapterTitle,
            useDoubleColumnLayout: shouldUseDoubleColumnLayout,
            layoutMetrics: layoutMetrics,
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            alignment: alignment,
            typography: typography,
            textColor: textColor,
            readerBackgroundColor: readerBackgroundColor,
            onCurrentPageAppear: { _, _ in
                // PR1: appear delivery can lag the state that rendered this
                // view (e.g. transient page 0 outlives moveToLastPage after a
                // backward chapter switch). The captured isActivePage flag is
                // stale by design; re-validate against live selection state.
                guard ReaderPageTurnPolicy.shouldDeliverPageAppear(
                    appearingPageID: descriptor.pageID,
                    selectedPageID: selectedPageID,
                    currentChapterID: chapterID,
                    currentPageIndex: currentPage
                ) else { return }
                emitPageSelection(descriptor)
            }
        )
        .equatable()
    }

    private var shouldUseDoubleColumnLayout: Bool {
        guard useDoubleColumnOnPad else { return false }
        return WindowMetrics.allowsReaderDoubleColumn(in: containerSize)
    }

    private var layoutMetrics: ReaderPageLayoutMetrics {
        Self.layoutMetrics(
            for: containerSize,
            horizontalPadding: horizontalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetBottom: widgetBottom,
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleTop: widgetTitleTop,
            typography: typography,
            fontSize: fontSize
        )
    }

    private static func layoutMetrics(
        for size: CGSize,
        horizontalPadding: CGFloat,
        topMargin: CGFloat,
        bottomMargin: CGFloat,
        widgetBottom: CGFloat,
        widgetTitleLeft: CGFloat,
        widgetTitleTop: CGFloat,
        typography: ReaderTypographySettings,
        fontSize: CGFloat
    ) -> ReaderPageLayoutMetrics {
        ReaderPageLayoutMetrics(
            pageSize: CGSize(width: max(size.width, 1), height: max(size.height, 1)),
            horizontalPadding: min(max(horizontalPadding, 0), max(0, (size.width - max(60, fontSize * 3)) / 2)),
            topPadding: topMargin,
            bottomPadding: bottomMargin,
            bottomWidgetReserve: widgetBottom,
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleTop: widgetTitleTop,
            titleFirstPageReserve: max(widgetTitleTop + fontSize * 2 + CGFloat(typography.titleParagraphSpacing), 1),
            titleContinuingPageReserve: max(fontSize + CGFloat(typography.titleLineSpacing), 1),
            columnSpacing: 18
        )
    }

    private func splitColumns(
        _ pageText: String,
        pageRange: ReaderPageRange,
        pageIndex: Int
    ) -> (left: ReaderColumnText, right: ReaderColumnText) {
        let localText = pageText as NSString
        let localLength = localText.length
        guard localLength > 1 else {
            let emptyRight = ReaderPageRange(location: pageRange.endLocation, length: 0)
            return (
                ReaderColumnText(range: pageRange),
                ReaderColumnText(range: emptyRight)
            )
        }

        let splitLocation = measuredColumnSplitLocation(in: localText, pageIndex: pageIndex)
            ?? columnSplitLocation(in: localText)
        let clampedSplitLocation = min(max(splitLocation, 1), localLength - 1)
        let leftRange = ReaderPageRange(
            location: pageRange.location,
            length: clampedSplitLocation
        )
        let rightRange = ReaderPageRange(
            location: pageRange.location + clampedSplitLocation,
            length: localLength - clampedSplitLocation
        )
        return (
            ReaderColumnText(range: leftRange),
            ReaderColumnText(range: rightRange)
        )
    }

    private func columnSplitLocation(in text: NSString) -> Int {
        var lineStarts: [Int] = [0]
        var location = 0
        while location < text.length {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            text.getLineStart(
                &lineStart,
                end: &lineEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: location, length: 0)
            )
            location = max(lineEnd, location + 1)
            if location < text.length {
                lineStarts.append(location)
            }
        }
        if lineStarts.count > 1 {
            let midpoint = (lineStarts.count + 1) / 2
            return lineStarts[min(max(midpoint, 1), lineStarts.count - 1)]
        }
        return text.length / 2
    }

    #if canImport(UIKit)
    private func measuredColumnSplitLocation(in text: NSString, pageIndex: Int) -> Int? {
        let columnWidth = max(layoutMetrics.columnWidth(), 80)
        let columnHeight = max(layoutMetrics.textHeight(for: pageIndex, showChapterTitle: showChapterTitle), 120)
        guard columnWidth > 1, columnHeight > 1 else { return nil }
        let cacheKey = [
            lastTextFingerprint,
            String(pageIndex),
            String(text.length),
            "\(Int(columnWidth.rounded()))x\(Int(columnHeight.rounded()))",
            fontName,
            String(Int((fontSize * 10).rounded())),
            String(Int((lineSpacing * 10).rounded())),
            String(alignment.rawValue),
            typography.cacheSignature
        ].joined(separator: "|")
        if let cached = ReaderColumnSplitCache.shared.value(for: cacheKey) {
            return cached
        }

        let attributed = ReaderAttributedTextFormatter.makeDisplayAttributedString(
            text: text as String,
            attributedText: nil,
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            alignment: alignment,
            typography: typography
        )
        let visibleRange = ReaderDTCoreTextLayout.visibleRange(
            in: attributed,
            rect: CGRect(x: 0, y: 0, width: columnWidth, height: columnHeight),
            range: NSRange(location: 0, length: text.length)
        )
        let splitLocation = visibleRange.location + visibleRange.length
        guard splitLocation > 0, splitLocation < text.length else { return nil }
        ReaderColumnSplitCache.shared.store(splitLocation, for: cacheKey)
        return splitLocation
    }
    #else
    private func measuredColumnSplitLocation(in text: NSString, pageIndex: Int) -> Int? {
        nil
    }
    #endif

    private func adjacentPageRenderConfigurations(around pageIndex: Int) -> [ReaderPageTextRenderConfiguration] {
        guard !shouldUseDoubleColumnLayout else { return [] }
        return adjacentPageCandidates(around: pageIndex).map { index, range in
            renderConfiguration(pageRange: range, textFingerprint: lastTextFingerprint)
        }
    }

    private func adjacentColumnRenderConfigurations(
        side: ReaderColumnSide,
        around pageIndex: Int
    ) -> [ReaderPageTextRenderConfiguration] {
        guard shouldUseDoubleColumnLayout else { return [] }
        return adjacentPageCandidates(around: pageIndex).map { index, range in
            let pageText = pageText(for: range)
            let columns = splitColumns(pageText, pageRange: range, pageIndex: index)
            let columnRange = side == .left ? columns.left.range : columns.right.range
            let suffix = side == .left ? "left" : "right"
            return renderConfiguration(
                pageRange: columnRange,
                textFingerprint: "\(lastTextFingerprint)-\(index)-\(suffix)"
            )
        }
    }

    private func adjacentPageCandidates(around pageIndex: Int) -> [(index: Int, range: ReaderPageRange)] {
        [-1, 1, -2, 2].compactMap { offset in
            let index = pageIndex + offset
            guard let range = pageRanges[safe: index] else { return nil }
            return (index, range)
        }
    }

    private func renderConfiguration(
        pageRange: ReaderPageRange,
        textFingerprint: String
    ) -> ReaderPageTextRenderConfiguration {
        ReaderPageTextRenderConfiguration(
            text: text,
            attributedText: attributedText,
            textFingerprint: textFingerprint,
            pageRange: pageRange,
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            alignment: alignment,
            typography: typography,
            textColor: UIColor(textColor),
            backgroundColor: UIColor(readerBackgroundColor)
        )
    }

    private func interactionSurface(in size: CGSize) -> some View {
        Color.black.opacity(0.001)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .accessibilityIdentifier("reader.interaction.surface")
            .accessibilityLabel("阅读区域")
            .accessibilityHint("轻点中间显示工具栏，轻点左右区域翻页，左右滑动切换页面。")
            .readerAccessibilityActions(
                ReaderAccessActionCoordinator(
                    toggleChrome: onCenterTap,
                    previousPage: turnBackward,
                    nextPage: turnForward
                )
            )
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        handleDragChanged(value, in: size)
                    }
                    .onEnded { value in
                        handleReaderInteractionEnd(value, in: size)
                    }
            )
    }

    private func handleReaderInteractionEnd(_ value: DragGesture.Value, in size: CGSize) {
        let tapSlop = ReaderPageTurnPolicy.tapSlop
        let isTap = abs(value.translation.width) <= tapSlop && abs(value.translation.height) <= tapSlop
        if isTap {
            resetActiveGesture()
            handleTap(at: value.startLocation, in: size)
            return
        }
        handleDragEnd(value)
    }

    private func handleTap(at location: CGPoint, in size: CGSize) {
        let centerWidth = max(120, size.width * 0.34)
        let centerHeight = max(160, size.height * 0.42)
        let centerRect = CGRect(
            x: (size.width - centerWidth) / 2,
            y: (size.height - centerHeight) / 2,
            width: centerWidth,
            height: centerHeight
        )
        if centerRect.contains(location) {
            onCenterTap()
            return
        }
        guard canTurnKnownPage else { return }
        if location.x < size.width / 2 {
            turnBackward()
        } else {
            turnForward()
        }
    }

    private func handleDragEnd(_ value: DragGesture.Value) {
        guard canTurnKnownPage else {
            resetActiveGesture()
            return
        }
        // PR1: the direction lock spans the whole gesture. A vertical-locked
        // drag previews nothing and commits nothing on release, even if dx
        // alone would cross the horizontal threshold (dx=40, dy=200).
        if gestureAxisLock == .vertical
            || ReaderPageTurnPolicy.isVerticalDominant(
                width: value.translation.width,
                height: value.translation.height
            ) {
            gestureAxisLock = nil
            withAnimation(AppMotion.standard) {
                dragOffset = 0
            }
            return
        }
        gestureAxisLock = nil
        switch ReaderPageTurnPolicy.decide(
            translation: value.translation.width,
            predictedEndTranslation: value.predictedEndTranslation.width,
            containerWidth: containerSize.width,
            hasForwardCandidate: hasRenderedNeighbor(direction: .forward),
            hasBackwardCandidate: hasRenderedNeighbor(direction: .backward)
        ) {
        case .commitForward:
            withAnimation(AppMotion.standard) {
                dragOffset = 0
                turnForward()
            }
        case .commitBackward:
            withAnimation(AppMotion.standard) {
                dragOffset = 0
                turnBackward()
            }
        case .legacyForward:
            dragOffset = 0
            turnForward()
        case .legacyBackward:
            dragOffset = 0
            turnBackward()
        case .cancel:
            withAnimation(AppMotion.standard) {
                dragOffset = 0
            }
        }
    }

    private func handleDragChanged(_ value: DragGesture.Value, in size: CGSize) {
        guard gesturesEnabled, canTurnKnownPage else {
            resetActiveGesture()
            return
        }
        let dx = value.translation.width
        let dy = value.translation.height
        // PR1: lock the direction once past tap slop; vertical stays vertical
        // for this whole gesture so release cannot reinterpret it as a turn.
        if gestureAxisLock == nil,
           max(abs(dx), abs(dy)) > ReaderPageTurnPolicy.tapSlop {
            gestureAxisLock = ReaderPageTurnPolicy.isVerticalDominant(width: dx, height: dy)
                ? .vertical
                : .horizontal
        }
        guard gestureAxisLock == .horizontal else {
            dragOffset = 0
            return
        }
        guard abs(dx) > ReaderPageTurnPolicy.tapSlop else {
            dragOffset = 0
            return
        }
        let direction: PageDirection = dx < 0 ? .forward : .backward
        dragOffset = ReaderPageTurnPolicy.dragPreviewOffset(
            translation: dx,
            hasCandidateInDragDirection: hasRenderedNeighbor(direction: direction)
        )
    }

    private func hasRenderedNeighbor(direction: PageDirection) -> Bool {
        let descriptors = pageWindowDescriptors
        let selectedIndex = selectedDescriptorIndex(in: descriptors)
        switch direction {
        case .forward:
            return descriptors.indices.contains(selectedIndex + 1)
        case .backward:
            return descriptors.indices.contains(selectedIndex - 1)
        }
    }

    private func turnForward() {
        guard gesturesEnabled else { return }
        guard canTurnKnownPage else { return }
        let descriptors = pageWindowDescriptors
        guard !descriptors.isEmpty else { return }
        #if DEBUG
        print("[ReaderPage] turnForward selected=\(selectedPageID?.id ?? "\(chapterID)#\(currentPage)") pages=\(descriptors.count) isPaginating=\(isPaginating) isComplete=\(isPaginationComplete)")
        #endif
        let selectedIndex = selectedDescriptorIndex(in: descriptors)
        let nextIndex = selectedIndex + 1
        if descriptors.indices.contains(nextIndex) {
            selectPage(descriptors[nextIndex], direction: .forward)
            return
        }
        // PR1: never paginate synchronously on the gesture path. When the
        // next chapter is already in the window, park the intent and wait for
        // the shared async adjacent-pagination task.
        if adjacentCandidate(for: .next) != nil {
            parkPendingAdjacentTurn(side: .next)
            return
        }
        if isPaginating || !isPaginationComplete {
            updatePaginationIndicator(isActive: true)
        } else {
            guard shouldEmitEdgeFallback(side: .next) else { return }
            #if DEBUG
            print("[ReaderPage] adjacentTurn fallback side=next")
            #endif
            onReachTrailingEdge()
        }
    }

    private func turnBackward() {
        guard gesturesEnabled else { return }
        guard canTurnKnownPage else { return }
        let descriptors = pageWindowDescriptors
        guard !descriptors.isEmpty else { return }
        #if DEBUG
        print("[ReaderPage] turnBackward selected=\(selectedPageID?.id ?? "\(chapterID)#\(currentPage)") pages=\(descriptors.count)")
        #endif
        let selectedIndex = selectedDescriptorIndex(in: descriptors)
        let previousIndex = selectedIndex - 1
        if descriptors.indices.contains(previousIndex) {
            selectPage(descriptors[previousIndex], direction: .backward)
            return
        }
        // PR1: never paginate synchronously on the gesture path (see turnForward).
        if adjacentCandidate(for: .previous) != nil {
            parkPendingAdjacentTurn(side: .previous)
            return
        }
        if isPaginating || !isPaginationComplete {
            updatePaginationIndicator(isActive: true)
        } else {
            guard shouldEmitEdgeFallback(side: .previous) else { return }
            #if DEBUG
            print("[ReaderPage] adjacentTurn fallback side=previous")
            #endif
            onReachLeadingEdge()
        }
    }

    private func shouldEmitEdgeFallback(side: ReaderAdjacentChapterSide) -> Bool {
        let selected = selectedPageID ?? ReaderPageID(chapterID: chapterID, pageIndex: currentPage)
        let now = Date()
        if lastEdgeFallback?.suppresses(side: side, chapterID: selected.chapterID, pageIndex: selected.pageIndex, now: now) == true {
            return false
        }
        lastEdgeFallback = ReaderEdgeFallback(
            side: side,
            chapterID: selected.chapterID,
            pageIndex: selected.pageIndex,
            firedAt: now
        )
        return true
    }

    private func selectPage(_ descriptor: ReaderBufferedPageDescriptor, direction: PageDirection) {
        lastEdgeFallback = nil
        if let pending = pendingAdjacentTurn, descriptor.chapterID != pending.targetChapterID {
            pendingAdjacentTurn = nil
        }
        pageDirection = direction
        selectedPageID = descriptor.pageID
        if currentPage != descriptor.pageIndex {
            currentPage = descriptor.pageIndex
        }
        updateTotalPagesIfNeeded(descriptor.pageRanges.count)
        #if DEBUG
        print("[ReaderPage] select \(direction == .forward ? "next" : "previous") page=\(descriptor.pageID.id)")
        #endif
        emitPageSelection(descriptor)
    }

    private func clearAdjacentChapterTurn() {
        adjacentTurnCommitTask?.cancel()
        adjacentTurnCommitTask = nil
        adjacentTurnDescriptor = nil
        adjacentTurnOffset = 0
    }

    private var canTurnKnownPage: Bool {
        hasAppliedPaginationPages || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func updateContainerSize(_ size: CGSize) {
        let widthChanged = abs(size.width - containerSize.width) > 1
        let heightChanged = abs(size.height - containerSize.height) > 1
        guard widthChanged || heightChanged else { return }
        containerSize = size
    }

    private func paginationLayoutInputs(size: CGSize) -> ReaderPaginationLayoutInputs {
        ReaderPaginationLayoutInputs(
            size: size,
            fontName: fontName,
            fontSize: fontSize,
            lineSpacing: lineSpacing,
            alignment: alignment,
            typography: typography,
            horizontalPadding: horizontalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetBottom: widgetBottom,
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleTop: widgetTitleTop
        )
    }

    private func resetPaginationState(preserveRenderedPages: Bool = false) {
        repaginationRequestTask?.cancel()
        repaginationRequestTask = nil
        paginationTask?.cancel()
        paginationTask = nil
        paginationIndicatorTask?.cancel()
        paginationIndicatorTask = nil
        signature = ""
        if preserveRenderedPages, shouldKeepAdjacentTurnBridge {
            adjacentTurnCommitTask?.cancel()
            adjacentTurnCommitTask = nil
        } else {
            clearAdjacentChapterTurn()
        }
        if preserveRenderedPages {
            if pageRanges.isEmpty {
                pageRanges = [.empty]
                if totalPages != 1 {
                    totalPages = 1
                }
                if currentPage != 0 {
                    currentPage = 0
                }
            }
        } else {
            pageRanges = [.empty]
            if totalPages != 1 {
                totalPages = 1
            }
            if currentPage != 0 {
                currentPage = 0
            }
        }
        lastTextFingerprint = ""
        if !preserveRenderedPages || pageRanges == [.empty] {
            pageRangesChapterID = ""
            pageRangesTextFingerprint = ""
        }
        isPaginating = true
        hasAppliedPaginationPages = false
        isPaginationComplete = false
        showPaginationIndicator = false
    }

    private var currentRestoreTarget: ReaderPaginationRestoreTarget {
        ReaderPaginationRestoreTarget(
            pageIndex: max(0, initialPage),
            textOffset: max(0, initialTextOffset),
            jumpToLastPage: jumpToLastPage
        )
    }

    private func scheduleRepagination(
        force: Bool,
        delayNanoseconds: UInt64 = 140_000_000,
        restoreTarget: ReaderPaginationRestoreTarget? = nil
    ) {
        isPaginating = true
        repaginationRequestTask?.cancel()
        let restoreTarget = restoreTarget
        repaginationRequestTask = Task { @MainActor in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled else { return }
            repaginateIfNeeded(force: force, restoreTarget: restoreTarget)
        }
    }

    private func repaginateIfNeeded(force: Bool, restoreTarget: ReaderPaginationRestoreTarget? = nil) {
        let metrics = effectiveLayoutMetrics()
        let layoutSize = metrics.contentSize
        guard layoutSize.width > 0, layoutSize.height > 0 else {
            isPaginating = false
            return
        }
        let reservedHeight = showChapterTitle ? metrics.titleFirstPageReserve : CGFloat(0)
        let continuingReservedHeight = showChapterTitle ? metrics.titleContinuingPageReserve : CGFloat(0)
        let nextSignature = ReaderPageLayoutSignature(
            bookID: bookID,
            chapterID: chapterID,
            chapterIndex: chapterIndex,
            textFingerprint: ReaderContentFingerprint.make(for: text),
            richTextFingerprint: attributedText?.fingerprint ?? "plain",
            width: Int(layoutSize.width.rounded()),
            height: Int(layoutSize.height.rounded()),
            fontName: fontName,
            fontSize: Int((fontSize * 10).rounded()),
            lineSpacing: Int((lineSpacing * 10).rounded()),
            alignment: alignment.rawValue,
            typographySignature: typography.cacheSignature + "|" + metrics.cacheSignature,
            showsChapterTitle: showChapterTitle,
            firstPageReservedHeight: Int(reservedHeight.rounded())
        ).cacheKey
        if !force, nextSignature == signature {
            isPaginating = false
            return
        }
        signature = nextSignature
        paginationTask?.cancel()

        let snapshotText = text
        let snapshotAttributedText = attributedText
        #if canImport(UIKit)
        let snapshotSize = CGSize(
            width: max(layoutSize.width, 1),
            height: max(layoutSize.height, 1)
        )
        #else
        let snapshotSize = layoutSize
        #endif
        let snapshotFontName = fontName
        let snapshotFontSize = fontSize
        let snapshotLineSpacing = lineSpacing
        let snapshotAlignment = alignment
        let textFingerprint = ReaderContentFingerprint.make(for: text)
        let isNewText = textFingerprint != lastTextFingerprint
        let trimmedSnapshotText = snapshotText.trimmingCharacters(in: .whitespacesAndNewlines)
        if isNewText {
            lastTextFingerprint = textFingerprint
        }
        let target = restoreTarget ?? currentRestoreTarget
        let targetPage = isNewText ? target.pageIndex : currentPage
        let jumpToLast = isNewText ? target.jumpToLastPage : false
        let restoredUTF16Offset = target.textOffset > 0 ? target.textOffset : nil
        let anchorUTF16Offset = isNewText ? restoredUTF16Offset : utf16Offset(beforePage: currentPage, in: pageRanges)
        paginationGeneration += 1
        let generation = paginationGeneration
        isPaginating = true

        if trimmedSnapshotText.isEmpty {
            applyPageRanges([.empty], targetPage: 0, jumpToLast: false, anchorUTF16Offset: nil, isComplete: true)
            isPaginating = false
            return
        }

        if let cached = ReaderChapterPageCache.shared.cachedPageRanges(for: nextSignature) {
            applyPageRanges(
                cached,
                targetPage: targetPage,
                jumpToLast: jumpToLast,
                anchorUTF16Offset: anchorUTF16Offset,
                isComplete: true
            )
            isPaginating = false
            return
        }

        paginationTask = Task { @MainActor in
            defer {
                if paginationGeneration == generation {
                    isPaginating = false
                }
            }

            if let cached = await ReaderChapterPageCache.shared.pageRanges(for: nextSignature) {
                guard paginationGeneration == generation, signature == nextSignature else { return }
                applyPageRanges(
                    cached,
                    targetPage: targetPage,
                    jumpToLast: jumpToLast,
                    anchorUTF16Offset: anchorUTF16Offset,
                    isComplete: true
                )
                return
            }

            let request = ReaderPaginationRequest(
                text: snapshotText,
                attributedText: snapshotAttributedText,
                size: snapshotSize,
                fontName: snapshotFontName,
                fontSize: snapshotFontSize,
                lineSpacing: snapshotLineSpacing,
                alignment: snapshotAlignment,
                typography: typography,
                firstPageReservedHeight: reservedHeight,
                continuingPageReservedHeight: continuingReservedHeight
            )
            var didApplyInitialBatch = false
            var computed: [ReaderPageRange] = []
            var completedStream = false
            let streamOptions = ReaderPaginationStreamOptions(
                firstBatchPageCount: initialStreamingPageCount(
                    targetPage: targetPage,
                    jumpToLast: jumpToLast
                ),
                batchPageCount: ReaderPaginationStreamOptions.default.batchPageCount
            )
            let stream = SwiftUITextReaderEngine.shared.paginateStream(request: request, options: streamOptions)
            for await batch in stream {
                guard paginationGeneration == generation, signature == nextSignature else { return }
                computed = batch.pageRanges
                if didApplyInitialBatch {
                    updateStreamingPageRanges(batch.pageRanges, isComplete: batch.isComplete)
                } else if canApplyInitialStreamingBatch(
                    batch.pageRanges,
                    targetPage: targetPage,
                    jumpToLast: jumpToLast,
                    anchorUTF16Offset: anchorUTF16Offset,
                    isComplete: batch.isComplete
                ) {
                    applyPageRanges(
                        batch.pageRanges,
                        targetPage: targetPage,
                        jumpToLast: jumpToLast,
                        anchorUTF16Offset: anchorUTF16Offset,
                        isComplete: batch.isComplete
                    )
                    didApplyInitialBatch = true
                }
                if batch.isComplete {
                    completedStream = true
                    break
                }
            }

            guard completedStream, !computed.isEmpty, !Task.isCancelled else { return }
            await ReaderChapterPageCache.shared.store(
                ReaderCachedChapterPages(
                    cacheKey: nextSignature,
                    bookID: bookID,
                    chapterID: chapterID,
                    chapterIndex: chapterIndex,
                    title: chapterTitle,
                    pageRanges: computed,
                    loadedAt: Date()
                )
            )
            await ReaderChapterPageCache.shared.prune(bookID: bookID, around: chapterIndex)
            guard paginationGeneration == generation, signature == nextSignature else { return }
            scheduleAdjacentPaginationIfPossible(force: true)
            if !didApplyInitialBatch {
                applyPageRanges(
                    computed,
                    targetPage: targetPage,
                    jumpToLast: jumpToLast,
                    anchorUTF16Offset: anchorUTF16Offset,
                    isComplete: true
                )
            } else if !isPaginationComplete {
                updateStreamingPageRanges(computed, isComplete: true)
            }
        }
    }

    private func canApplyInitialStreamingBatch(
        _ computed: [ReaderPageRange],
        targetPage: Int,
        jumpToLast: Bool,
        anchorUTF16Offset: Int?,
        isComplete: Bool
    ) -> Bool {
        guard !computed.isEmpty else { return false }
        if isComplete { return true }
        if jumpToLast { return false }
        if let anchorUTF16Offset {
            return utf16Length(in: computed) > anchorUTF16Offset
        }
        return computed.indices.contains(targetPage)
    }

    private func initialStreamingPageCount(targetPage: Int, jumpToLast: Bool) -> Int {
        guard !jumpToLast else { return ReaderPaginationStreamOptions.default.resolvedFirstBatchPageCount }
        return max(ReaderPaginationStreamOptions.default.resolvedFirstBatchPageCount, targetPage + 1)
    }

    private func applyPageRanges(
        _ computed: [ReaderPageRange],
        targetPage: Int,
        jumpToLast: Bool,
        anchorUTF16Offset: Int?,
        isComplete: Bool
    ) {
        let resolved = computed.isEmpty ? [.empty] : computed
        let pageCount = max(resolved.count, 1)
        if jumpToLast {
            markPageRangesForCurrentContent()
            pageRanges = resolved
            if totalPages != pageCount {
                totalPages = pageCount
            }
            hasAppliedPaginationPages = true
            isPaginationComplete = isComplete
            if isComplete {
                moveToLastPage()
                onPaginationComplete(max(resolved.count, 1))
            }
            return
        }

        let target = anchorUTF16Offset.map { pageIndex(containingUTF16Offset: $0, in: resolved) } ?? targetPage
        let clamped = min(max(target, 0), resolved.count - 1)
        let shouldCompleteAdjacentTurn = shouldCompleteAdjacentTurnBridge(pageIndex: clamped)
        // Pagination data always refreshes, but the visible selection only
        // moves when this paginator's chapter is the visible one. Otherwise a
        // background repagination (e.g. the anchor chapter after a theme
        // change while the user reads another chapter of the window) would
        // yank the user back and emit a bogus page location for progress.
        let isVisibleChapter = selectedPageID == nil || selectedPageID?.chapterID == chapterID
        runWithoutPageTurnAnimationIfNeeded(shouldCompleteAdjacentTurn) {
            markPageRangesForCurrentContent()
            pageRanges = resolved
            if totalPages != pageCount {
                totalPages = pageCount
            }
            hasAppliedPaginationPages = true
            isPaginationComplete = isComplete
            pageDirection = clamped >= currentPage ? .forward : .backward
            if isVisibleChapter {
                if currentPage != clamped {
                    currentPage = clamped
                }
                selectedPageID = ReaderPageID(chapterID: chapterID, pageIndex: clamped)
            }
            if shouldCompleteAdjacentTurn {
                finishAdjacentTurnBridge()
            }
        }
        if isVisibleChapter {
            emitPageLocation(pageIndex: clamped, pageText: pageText(for: resolved[clamped]))
        }
        if isComplete {
            onPaginationComplete(max(resolved.count, 1))
        }
    }

    private func updateStreamingPageRanges(_ computed: [ReaderPageRange], isComplete: Bool) {
        let resolved = computed.isEmpty ? [.empty] : computed
        let pageCount = max(resolved.count, 1)
        let clamped = min(max(currentPage, 0), resolved.count - 1)
        let shouldCompleteAdjacentTurn = shouldCompleteAdjacentTurnBridge(pageIndex: clamped)
        // Same visible-chapter rule as applyPageRanges: streaming batches for
        // a non-visible chapter refresh data only, never the selection.
        let isVisibleChapter = selectedPageID == nil || selectedPageID?.chapterID == chapterID
        runWithoutPageTurnAnimationIfNeeded(shouldCompleteAdjacentTurn) {
            markPageRangesForCurrentContent()
            pageRanges = resolved
            if totalPages != pageCount {
                totalPages = pageCount
            }
            hasAppliedPaginationPages = true
            isPaginationComplete = isComplete
            if isVisibleChapter {
                if clamped != currentPage {
                    currentPage = clamped
                }
                selectedPageID = ReaderPageID(chapterID: chapterID, pageIndex: clamped)
            }
            if shouldCompleteAdjacentTurn {
                finishAdjacentTurnBridge()
            }
        }
        if isVisibleChapter, isComplete {
            emitPageLocation(pageIndex: clamped, pageText: pageText(for: resolved[clamped]))
        }
        if isComplete {
            onPaginationComplete(max(resolved.count, 1))
            scheduleAdjacentPaginationIfPossible(force: false)
        }
    }

    private func adjacentPaginationPriorityRank(for candidate: ReaderAdjacentChapterPageCandidate) -> Int {
        if candidate.chapterIndex == chapterIndex + 1 { return 0 }
        if candidate.chapterIndex > chapterIndex { return 1 }
        if candidate.chapterIndex == chapterIndex - 1 { return 2 }
        return 3
    }

    private func scheduleAdjacentPaginationIfPossible(force: Bool) {
        guard isPaginationComplete else { return }
        let metrics = effectiveLayoutMetrics()
        let layoutSize = metrics.contentSize
        guard layoutSize.width > 0, layoutSize.height > 0 else { return }
        let candidates = adjacentPageCandidates
            .filter { !$0.displayContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { lhs, rhs in
                let lhsRank = adjacentPaginationPriorityRank(for: lhs)
                let rhsRank = adjacentPaginationPriorityRank(for: rhs)
                if lhsRank == rhsRank {
                    return lhs.chapterIndex < rhs.chapterIndex
                }
                return lhsRank < rhsRank
            }
        guard !candidates.isEmpty else {
            adjacentPaginationTask?.cancel()
            adjacentPaginationTask = nil
            adjacentPaginationSignature = ""
            return
        }
        let reservedHeight = showChapterTitle ? metrics.titleFirstPageReserve : CGFloat(0)
        let continuingReservedHeight = showChapterTitle ? metrics.titleContinuingPageReserve : CGFloat(0)
        let signatures = candidates.map { candidate in
            adjacentPaginationCacheKey(for: candidate, layoutSize: layoutSize, metrics: metrics, reservedHeight: reservedHeight)
        }
        let nextSignature = signatures.joined(separator: "\u{1e}")
        guard force || nextSignature != adjacentPaginationSignature else { return }
        adjacentPaginationSignature = nextSignature
        adjacentPaginationTask?.cancel()

        #if canImport(UIKit)
        let snapshotSize = CGSize(
            width: max(layoutSize.width, 1),
            height: max(layoutSize.height, 1)
        )
        #else
        let snapshotSize = layoutSize
        #endif
        let snapshotFontName = fontName
        let snapshotFontSize = fontSize
        let snapshotLineSpacing = lineSpacing
        let snapshotAlignment = alignment
        let snapshotBookID = bookID
        let snapshotChapterIndex = chapterIndex
        let snapshotReservedHeight = reservedHeight
        let workItems: [ReaderAdjacentPaginationWorkItem] = zip(candidates, signatures).compactMap { candidate, cacheKey in
            guard ReaderChapterPageCache.shared.cachedPageRanges(for: cacheKey) == nil else { return nil }
            return ReaderAdjacentPaginationWorkItem(
                cacheKey: cacheKey,
                bookID: candidate.bookID,
                chapterID: candidate.chapter.id,
                chapterIndex: candidate.chapterIndex,
                title: candidate.chapter.title,
                text: candidate.displayContent
            )
        }
        guard !workItems.isEmpty else { return }

        adjacentPaginationTask = Task(priority: .userInitiated) {
            try? await Task.sleep(nanoseconds: 40_000_000)
            guard !Task.isCancelled else { return }
            for item in workItems {
                guard !Task.isCancelled else { return }
                if await ReaderChapterPageCache.shared.pageRanges(for: item.cacheKey) != nil {
                    continue
                }
                let request = ReaderPaginationRequest(
                    text: item.text,
                    attributedText: nil,
                    size: snapshotSize,
                    fontName: snapshotFontName,
                    fontSize: snapshotFontSize,
                    lineSpacing: snapshotLineSpacing,
                    alignment: snapshotAlignment,
                    typography: typography,
                    firstPageReservedHeight: snapshotReservedHeight,
                    continuingPageReservedHeight: continuingReservedHeight
                )
                let result = SwiftUITextReaderEngine.shared.paginate(request: request)
                guard !Task.isCancelled, !result.pageRanges.isEmpty else { continue }
                await ReaderChapterPageCache.shared.store(
                    ReaderCachedChapterPages(
                        cacheKey: item.cacheKey,
                        bookID: item.bookID,
                        chapterID: item.chapterID,
                        chapterIndex: item.chapterIndex,
                        title: item.title,
                        pageRanges: result.pageRanges,
                        loadedAt: Date()
                    )
                )
                await MainActor.run {
                    adjacentPaginationRevision &+= 1
                }
                await ReaderChapterPageCache.shared.prune(bookID: snapshotBookID, around: snapshotChapterIndex)
            }
        }
    }

    private func adjacentPaginationCacheKey(
        for candidate: ReaderAdjacentChapterPageCandidate,
        layoutSize: CGSize,
        metrics: ReaderPageLayoutMetrics,
        reservedHeight: CGFloat
    ) -> String {
        ReaderPageLayoutSignature(
            bookID: candidate.bookID,
            chapterID: candidate.chapter.id,
            chapterIndex: candidate.chapterIndex,
            textFingerprint: ReaderContentFingerprint.make(for: candidate.displayContent),
            richTextFingerprint: "plain",
            width: Int(layoutSize.width.rounded()),
            height: Int(layoutSize.height.rounded()),
            fontName: fontName,
            fontSize: Int((fontSize * 10).rounded()),
            lineSpacing: Int((lineSpacing * 10).rounded()),
            alignment: alignment.rawValue,
            typographySignature: typography.cacheSignature + "|" + metrics.cacheSignature,
            showsChapterTitle: showChapterTitle,
            firstPageReservedHeight: Int(reservedHeight.rounded())
        ).cacheKey
    }

    private func adjacentPaginationInputs(size: CGSize) -> String {
        let candidateKey = adjacentPageCandidates.map(\.id).joined(separator: "|")
        let metrics = size.width > 1 && size.height > 1
            ? Self.layoutMetrics(
                for: size,
                horizontalPadding: horizontalPadding,
                topMargin: topMargin,
                bottomMargin: bottomMargin,
                widgetBottom: widgetBottom,
                widgetTitleLeft: widgetTitleLeft,
                widgetTitleTop: widgetTitleTop,
                typography: typography,
                fontSize: fontSize
            )
            : effectiveLayoutMetrics()
        return [
            candidateKey,
            metrics.cacheSignature,
            fontName,
            String(Int((fontSize * 10).rounded())),
            String(Int((lineSpacing * 10).rounded())),
            String(alignment.rawValue),
            typography.cacheSignature,
            showChapterTitle ? "title" : "notitle"
        ].joined(separator: "|")
    }

    private func effectiveLayoutMetrics() -> ReaderPageLayoutMetrics {
        if containerSize.width > 1, containerSize.height > 1 {
            return layoutMetrics
        }
        #if canImport(UIKit)
        let screenSize = Self.fallbackScreenSize
        return Self.layoutMetrics(
            for: CGSize(width: max(screenSize.width, 1), height: max(screenSize.height, 1)),
            horizontalPadding: horizontalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetBottom: widgetBottom,
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleTop: widgetTitleTop,
            typography: typography,
            fontSize: fontSize
        )
        #else
        return Self.layoutMetrics(
            for: CGSize(width: 390, height: 844),
            horizontalPadding: horizontalPadding,
            topMargin: topMargin,
            bottomMargin: bottomMargin,
            widgetBottom: widgetBottom,
            widgetTitleLeft: widgetTitleLeft,
            widgetTitleTop: widgetTitleTop,
            typography: typography,
            fontSize: fontSize
        )
        #endif
    }

    #if canImport(UIKit)
    private static var fallbackScreenSize: CGSize {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? scenes.flatMap(\.windows).first
        return window?.bounds.size ?? CGSize(width: 390, height: 844)
    }
    #endif

    private func syncCurrentPageText() {
        let descriptors = pageWindowDescriptors
        if let descriptor = selectedDescriptor(in: descriptors) {
            if totalPages != descriptor.pageRanges.count {
                totalPages = descriptor.pageRanges.count
            }
            emitPageSelection(descriptor)
            return
        }
        guard pageRangesBelongToCurrentContent else { return }
        guard !pageRanges.isEmpty else {
            if totalPages != 1 {
                totalPages = 1
            }
            emitPageLocation(pageIndex: 0, pageText: "")
            return
        }
        let clamped = min(max(currentPage, 0), pageRanges.count - 1)
        if clamped != currentPage {
            Task { @MainActor in
                guard currentPage != clamped else { return }
                currentPage = clamped
            }
            return
        }
        if totalPages != pageRanges.count {
            totalPages = pageRanges.count
        }
        if let pageRange = pageRanges[safe: clamped] {
            emitPageLocation(pageIndex: clamped, pageText: pageText(for: pageRange))
        }
    }

    private var pageRangesBelongToCurrentContent: Bool {
        pageRangesChapterID == chapterID
            && pageRangesTextFingerprint == ReaderContentFingerprint.make(for: text)
    }

    private var shouldKeepAdjacentTurnBridge: Bool {
        guard let adjacentTurnDescriptor else { return false }
        return adjacentTurnOffset != 0 && adjacentTurnDescriptor.chapterID == chapterID
    }

    private func shouldCompleteAdjacentTurnBridge(pageIndex: Int) -> Bool {
        guard let adjacentTurnDescriptor else { return false }
        return adjacentTurnOffset != 0
            && adjacentTurnDescriptor.chapterID == chapterID
            && adjacentTurnDescriptor.pageIndex == pageIndex
    }

    private func finishAdjacentTurnBridge() {
        adjacentTurnCommitTask?.cancel()
        adjacentTurnCommitTask = nil
        adjacentTurnDescriptor = nil
        adjacentTurnOffset = 0
    }

    private func runWithoutPageTurnAnimationIfNeeded(_ disabled: Bool, _ updates: () -> Void) {
        guard disabled else {
            updates()
            return
        }
        var transaction = Transaction()
        transaction.animation = nil
        transaction.disablesAnimations = true
        withTransaction(transaction, updates)
    }

    private func markPageRangesForCurrentContent() {
        pageRangesChapterID = chapterID
        pageRangesTextFingerprint = ReaderContentFingerprint.make(for: text)
        // 书签按内容坐标定位：把本次分页结果交给 `ReaderScreen`（它负责书签跳转与回填）。
    }

    private func utf16Offset(beforePage page: Int, in pageRanges: [ReaderPageRange]) -> Int {
        guard !pageRanges.isEmpty else { return 0 }
        let clamped = min(max(page, 0), pageRanges.count - 1)
        return pageRanges[clamped].location
    }

    private func utf16Length(in pageRanges: [ReaderPageRange]) -> Int {
        pageRanges.last?.endLocation ?? 0
    }

    private func pageIndex(containingUTF16Offset offset: Int, in pageRanges: [ReaderPageRange]) -> Int {
        guard !pageRanges.isEmpty else { return 0 }
        for (index, range) in pageRanges.enumerated() {
            if offset < range.endLocation {
                return index
            }
        }
        return max(pageRanges.count - 1, 0)
    }

    private func moveToLastPage() {
        guard !pageRanges.isEmpty else { return }
        let target = pageRanges.count - 1
        pageDirection = .forward
        selectedPageID = ReaderPageID(chapterID: chapterID, pageIndex: target)
        currentPage = target
        updateTotalPagesIfNeeded(pageRanges.count)
        emitPageLocation(pageIndex: target, pageText: pageText(for: pageRanges[target]))
        onConsumeJumpToLast()
    }

    private func updateTotalPagesIfNeeded(_ value: Int) {
        guard totalPages != value else { return }
        totalPages = value
    }

    private func emitPageLocation(pageIndex: Int, pageText: String) {
        let clampedPage = min(max(pageIndex, 0), max(pageRanges.count - 1, 0))
        if let descriptor = currentChapterPageDescriptors().first(where: { $0.pageIndex == clampedPage }) {
            emitPageSelection(descriptor)
            return
        }
        let offset = utf16Offset(beforePage: clampedPage, in: pageRanges)
        let total = max(pageRanges.count, 1)
        let location = ReaderPageLocation(
            pageIndex: clampedPage,
            totalPages: total,
            paragraphIndex: paragraphIndex(containingUTF16Offset: offset, in: text),
            textOffset: offset,
            progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: clampedPage, totalPages: total),
            screenSize: ReaderScreenSize(width: Double(containerSize.width), height: Double(containerSize.height)),
            pageText: pageText
        )
        onPageSelectionChange(
            ReaderVisiblePageSelection(
                id: ReaderPageID(chapterID: chapterID, pageIndex: clampedPage),
                bookID: bookID,
                chapterID: chapterID,
                chapterURL: chapterURL,
                chapterTitle: chapterTitle,
                chapterIndex: chapterIndex,
                sourceID: chapterSourceID,
                pageIndex: clampedPage,
                totalPages: total,
                location: location
            )
        )
    }

    private func emitPageSelection(_ descriptor: ReaderBufferedPageDescriptor) {
        let clampedPage = min(max(descriptor.pageIndex, 0), max(descriptor.pageRanges.count - 1, 0))
        let pageRange = descriptor.pageRanges[clampedPage]
        let pageText = pageText(for: pageRange, in: descriptor.text)
        let total = max(descriptor.pageRanges.count, 1)
        let location = ReaderPageLocation(
            pageIndex: clampedPage,
            totalPages: total,
            paragraphIndex: paragraphIndex(containingUTF16Offset: pageRange.location, in: descriptor.text),
            textOffset: pageRange.location,
            progressPercent: ReaderProgressUpdate.progressPercent(pageIndex: clampedPage, totalPages: total),
            screenSize: ReaderScreenSize(width: Double(containerSize.width), height: Double(containerSize.height)),
            pageText: pageText
        )
        onPageSelectionChange(
            ReaderVisiblePageSelection(
                id: descriptor.pageID,
                bookID: bookID,
                chapterID: descriptor.chapterID,
                chapterURL: descriptor.chapterURL,
                chapterTitle: descriptor.chapterTitle,
                chapterIndex: descriptor.chapterIndex,
                sourceID: descriptor.sourceID,
                pageIndex: clampedPage,
                totalPages: total,
                location: location
            )
        )
    }

    private func pageText(for pageRange: ReaderPageRange) -> String {
        pageText(for: pageRange, in: text)
    }

    private func pageText(for pageRange: ReaderPageRange, in sourceText: String) -> String {
        let source = sourceText as NSString
        let value = pageRange.text(in: source)
        if !value.isEmpty {
            return value
        }
        return String(sourceText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(260))
    }

    private func paragraphIndex(containingUTF16Offset offset: Int, in text: String) -> Int {
        let content = text as NSString
        let clamped = min(max(offset, 0), content.length)
        guard clamped > 0 else { return 0 }
        let prefix = content.substring(to: clamped)
        return max(prefix.components(separatedBy: .newlines).count - 1, 0)
    }

    private func updatePaginationIndicator(isActive: Bool) {
        paginationIndicatorTask?.cancel()
        paginationIndicatorTask = nil
        guard isActive else {
            showPaginationIndicator = false
            return
        }
        showPaginationIndicator = false
        paginationIndicatorTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, isPaginating else { return }
            showPaginationIndicator = true
        }
    }
}

private enum PageDirection {
    case forward
    case backward

    var insertionEdge: Edge {
        switch self {
        case .forward:
            return .trailing
        case .backward:
            return .leading
        }
    }

    var removalEdge: Edge {
        switch self {
        case .forward:
            return .leading
        case .backward:
            return .trailing
        }
    }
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

/// 「上次听到」和「现在读到」位置不同的选择项。
struct ReadAloudPositionChoice: Identifiable, Equatable {
    let id = UUID()
    let resume: ReadAloudProgressEntry
    let listenTitle: String
    let readingTitle: String
    var resumesPausedSession = false
}

/// “从哪里开始听？”：听书记录和阅读位置不同时让用户选。
/// 居中的卡片加遮罩，不再用系统动作面板，避免压在听书面板和工具栏上。
struct ReadAloudPositionChoiceCard: View {
    let choice: ReadAloudPositionChoice
    let onResume: () -> Void
    let onFromReading: () -> Void
    let onCancel: () -> Void
    @State private var rememberChoice = false
    @AppStorage(ReadAloudPositionPreference.defaultsKey) private var positionPreference = ReadAloudPositionPreference.ask

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture(perform: onCancel)

            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    Text("从哪里开始听？")
                        .appChromeFont(size: 17, weight: .semibold)
                    Text("听书进度和当前阅读位置不同")
                        .appChromeFont(size: 13)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 20)
                .padding(.bottom, 14)

                row(
                    icon: "headphones",
                    title: "继续上次听到的",
                    subtitle: choice.listenTitle,
                    identifier: "reader.speech.choice.resume",
                    action: {
                        if rememberChoice { positionPreference = .lastListened }
                        onResume()
                    }
                )
                Divider().padding(.leading, 56)
                row(
                    icon: "book",
                    title: "从现在读到的开始",
                    subtitle: choice.readingTitle,
                    identifier: "reader.speech.choice.reading",
                    action: {
                        if rememberChoice { positionPreference = .currentReading }
                        onFromReading()
                    }
                )
                Divider()
                Toggle("记住此选择", isOn: $rememberChoice)
                    .appChromeFont(size: 14)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("reader.speech.choice.remember")
                Divider()
                Button(action: onCancel) {
                    Text("取消")
                        .appChromeFont(size: 16)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("reader.speech.choice.cancel")
            }
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(.systemBackground))
            )
            .padding(.horizontal, 32)
            .frame(maxWidth: 420)
        }
    }

    private func row(icon: String, title: String, subtitle: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .appChromeFont(size: 20)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .appChromeFont(size: 16, weight: .medium)
                    Text(subtitle)
                        .appChromeFont(size: 13)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }
}

/// 胶囊里图标和文字之间只留 4pt，比默认的 Label 紧凑。
private struct CompactSpeechLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.font(.system(size: 12, weight: .medium))
            configuration.title
        }
    }
}
