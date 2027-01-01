//
//  ComicReaderView.swift
//  mtsk
//
//  PR-4/PR-8：漫画阅读页面（统一阅读器外壳 + UIKit 内容引擎）。
//  外壳接入统一阅读器：ReaderTopBar / ReaderBottomControls / ReaderPanelShell /
//  ReaderPanelTransitionState / ReaderCapabilities，顶栏、底栏与面板随纸墨、经典皮肤统一切换。
//  菜单显示时不盖拦截层：轻点与滑动直接落到内容引擎，滑动会先收起菜单再照常翻页 / 滚动；
//  工具栏收起时由漫画四向手势（comic.swipeGesture.*）驱动自定义动作。
//  漫画独有功能全部保留：
//  - 翻页方式（滚动／平移／卡片）与反转方向开关的「翻页」底栏入口
//  - 底栏「缓存」面板：10 章 / 50 章 / 全本漫画批量离线缓存与失败重试
//  - 右下角进度浮标：章节标题 + 页进度（+ 全书百分比）
//  - 漫画阅读设置：四向手势、边读边自动缓存、进度信息、漫画背景、滚动
//  - 「更多」：加入书架、刷新当前章、批量缓存入口；换源由调用方经 onRequestSourceSwitch 接入。
//

import SwiftUI
import UIKit

enum ComicCachePreset: Equatable, Sendable {
    case next(Int)
    case wholeBook
}

struct ComicBatchCacheState {
    var isRunning: Bool = false
    var progress: ReaderChapterCacheProgress? = nil
    var detailText: String? = nil
    var preparationError: String? = nil
    var report: ReaderChapterCacheReport? = nil
}

/// 漫画阅读器外壳的宿主定制项；默认值保持在线漫画行为。
struct ComicReaderCustomization {
    var capabilities: ReaderCapabilities = .comic
    /// 是否提供「刷新当前章」（本地 PDF 没有在线章节可刷新）。
    var allowsChapterRefresh = true
    /// 是否提供超分档位（本地 PDF 按视口现渲染，无需超分）。
    var allowsUpscaleOption = true
    /// 四向手势支持集与可选动作；在线漫画含换源，本地 PDF 不含。
    var swipeSupportedActions: Set<ReaderSwipeGestureAction> = ReaderSwipeGestureConfiguration.comicOnlineSupportedActions
    var swipeAvailableActions: [ReaderSwipeGestureAction] = ComicReaderSettings.onlineSwipeActions
    /// 是否展示「边读边自动缓存」开关（本地页面来源不走网络缓存）。
    var showsPrefetchingToggle = true
    /// 底栏进度条两端按页翻页（本地单章读物如 PDF），而不是上一章/下一章。
    var pageStepping = false
}

@MainActor struct ComicReaderView: View {
    @StateObject var viewModel: ComicReaderViewModel
    @ObservedObject var settings: ComicReaderSettings
    /// 动效与文字阅读器统一（AppMotion.panel + ReduceMotion 降级）。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var inheritedColorScheme
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme
    @Environment(\.appRootColorScheme) private var appRootColorScheme
    @Environment(\.scenePhase) private var scenePhase

    /// 书名（参考顶栏标题）。
    let bookTitle: String
    /// 会话书源身份（E2E 核对换源后 session 真的换了；仅测试读取）。
    let sessionSourceID: String

    /// 与小说 barsHidden=true 一致：进书默认不展示工具栏，点按正文中央显示。
    @State private var isChromeVisible = false
    @State private var didRequestReaderExit = false
    @State private var swipeGestureFeedback = ReaderSwipeGestureFeedbackState()
    /// 底部面板（翻页方式／缓存／漫画阅读／更多）统一走阅读器的三段状态机与面板外壳，
    /// 面板锚定在底栏工具栏上方，不遮挡底部菜单项。
    @State private var panelState = ReaderPanelTransitionState<ComicPanel>()
    @State private var panelNavigation = ReaderPanelNavigation<ComicPanel>()
    @State private var panelContentDirection = ReaderPanelNavigation<ComicPanel>.Direction.replace
    /// 漫画阅读设置面板的分页：主面板与三个二级页，二级页的返回标题栏画在面板外壳上。
    @State private var settingsPage: ComicSettingsPage = .main
    /// 与文字阅读器共用的亮度控制器：漫画阅读同样支持亮度调节与跟随系统。
    @StateObject private var brightnessController = ReaderBrightnessController()
    /// 与在线 / 本地阅读器共用同一份阅读偏好（常亮、隐藏小横条等底部沉浸开关）。
    @StateObject private var readerPreferences = ReaderPreferencesStore()
    @AppStorage(ReaderTimedKeepScreenOn.storageKey) private var keepScreenOnMinutes = 0
    @State private var isAddingToBookshelf = false
    @State private var bookshelfSaveError: String?
    @State private var bookshelfToast: String?
    @State private var confirmsWholeBookCache = false
    @State private var showsCacheFailures = false
    /// 底栏与「更多」的条目配置：与文字阅读器的「自定义菜单」同一套语义。
    @AppStorage(ComicMenuConfiguration.storageKey) private var storedMenuConfiguration = ""
    @State private var menuConfiguration: ComicMenuConfiguration = .default
    @State private var showsMenuManager = false
    /// 横屏阅读：只在本次阅读会话里有效，退出阅读器恢复竖屏。
    @State private var isLandscapeLocked = false

    /// 批量缓存控制器（由叶子子视图按需订阅，避免 0.4s 进度刷新触发整棵阅读页与滚动引擎重求值）。
    var batchCache: ComicBatchCacheController?
    /// 全屏目录覆层展示期间阻止正文手势，交由 `ReaderCatalogSwipeDismissContainer` 处理右滑回正文。
    var isCatalogPresented: Bool
    /// 宿主定制项：能力配置、更多面板操作、手势集等；默认保持在线漫画行为。
    var customization: ComicReaderCustomization

    var onOpenCatalog: (() -> Void)?
    var onRequestBatchCache: ((ComicCachePreset) -> Void)?
    var onRequestCancelBatchCache: (() -> Void)?
    var onRequestRetryBatchCache: (([ReaderChapterCacheRequest]) -> Void)?
    var onRequestSourceSwitch: (() -> Void)?
    /// 是否已在书架；nil 回调表示调用方不支持加入书架（例如本地漫画）。
    var isInBookshelf: Bool
    var onAddToBookshelf: (() async throws -> Void)?
    var onRequestAuthLogin: ((SourceAccessFailure, String) -> Void)?
    var onDismiss: (() -> Void)?

    init(
        viewModel: ComicReaderViewModel,
        settings: ComicReaderSettings,
        bookTitle: String,
        sessionSourceID: String = "",
        batchCache: ComicBatchCacheController? = nil,
        isCatalogPresented: Bool = false,
        customization: ComicReaderCustomization = ComicReaderCustomization(),
        onOpenCatalog: (() -> Void)? = nil,
        onRequestBatchCache: ((ComicCachePreset) -> Void)? = nil,
        onRequestCancelBatchCache: (() -> Void)? = nil,
        onRequestRetryBatchCache: (([ReaderChapterCacheRequest]) -> Void)? = nil,
        onRequestSourceSwitch: (() -> Void)? = nil,
        isInBookshelf: Bool = true,
        onAddToBookshelf: (() async throws -> Void)? = nil,
        onRequestAuthLogin: ((SourceAccessFailure, String) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: viewModel)
        _settings = ObservedObject(wrappedValue: settings)
        self.bookTitle = bookTitle
        self.sessionSourceID = sessionSourceID
        self.batchCache = batchCache
        self.isCatalogPresented = isCatalogPresented
        self.customization = customization
        self.onOpenCatalog = onOpenCatalog
        self.onRequestBatchCache = onRequestBatchCache
        self.onRequestCancelBatchCache = onRequestCancelBatchCache
        self.onRequestRetryBatchCache = onRequestRetryBatchCache
        self.onRequestSourceSwitch = onRequestSourceSwitch
        self.isInBookshelf = isInBookshelf
        self.onAddToBookshelf = onAddToBookshelf
        self.onRequestAuthLogin = onRequestAuthLogin
        self.onDismiss = onDismiss
    }

    @State private var viewportSafeAreaInsets = EdgeInsets()

    /// 漫画阅读器底部面板：翻页方式、缓存、漫画阅读设置、更多。
    private enum ComicPanel: String, Identifiable {
        case pageTurn
        case spread
        case upscale
        case cache
        case settings
        case more

        var id: String { rawValue }

        var title: String {
            switch self {
            case .pageTurn: return "翻页方式"
            case .spread: return "双页阅读"
            case .upscale: return "超分"
            case .cache: return "缓存"
            case .settings: return "漫画阅读"
            case .more: return "更多"
            }
        }
    }

    /// 漫画能力配置：与统一外壳共用入口过滤（目录、翻页、缓存、设置、换源）；本地 PDF 由宿主定制关闭缓存与换源。
    private var capabilities: ReaderCapabilities { customization.capabilities }

    /// 当前宿主支持哪些菜单条目：格式能力、翻页方式与书架状态共同决定，不可用的条目不进场。
    private var menuAvailability: ComicMenuAvailability {
        ComicMenuAvailability(
            showsPageTurn: capabilities.showsPageTurnMenu,
            showsCache: capabilities.showsChapterCache,
            showsSourceSwitch: capabilities.showsSourceSwitch,
            showsDownload: capabilities.showsChapterCache,
            showsSpreads: !settings.pageTurn.isScroll,
            showsUpscale: customization.allowsUpscaleOption && !ComicUpscaleModelSpec.bundled().isEmpty,
            showsBookshelf: onAddToBookshelf != nil && !isInBookshelf,
            showsRefresh: customization.allowsChapterRefresh,
            showsBatchCache: capabilities.showsChapterCache
        )
    }

    private var bottomMenuItems: [ComicMenuItem] {
        menuConfiguration.enabledBottomItems.filter(menuAvailability.allows)
    }

    private var moreMenuItems: [ComicMenuItem] {
        menuConfiguration.enabledMoreItems.filter(menuAvailability.allows)
    }

    /// 「更多」面板是否还有条目：没有就不画顶栏入口。
    private var hasMoreEntries: Bool { !moreMenuItems.isEmpty }

    private var activePanel: ComicPanel? { panelState.active }
    private var renderedPanel: ComicPanel? { panelState.rendered }
    private var isRenderedPanelVisible: Bool { panelState.isVisible }
    private var readerChromeAnimation: Animation { ReaderChromePolicy.animation(reduceMotion: reduceMotion) }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            // 漫画正文铺满整个屏幕：引擎视图与顶底栏一样整体忽略安全区，
            // 否则刘海/状态栏和底部横条两条区域只剩背景色，看起来上下都有遮挡。
            engineView
                .ignoresSafeArea()
            if viewModel.currentManifest == nil, !viewModel.isLoadingChapter,
               let error = viewModel.chapterErrorMessage {
                let authFailure = viewModel.accessFailure?.kind == .authentication ? viewModel.accessFailure : nil
                AppPageStateView(
                    kind: .error,
                    title: "漫画章节加载失败",
                    message: error,
                    actionTitle: "重试",
                    action: {
                        Task { _ = await viewModel.retryCurrentChapter() }
                    },
                    secondaryActionTitle: (authFailure != nil && onRequestAuthLogin != nil) ? "登录后重试" : nil,
                    secondaryAction: authFailure.flatMap { failure in
                        onRequestAuthLogin.map { handler in { handler(failure, error) } }
                    }
                )
                .padding(.horizontal, AppSpacing.standard)
            }
            chromeBars
                .zIndex(20)
            progressBadge
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                // 与 chromeBars 用同一套屏底坐标：底边距从屏幕物理底边起算。
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
            if let bookshelfToast {
                Text(bookshelfToast)
                    .appFont(size: 14)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.black.opacity(0.75)))
                    .transition(.opacity)
                    .allowsHitTesting(false)
                    .zIndex(40)
            }
            let showsPanelBackdrop = renderedPanel != nil
            Group {
                if showsPanelBackdrop {
                    ReaderDimmedBackdrop(
                        isVisible: isRenderedPanelVisible,
                        opacity: 0.25,
                        onTap: closeActivePanel
                    )
                }
            }
            .animation(readerChromeAnimation, value: showsPanelBackdrop && isRenderedPanelVisible)
            .zIndex(7)

            if let renderedPanel {
                panelShell(for: renderedPanel)
                    .environment(\.colorScheme, panelColorScheme)
                    .zIndex(8)
            }

            ReaderSwipeGestureHintOverlay(
                hint: swipeGestureFeedback.hint,
                context: ReaderSwipeActionContext(
                    isDarkMode: readerChromeColorScheme == .dark,
                    isMenuVisible: isChromeVisible
                ),
                topInset: comicSafeAreaTopInset,
                isDarkTheme: readerChromeColorScheme == .dark,
                onThresholdHaptic: {
                    swipeGestureFeedback.recordThresholdHaptic()
                }
            )
            .zIndex(45)
        }
        .modifier(ReaderSafeAreaObserver(insets: $viewportSafeAreaInsets, hasMeasured: .constant(true)))
        .readerSystemStatusBar(
            isExiting: didRequestReaderExit,
            followsSystemAppearance: samplesSystemAppearance,
            menuVisible: isChromeVisible || activePanel != nil,
            backgroundColor: ReadingChromeStyle.background,
            resolvedColorScheme: readerChromeColorScheme
        )
        .environment(\.colorScheme, readerChromeColorScheme)
        .readerPersistentOverlaysHidden(readerPreferences.autoHideHomeIndicator && !isChromeVisible)
        .readerKeepScreenOn(readerPreferences.keepScreenOn, minutes: keepScreenOnMinutes)
        // 先收成容器：不然外层标识会盖掉子视图自己的（进度浮标被改名成 comic.session.*）。
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(
            sessionSourceID.isEmpty ? "comic.session" : "comic.session.\(sessionSourceID)"
        )
        .hidesNavigationBarCompat(allowsBackGesture: false)
        .sheet(isPresented: $confirmsWholeBookCache) {
            ReaderActionChoiceSheet(
                title: "缓存全本漫画",
                message: "将缓存本书全部 \(viewModel.chapterCount) 章图片供离线阅读，已缓存完成的章节会自动跳过。",
                options: [
                    ReaderActionChoiceOption(
                        id: "startComicWholeBookCache",
                        title: "开始缓存",
                        systemImage: "arrow.down.circle",
                        action: {
                            confirmsWholeBookCache = false
                            onRequestBatchCache?(.wholeBook)
                        }
                    )
                ],
                onCancel: { confirmsWholeBookCache = false }
            )
            .preferredColorScheme(panelColorScheme)
        }
        .sheet(isPresented: $showsCacheFailures) {
            if let failures = batchCache?.state.report?.failures {
                ReaderChapterCacheFailuresSheet(failures: failures)
                    .preferredColorScheme(panelColorScheme)
            }
        }
        .sheet(isPresented: $showsMenuManager) {
            ComicMenuManagementSheet()
                .preferredColorScheme(panelColorScheme)
        }
        .alert("加入书架失败", isPresented: Binding(
            get: { bookshelfSaveError != nil },
            set: { if !$0 { bookshelfSaveError = nil } }
        )) {
            Button("知道了", role: .cancel) { bookshelfSaveError = nil }
        } message: { Text(bookshelfSaveError ?? "请稍后重试。") }
        .modifier(ComicChangeModifier(value: viewModel.mode) {
            viewModel.programmaticNavigationTarget = ComicNavigationTarget(
                chapterIndex: viewModel.currentChapterIndex,
                pageIndex: viewModel.currentPageIndex,
                progressInPage: viewModel.progressInPage
            )
        })
        .modifier(ComicChangeModifier(value: settings.pageTurn) {
            syncPageTurn()
        })
        .onAppear {
            didRequestReaderExit = false
            menuConfiguration = ComicMenuConfiguration.decoded(from: storedMenuConfiguration)
            syncPageTurn()
            brightnessController.activate()
            viewModel.scheduleReadAhead()
            if isLandscapeLocked { AppOrientationLock.request(landscape: true) }
        }
        .onDisappear {
            swipeGestureFeedback.updateHint(nil)
            brightnessController.deactivate()
            viewModel.cancelImagePrefetch()
            if isLandscapeLocked {
                isLandscapeLocked = false
                AppOrientationLock.request(landscape: false)
            }
        }
        .onChangeCompat(of: storedMenuConfiguration) { newValue in
            let decoded = ComicMenuConfiguration.decoded(from: newValue)
            if decoded != menuConfiguration { menuConfiguration = decoded }
        }
        .modifier(ComicChangeModifier(value: scenePhase) {
            brightnessController.handleScenePhaseChange(scenePhase)
        })
        .modifier(ComicChangeModifier(value: settings.prefetchingEnabled) {
            viewModel.scheduleReadAhead()
        })
    }

    // MARK: - 内容引擎

    /// 真实设备明暗：由阅读器宿主探针提供，独立于状态栏对外框的强制明暗。
    private var deviceColorScheme: ColorScheme {
        readerSystemColorScheme ?? inheritedColorScheme
    }

    /// 漫画外框明暗：经典皮肤固定深色；其余主题跟随 App 外观，App 跟随系统时随真实设备切换。
    private var readerChromeColorScheme: ColorScheme {
        AppSkinBehavior.active.comicForcesDarkScheme ? .dark : (appRootColorScheme ?? deviceColorScheme)
    }

    /// 自适应主题需要探针驱动外框跟随；固定外框时，仅「漫画背景」选择跟随系统才需要采样。
    private var samplesSystemAppearance: Bool {
        appRootColorScheme == nil || settings.comicBackground == .system
    }

    /// 反转方向开关仅对平移与卡片生效。
    private var reversesPageTurnDirection: Bool {
        settings.pageTurn.supportsDirectionReversal && settings.reversePageTurnDirection
    }

    @ViewBuilder
    private var engineView: some View {
        if settings.pageTurn.isScroll {
            ComicScrollBridgeView(
                session: viewModel,
                settings: settings,
                isChromeVisible: $isChromeVisible,
                comicBackgroundSystemIsDark: deviceColorScheme == .dark,
                statusProbeBottomInset: statusProbeBottomInset,
                allowsCustomSwipeGestures: allowsCustomComicSwipeGestures,
                supportedCustomSwipeActions: customization.swipeSupportedActions,
                onTapCenter: { toggleChrome() },
                onSwipeWhileChromeVisible: hideChrome,
                onRequestChapter: { index in Task { await viewModel.loadScrollChapter(index) } },
                onSwipeHintChange: updateSwipeGestureHint,
                onCustomSwipeGesture: handleCustomSwipeGesture
            )
            .id("comic-scroll-engine")
        } else {
            ComicPageBridgeView(
                session: viewModel,
                isChromeVisible: $isChromeVisible,
                isRightToLeft: reversesPageTurnDirection,
                isCardMode: settings.pageTurn.isCard,
                spreadMode: settings.spreadMode,
                spreadAlignsChapterFirstPage: settings.spreadAlignsChapterFirstPage,
                viewportInsets: viewportSafeAreaInsets,
                comicBackground: settings.comicBackground,
                comicBackgroundSystemIsDark: deviceColorScheme == .dark,
                statusProbeBottomInset: statusProbeBottomInset,
                allowsCustomSwipeGestures: allowsCustomComicSwipeGestures,
                supportedCustomSwipeActions: customization.swipeSupportedActions,
                onTapCenter: { toggleChrome() },
                onSwipeWhileChromeVisible: hideChrome,
                onSwipeHintChange: updateSwipeGestureHint,
                onCustomSwipeGesture: handleCustomSwipeGesture
            )
            // 翻页方式与反转方向属于引擎装配参数，切换后重建引擎才能生效。
            .id("comic-page-engine-\(settings.pageTurn.rawValue)-\(reversesPageTurnDirection)")
        }
    }

    /// 翻页方式只决定渲染与落盘的滚动/单页语义；切换后把当前位置交给新引擎。
    private func syncPageTurn() {
        viewModel.mode = settings.pageTurn.readingMode
        viewModel.programmaticNavigationTarget = ComicNavigationTarget(
            chapterIndex: viewModel.currentChapterIndex,
            pageIndex: viewModel.currentPageIndex,
            progressInPage: viewModel.progressInPage
        )
    }

    // MARK: - 统一壳子：顶栏 / 底栏 / 面板

    /// chrome 常深色（经典皮肤）；纸墨皮肤随阅读器明暗走统一色板。
    private static var chromeBackground: Color { ReadingChromeStyle.background }

    /// 选中态与文字阅读器强调色同源（香色红 / 朱砂）。
    private static var accent: Color { ReadingChromeStyle.accent }

    /// 统一壳子的顶栏与底栏：常驻并按沉浸状态整体滑出 / 滑入，
    /// 底部控件随工具栏一起下沉收起（与在线 / 本地阅读器的 chrome 动效一致）。
    private var chromeBars: some View {
        let topHeight = comicSafeAreaTopInset + ReadingChromeStyle.topBarHeight
        // 隐藏位移固定预留 24pt 状态行余量，避免底栏整体（含 ReaderBottomControls）订阅缓存进度。
        let bottomHiddenOffset = bottomChromeHeight(hasBatchCacheStatus: true)
        return ZStack {
            topOverlay
                .readerChromeBarVisibility(isChromeVisible, hiddenOffset: -topHeight, reduceMotion: reduceMotion, animation: readerChromeAnimation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            bottomOverlay
                .readerChromeBarVisibility(
                    isChromeVisible,
                    hiddenOffset: bottomHiddenOffset,
                    reduceMotion: reduceMotion,
                    animation: readerChromeAnimation
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .ignoresSafeArea()
    }

    /// 底栏上方是否有下载 / 加载 / 错误状态行。
    private func hasDownloadStatusLine(hasBatchCacheStatus: Bool) -> Bool {
        hasBatchCacheStatus || viewModel.isLoadingChapter || viewModel.chapterErrorMessage != nil
    }

    /// 状态行文字所在高度（自屏幕底边起算）：工具栏 + 进度行 + 状态行自身的一半。
    /// 引擎在这一点上采样页面纸色，决定浮层文字该用亮字还是暗字。
    private var statusProbeBottomInset: CGFloat {
        comicSafeAreaBottomInset + ReaderBottomBarLayout().height + 12
    }

    /// 状态行没有底色，文字跟着底下的页面走：浅色纸页用暗字，深色页用亮字。
    private var downloadStatusColor: Color {
        viewModel.statusTextIsLight ? Color(white: 0.96) : Color(white: 0.08)
    }

    /// 整块底栏高度（可选状态行 + 进度行 + 工具栏 + 底部安全区）：
    /// 进度浮标与底栏隐藏位移共用，保证浮标落在状态行与工具栏上方且同步退场。
    private func bottomChromeHeight(hasBatchCacheStatus: Bool) -> CGFloat {
        let layout = ReaderBottomBarLayout()
        return comicSafeAreaBottomInset + layout.height + (hasDownloadStatusLine(hasBatchCacheStatus: hasBatchCacheStatus) ? 24 : 0)
    }

    @ViewBuilder
    private var topOverlay: some View {
        let isInk = AppSkinLayout.active.readerBars.isInk
        let bar = ReaderTopBar(
            style: isInk ? .ink : .classic,
            bookTitle: bookTitle,
            isBookmarked: false,
            showsBookmark: capabilities.showsBookmarks,
            showsMore: hasMoreEntries,
            chapterAccessibilityValue: viewModel.currentManifest?.title ?? "",
            horizontalInsets: viewportSafeAreaInsets,
            titleAccessibilityIdentifier: "comic.title",
            backAccessibilityIdentifier: "comic.back.button",
            moreAccessibilityIdentifier: "comic.more.button",
            onBack: exitReader,
            onBookmark: {},
            onMore: { openPanel(.more) }
        )
        .padding(.top, comicSafeAreaTopInset)
        .frame(height: comicSafeAreaTopInset + ReadingChromeStyle.topBarHeight, alignment: .bottom)
        .readerHeaderPullDown(isEnabled: isChromeVisible && canHandleChromeExitSwipe) {
            exitReader()
        }
        if isInk {
            bar
                .background(InkChrome.paperBar.ignoresSafeArea(edges: .top))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(InkReader.hairline).frame(height: 0.5)
                }
        } else {
            bar
                .background(Self.chromeBackground.ignoresSafeArea(edges: .top))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.black.opacity(0.55)).frame(height: 1)
                }
        }
    }

    private var bottomOverlay: some View {
        let layout = ReaderBottomBarLayout()
        return VStack(spacing: 0) {
            // 状态行只画文字：不再铺整行底色，缓存进度/完成提示浮在页面上，
            // 不要额外一条与工具栏同色的带子。
            Group { downloadStatusLine }
                .frame(maxWidth: .infinity)
            ReaderBottomControls(
                layout: layout,
                stepper: readerChapterStepper,
                items: bottomBarItems,
                animation: readerChromeAnimation,
                showsProgress: !panelState.retractsProgressRow
            )
        }
        .padding(.leading, viewportSafeAreaInsets.leading)
        .padding(.trailing, viewportSafeAreaInsets.trailing)
        .padding(.bottom, comicSafeAreaBottomInset)
        .readerBottomBarBackground(layout, safeBottomInset: comicSafeAreaBottomInset)
    }

    private var readerChapterStepper: ReaderBottomChapterStepper {
        let totalPages = viewModel.currentManifest?.pages.count ?? 0
        let current = viewModel.currentPageIndex
        func jumpToPage(_ page: Int) {
            guard totalPages > 0, (0..<totalPages).contains(page) else { return }
            let chapter = viewModel.currentChapterIndex
            Task { _ = await viewModel.moveToChapter(chapter, page: page) }
        }
        // 本地单章读物（PDF）：整本一章，进度条两端按页翻页，不用上一章/下一章。
        let stepsByPage = customization.pageStepping
        return ReaderBottomChapterStepper(
            canGoPrevious: stepsByPage ? current > 0 : (viewModel.chapterPosition ?? 0) > 0,
            canGoNext: stepsByPage ? current + 1 < totalPages : !viewModel.isLastChapter(viewModel.currentChapterIndex),
            progress: ReaderPaginationController.progress(
                currentPage: current,
                totalPages: totalPages
            ),
            currentPage: current,
            totalPages: totalPages,
            onPrevious: {
                if stepsByPage { jumpToPage(current - 1) } else { Task { await viewModel.previousChapter() } }
            },
            onNext: {
                if stepsByPage { jumpToPage(current + 1) } else { Task { await viewModel.nextChapter() } }
            },
            onScrub: { value in
                guard let page = ReaderPaginationController.pageIndex(forProgress: value, totalPages: totalPages) else { return }
                jumpToPage(page)
            },
            previousTitle: stepsByPage ? "上一页" : "上一章",
            nextTitle: stepsByPage ? "下一页" : "下一章"
        )
    }

    /// 底栏条目由「自定义菜单」的配置决定：启用、顺序、显隐都跟着走。
    private var bottomBarItems: [ReaderBottomBar.Item] {
        bottomMenuItems.map { item in
            ReaderBottomBar.Item(
                id: item.rawValue,
                title: item.title,
                text: item.inkText,
                assetName: item.assetName,
                selectedAssetName: item.selectedAssetName,
                systemImage: item.assetName.isEmpty ? item.systemImage : nil,
                isSelected: isBottomItemSelected(item),
                accessibilityID: "comic.tab.\(item.rawValue)",
                action: { triggerMenu(item) }
            )
        }
    }

    private func isBottomItemSelected(_ item: ComicMenuItem) -> Bool {
        switch item {
        case .pageTurn: return activePanel == .pageTurn
        case .cache: return activePanel == .cache
        case .settings: return activePanel == .settings
        default: return false
        }
    }

    /// 经典皮肤下漫画 chrome 恒为深色（comicForcesDarkScheme）；其余主题随 App 外观与真实设备明暗切换。
    private var panelColorScheme: ColorScheme {
        readerChromeColorScheme
    }

    private func panelShell(for panel: ComicPanel) -> some View {
        let layout = ReaderBottomBarLayout()
        let isSettingsSubpage = panel == .settings && settingsPage != .main
        // 二级页的返回按钮画在面板外壳标题栏上，主面板不传。
        let backTitle: String? = isSettingsSubpage ? "设置" : nil
        let backAction: (() -> Void)? = isSettingsSubpage ? { navigateSettings(to: .main) } : nil
        return ReaderPanelShell(
            title: panel == .settings ? settingsPage.title : panel.title,
            backTitle: backTitle,
            onBack: backAction,
            onClose: { closeActivePanel() },
            idealContentHeight: idealContentHeight(for: panel),
            // 设置面板按各页实际内容收束高度：主面板与三个二级页各自贴底，留白只在内容里。
            fitsContentHeight: panel == .settings,
            isVisible: isRenderedPanelVisible,
            reduceMotion: reduceMotion,
            horizontalInsets: viewportSafeAreaInsets,
            safeBottomInset: comicSafeAreaBottomInset,
            toolbarHeight: layout.panelAnchorHeight,
            bottomOffset: layout.panelAnchorHeight + comicSafeAreaBottomInset,
            cardAccessibilityIdentifier: "comic.panel.\(panel.rawValue)",
            contentAccessibilityIdentifier: "comic.panel.content"
        ) {
            panelContent(panel)
                .id(panelContentID(for: panel))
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

    @ViewBuilder
    private func panelContent(_ panel: ComicPanel) -> some View {
        switch panel {
        case .pageTurn:
            pageTurnPanelContent
        case .spread:
            spreadPanelContent
        case .upscale:
            upscalePanelContent
        case .cache:
            cachePanelContent
        case .settings:
            ComicReaderSettingsPanel(
                settings: settings,
                page: settingsPage,
                onNavigate: { navigateSettings(to: $0) },
                chapterPreviewText: viewModel.progressText(),
                showsBrightnessControl: true,
                brightness: brightnessController.displayedBrightness,
                followsSystemBrightness: brightnessController.followsSystemBrightness,
                onBrightnessChange: { brightnessController.setManualBrightness($0) },
                onFollowsSystemBrightnessChange: { brightnessController.setFollowsSystemBrightness($0) },
                swipeAvailableActions: customization.swipeAvailableActions,
                swipeSupportedActions: customization.swipeSupportedActions,
                showsPrefetchingToggle: customization.showsPrefetchingToggle,
            )
        case .more:
            morePanelContent
        }
    }

    /// 面板内容区理想高度（不含 44pt 标题栏）；外壳会按容器可用高度截断并内部滚动。
    private func idealContentHeight(for panel: ComicPanel) -> CGFloat {
        switch panel {
        case .pageTurn:
            // 翻页方式各行 + 反转方向；双页与超分已搬到「更多」面板，这里不再占高。
            return CGFloat(ComicPageTurnMode.allCases.count) * 46 + 16 + 46
        case .spread:
            // 两行开关：双页阅读与封面对齐，各带一行说明。
            return 140
        case .upscale:
            // 标题与档位说明 + 三档分段控件。
            return 120
        case .cache:
            return 164
        case .settings:
            // 仅作实测前与出场过渡的兜底：真正高度由 fitsContentHeight 按各页内容分配。
            return 420
        case .more:
            let rows = moreMenuItems.count
            let subtitles = moreMenuItems.filter { moreSubtitle(for: $0) != nil }.count
            return CGFloat(max(rows, 1)) * 46 + CGFloat(subtitles) * 16 + 16
        }
    }

    private var cachePanelContent: some View {
        let presets: [ReaderChapterCachePanel.Preset] = [
            .init(id: "10", title: String(localized: "10 章"), accessibilityIdentifier: "comic.cache.10") {
                onRequestBatchCache?(.next(10))
            },
            .init(id: "50", title: String(localized: "50 章"), accessibilityIdentifier: "comic.cache.50") {
                onRequestBatchCache?(.next(50))
            },
            .init(id: "all", title: String(localized: "全本漫画"), accessibilityIdentifier: "comic.cache.all") {
                confirmsWholeBookCache = true
            }
        ]
        return observingBatchCache { state, _ in
            ReaderChapterCachePanel(
                presets: presets,
                isRunning: state.isRunning,
                progress: state.progress,
                detailStatusText: state.detailText,
                preparationError: state.preparationError,
                report: state.report,
                preparingText: "正在准备缓存…",
                progressAccessibilityIdentifier: "comic.cache.progress",
                onStop: { onRequestCancelBatchCache?() },
                onShowFailures: { showsCacheFailures = true },
                onRetry: { requests in onRequestRetryBatchCache?(requests) }
            )
        }
    }

    /// 翻页方式（漫画独有）：与「设置」共用底栏上方的统一面板外壳和开合动效，
    /// 选中后由 `settings.pageTurn` 触发引擎重建，并自动收起面板。
    private var pageTurnPanelContent: some View {
        let modes = ComicPageTurnMode.allCases
        return VStack(spacing: 0) {
            ForEach(modes, id: \.self) { mode in
                if mode != modes.first {
                    ReaderSettingsDivider()
                }
                pageTurnOptionRow(mode)
            }
            ReaderSettingsDivider()
            ComicReversePageTurnRow(settings: settings)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
    }

    /// 双页阅读：「更多」里的独立入口，选择器与说明沿用原有控件。
    private var spreadPanelContent: some View {
        ComicSpreadPicker(isEnabled: $settings.isSpreadEnabled,
                          alignsChapterFirstPage: $settings.spreadAlignsChapterFirstPage)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(ReaderSettingsStyle.panelBackground)
    }

    /// 超分：「更多」里的独立入口；模型没打进包时该条目根本不进场，不会打开空面板。
    private var upscalePanelContent: some View {
        ComicUpscalePicker(selection: $settings.upscaleMode,
                           modelID: $settings.upscaleModelID,
                           models: settings.availableUpscaleModels)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(ReaderSettingsStyle.panelBackground)
    }

    private func pageTurnOptionRow(_ mode: ComicPageTurnMode) -> some View {
        let isSelected = settings.pageTurn == mode
        return Button {
            if !isSelected {
                settings.pageTurn = mode
            }
            closeActivePanel()
        } label: {
            HStack(spacing: 12) {
                Text(mode.title)
                    .appChromeFont(size: 15, weight: isSelected ? .semibold : .medium)
                    .foregroundStyle(isSelected ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.9))
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark")
                        .appChromeFont(size: 15, weight: .semibold)
                        .foregroundStyle(ReaderSettingsStyle.accent)
                }
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 13)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("comic.pageTurn.mode.\(mode.rawValue)")
    }

    /// 「更多」：条目与顺序全部来自「自定义菜单」的配置，动作与底栏共用 `triggerMenu`。
    private var morePanelContent: some View {
        let items = moreMenuItems
        return VStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                if item != items.first { ReaderSettingsDivider() }
                moreActionRow(
                    title: item.title,
                    subtitle: moreSubtitle(for: item),
                    systemImage: item.systemImage,
                    isDisabled: isMenuDisabled(item),
                    showsCheckmark: item == .landscape && isLandscapeLocked
                ) {
                    triggerMenu(item)
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
    }

    /// 「更多」行的一句话说明：把当前值写出来，不点开也能看到双页、超分与横屏的状态。
    private func moreSubtitle(for item: ComicMenuItem) -> String? {
        switch item {
        case .spread:
            guard settings.isSpreadEnabled else { return "一次显示一页。" }
            return settings.spreadAlignsChapterFirstPage ? "横屏并排两页 · 封面对齐" : "横屏并排两页，竖屏单页。"
        case .upscale:
            guard settings.upscaleMode != .off else { return settings.upscaleMode.explanation }
            guard let model = settings.resolvedUpscaleModel else { return settings.upscaleMode.title }
            return "\(model.title) · \(settings.upscaleMode.title)"
        case .landscape:
            return isLandscapeLocked ? "已锁定横屏；退出阅读器恢复竖屏。" : "锁定横屏，双页更容易并排显示。"
        case .download:
            return batchCache?.state.isRunning == true ? "正在缓存本章…" : "缓存本章，断网也能读。"
        case .bookshelf:
            return isAddingToBookshelf ? "正在加入…" : nil
        case .batchCache:
            return "按 10 章 / 50 章 / 全本缓存。"
        case .customize:
            return "选择底栏与「更多」里显示哪些功能。"
        default:
            return nil
        }
    }

    private func isMenuDisabled(_ item: ComicMenuItem) -> Bool {
        switch item {
        case .bookshelf: return isAddingToBookshelf || onAddToBookshelf == nil
        case .refresh: return viewModel.isLoadingChapter
        case .download: return batchCache?.state.isRunning == true
        default: return false
        }
    }

    /// 菜单条目的统一入口：底栏与「更多」同一套动作，加功能只改这里。
    private func triggerMenu(_ item: ComicMenuItem) {
        switch item {
        case .catalog:
            closeActivePanelIfNeeded()
            onOpenCatalog?()
        case .pageTurn:
            togglePanel(.pageTurn)
        case .cache:
            togglePanel(.cache)
        case .settings:
            togglePanel(.settings)
        case .sourceSwitch:
            closeActivePanelIfNeeded()
            onRequestSourceSwitch?()
        case .spread:
            openPanel(.spread)
        case .upscale:
            openPanel(.upscale)
        case .landscape:
            toggleLandscape()
        case .download:
            closeActivePanel()
            onRequestBatchCache?(.next(1))
        case .bookshelf:
            closeActivePanel()
            saveToBookshelf()
        case .refresh:
            closeActivePanel()
            Task { _ = await viewModel.forceRefreshCurrentChapter() }
        case .batchCache:
            openPanel(.cache)
        case .customize:
            closeActivePanel()
            showsMenuManager = true
        }
    }

    /// 横屏阅读：切换时请求一次设备方向；退出阅读器恢复竖屏，避免影响别处。
    private func toggleLandscape() {
        isLandscapeLocked.toggle()
        AppOrientationLock.request(landscape: isLandscapeLocked)
        if isLandscapeLocked { closeActivePanel() }
    }

    private func moreActionRow(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        role: ButtonRole? = nil,
        isDisabled: Bool = false,
        showsCheckmark: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isDestructive = role == .destructive
        return Button(role: role, action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .appChromeFont(size: 16, weight: .medium)
                    .foregroundStyle(isDestructive ? Color.red : ReaderSettingsStyle.accent)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .appChromeFont(size: 15, weight: .medium)
                        .foregroundStyle(isDestructive ? Color.red : ReadingChromeStyle.onChrome(0.9))
                    if let subtitle {
                        Text(subtitle)
                            .appChromeFont(size: 12)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.4))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if showsCheckmark {
                    Image(systemName: "checkmark")
                        .appChromeFont(size: 15, weight: .semibold)
                        .foregroundStyle(ReaderSettingsStyle.accent)
                }
            }
            .padding(.horizontal, AppSpacing.large)
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
    }

    private func openPanel(_ panel: ComicPanel) {
        if panel == .settings {
            settingsPage = .main
        }
        panelContentDirection = panelNavigation.open(panel, asDetail: false)
        let animation = panelState.openingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        withAnimation(animation) {
            panelState.applyOpen(panel)
        }
    }

    /// 设置面板内的分页导航：进入二级页向前、返回主面板向后，沿用面板内容的左右滑移。
    private func navigateSettings(to page: ComicSettingsPage) {
        guard settingsPage != page else { return }
        panelContentDirection = page == .main ? .backward : .forward
        withAnimation(readerChromeAnimation) {
            settingsPage = page
        }
    }

    private func panelContentID(for panel: ComicPanel) -> String {
        panel == .settings ? "\(panel.id).\(settingsPage.rawValue)" : panel.id
    }

    private func togglePanel(_ panel: ComicPanel) {
        if activePanel == panel {
            closeActivePanel()
        } else {
            openPanel(panel)
        }
    }

    private func closeActivePanel() {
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
    }

    /// 目录／换源由调用方接管整屏表现前，先把当前面板退场，避免返回时残留在屏幕上。
    private func closeActivePanelIfNeeded() {
        guard activePanel != nil else { return }
        closeActivePanel()
    }

    // MARK: - chrome 显隐与四向手势

    private func toggleChrome(emitHaptic: Bool = true) {
        if emitHaptic { AppHaptics.light() }
        withAnimation(readerChromeAnimation) {
            isChromeVisible.toggle()
        }
    }

    private func hideChrome() {
        guard activePanel == nil, renderedPanel == nil else { return }
        withAnimation(readerChromeAnimation) {
            isChromeVisible = false
        }
    }

    private var canHandleChromeExitSwipe: Bool {
        activePanel == nil
            && renderedPanel == nil
            && !isCatalogPresented
            && !confirmsWholeBookCache
            && !showsCacheFailures
            && !didRequestReaderExit
            && !isAddingToBookshelf
    }

    private var allowsCustomComicSwipeGestures: Bool {
        !isChromeVisible
            && canHandleChromeExitSwipe
            && !viewModel.isLoadingChapter
    }

    private func updateSwipeGestureHint(_ state: ReaderSwipeGestureHintState?) {
        swipeGestureFeedback.updateHint(state)
    }

    private func handleCustomSwipeGesture(_ direction: ReaderSwipeDirection, action: ReaderSwipeGestureAction) {
        guard let decision = swipeGestureFeedback.resolveExecution(
            action: action,
            isAllowed: allowsCustomComicSwipeGestures,
            supportedActions: customization.swipeSupportedActions
        ) else { return }
        if decision.shouldEmitHaptic { AppHaptics.light() }
        switch decision.action {
        case .exitReader:
            exitReader()
        case .openCatalog:
            closeActivePanelIfNeeded()
            onOpenCatalog?()
        case .openSourceSwitch:
            closeActivePanelIfNeeded()
            onRequestSourceSwitch?()
        case .toggleMenu:
            toggleChrome(emitHaptic: false)
        case .none, .toggleBookmark, .toggleNightMode, .toggleReadAloud:
            break
        }
    }

    private func exitReader() {
        guard !didRequestReaderExit, !isAddingToBookshelf else { return }
        didRequestReaderExit = true
        if let onDismiss { onDismiss() } else { dismiss() }
    }

    private func saveToBookshelf() {
        guard let onAddToBookshelf, !isAddingToBookshelf else { return }
        isAddingToBookshelf = true
        Task { @MainActor in
            do {
                try await onAddToBookshelf()
                isAddingToBookshelf = false
                showBookshelfToast("已加入书架")
            } catch is CancellationError {
                isAddingToBookshelf = false
            } catch {
                isAddingToBookshelf = false
                bookshelfSaveError = error.localizedDescription
            }
        }
    }

    private func showBookshelfToast(_ message: String) {
        withAnimation(readerChromeAnimation) { bookshelfToast = message }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard bookshelfToast == message else { return }
            withAnimation(readerChromeAnimation) { bookshelfToast = nil }
        }
    }

    /// 章节加载/离线缓存状态（有内容时才占位，不撑高底栏）。
    @ViewBuilder
    private var downloadStatusLine: some View {
        observingBatchCache { _, statusText in
            if let statusText {
                Text(statusText)
                    .appChromeFont(size: 11)
                    .foregroundStyle(downloadStatusColor)
                    .lineLimit(1)
            }
        }
        if viewModel.isLoadingChapter {
            ProgressView()
                .tint(downloadStatusColor)
                .scaleEffect(0.7)
        }
        if let error = viewModel.chapterErrorMessage {
            HStack(spacing: 8) {
                Text(error)
                    .appChromeFont(size: 11)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                if let failure = viewModel.accessFailure,
                   failure.kind == .authentication,
                   let onRequestAuthLogin {
                    Button("登录后重试") {
                        onRequestAuthLogin(failure, error)
                    }
                    .appChromeFont(size: 11, weight: .semibold)
                    .foregroundStyle(Self.accent)
                }
            }
        }
    }

    @ViewBuilder
    private func observingBatchCache<Content: View>(
        @ViewBuilder _ content: @escaping (ComicBatchCacheState, String?) -> Content
    ) -> some View {
        if let batchCache {
            ComicBatchCacheObserver(controller: batchCache, content: content)
        } else {
            content(ComicBatchCacheState(), nil)
        }
    }

    /// 右下角进度浮标：章节标题 + 页进度（+ 全书百分比）。
    /// 固定在页面右下角、「下一章」控件正上方；显隐与底部菜单栏同步：
    /// 菜单栏出现时随它一起上移并渐显，回到阅读状态时随它一起下移并渐隐。
    @ViewBuilder
    private var progressBadge: some View {
        let text = viewModel.progressText()
        if !text.isEmpty {
            observingBatchCache { _, statusText in
                let bottomHeight = bottomChromeHeight(hasBatchCacheStatus: statusText != nil)
                Text(text)
                    .font(Font(settings.showChapterTitle ? settings.chapterHeaderStyle.font : UIFont.systemFont(ofSize: 12, weight: .medium)))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.black.opacity(0.62)))
                    .padding(.trailing, AppSpacing.compact)
                    .padding(.bottom, bottomHeight + 8)
                    // 与底栏同一条位移量、同一条动画曲线：浮标跟随底部菜单栏下移渐隐 / 浮出渐显。
                    .readerChromeBarVisibility(
                        isChromeVisible,
                        hiddenOffset: bottomHeight,
                        reduceMotion: reduceMotion,
                        animation: readerChromeAnimation
                    )
                    .accessibilityLabel(text)
                    .accessibilityIdentifier("comic.progress.badge")
            }
        }
    }

    private var comicSafeAreaTopInset: CGFloat { viewportSafeAreaInsets.top }
    private var comicSafeAreaBottomInset: CGFloat { viewportSafeAreaInsets.bottom }
}

/// 隔离订阅批量缓存状态，仅局部刷新缓存面板、状态文案与进度浮标，不引起漫画引擎桥接重求值。
@MainActor
private struct ComicBatchCacheObserver<Content: View>: View {
    @ObservedObject var controller: ComicBatchCacheController
    let content: (ComicBatchCacheState, String?) -> Content

    var body: some View {
        content(controller.state, controller.statusText)
    }
}

// MARK: - 系统版本兼容

/// 值变更的系统版本兼容（与 RootView.onChangeCompat 同语义）。
private struct ComicChangeModifier<Value: Equatable>: ViewModifier {
    let value: Value
    let action: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.onChange(of: value) { _, _ in action() }
        } else {
            content.onChange(of: value) { _ in action() }
        }
    }
}
