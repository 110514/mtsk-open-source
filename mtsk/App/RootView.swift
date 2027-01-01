//
//  RootView.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import SwiftUI
import Foundation
import Combine
import UniformTypeIdentifiers
import CoreSpotlight
#if canImport(UIKit)
import UIKit
#endif

/// 听书全屏播放页与发现详情 sheet 的呈现协调。
///
/// 两者都挂在根视图上：详情以 `.sheet(item:)` 呈现、播放页以
/// `.fullScreenCover(isPresented:)` 呈现。SwiftUI 同一视图同时只能呈现一个
/// sheet/cover，详情 sheet 在场时把播放页绑定置 true，cover 会被延后到
/// sheet 手动关闭才出现（表现为点「开始收听」没反应、关详情才进播放页）。
/// 因此播放页请求到达时先关闭发现详情 sheet，且 sheet 关闭前 cover 绑定
/// 保持 false，关闭后再呈现——与本地阅读器覆盖期间根视图让出 cover 的
/// 既有处理（`audioBookFullPlayerBinding` 的 localReader 门控）同一思路。
enum AudioPlayerPresentationPolicy {
    /// 播放页已请求呈现且发现详情 sheet 在场时，需要先关闭详情 sheet。
    static func shouldDismissDiscoverDetail(
        isFullPlayerPresented: Bool,
        hasDiscoverDetail: Bool
    ) -> Bool {
        isFullPlayerPresented && hasDiscoverDetail
    }

    /// 根视图此刻是否应真正呈现播放页 cover。
    static func shouldPresentFullPlayer(
        isFullPlayerPresented: Bool,
        hasDiscoverDetail: Bool,
        isLocalReaderActive: Bool,
        hasHistoryLocalReader: Bool,
        isHistoryLocalOpening: Bool
    ) -> Bool {
        isFullPlayerPresented
            && !hasDiscoverDetail
            && !isLocalReaderActive
            && !hasHistoryLocalReader
            && !isHistoryLocalOpening
    }
}

/// iOS 15/16+ navigation compatibility boundary.
///
/// Keep call sites on this wrapper instead of scattering NavigationView/
/// NavigationStack branches across feature views.
struct CompatibleNavigationRoot<Sidebar: View, Content: View>: View {
    private let prefersSplitNavigation: Bool
    private let sidebar: Sidebar
    private let content: Content
    /// 模态呈现（sheet / fullScreenCover）时系统给出的值为已呈现；普通推入的栈根为 false。
    @Environment(\.presentationMode) private var presentationMode

    init(
        prefersSplitNavigation: Bool,
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder content: () -> Content
    ) {
        self.prefersSplitNavigation = prefersSplitNavigation
        self.sidebar = sidebar()
        self.content = content()
    }

    var body: some View {
        // iOS 16 的 NavigationStack 存在 AttributeGraph 无限布局循环（navigationDestination
        // 挂在已 push 的子视图上、以及 .searchable+.toolbar 组合），iOS 17 已修复。
        // iOS 16 回退到久经验证的 NavigationView，iOS 17+ 继续用 NavigationStack。
        Group {
            if #available(iOS 17.0, *) {
                if prefersSplitNavigation {
                    NavigationSplitView {
                        sidebar
                    } detail: {
                        NavigationStack {
                            content
                        }
                    }
                } else {
                    NavigationStack {
                        content
                    }
                }
            } else {
                NavigationView {
                    content
                }
                .navigationViewStyle(StackNavigationViewStyle())
            }
        }
        // 把「导航栈由模态呈现」传给整棵子树（含推入的目标页），供 AppZoomTransition 判断：
        // iOS 27 起模态栈里的 zoom 推入会把 sheet 藏掉，需要回退默认转场。
        .environment(\.appZoomNavigationIsModal, presentationMode.wrappedValue.isPresented)
    }
}

extension CompatibleNavigationRoot where Sidebar == EmptyView {
    init(@ViewBuilder content: () -> Content) {
        self.init(
            prefersSplitNavigation: false,
            sidebar: { EmptyView() },
            content: content
        )
    }
}

/// RootView 专用的栈根容器：与 `CompatibleNavigationRoot` 相同的降级结构，按
/// `RootNavigationMechanism.current` 选择驱动方式——iOS 16.x（含 16.4–16.7）把根栈绑定到
/// `RootNavigationCoordinator.path`（path 驱动），目的地用值注册（见 `rootRouteDestination`）；
/// iOS 17+ 普通 `NavigationStack`（原生可选路由绑定），iOS 15 回退 `NavigationView`。
/// 背景：iOS 16 上 isPresented 包装不可靠——16.0–16.3 在主题重建视图 / 嵌套 / 栈 stale
/// 场景下会"绑定置位不 push"（表现为点搜索、设置没反应，大退 App 才能进）；16.4–16.7
/// 在 `compatibleNavigationDestination(item:)` 里退回隐藏的 `NavigationLink(isActive:)`，
/// 而 NavigationStack 与遗留 NavigationLink 混用官方不支持，代码驱动的 pop（如切换书源页
/// 选中书源后 `dismissPresentedRoute()`）在 16.6 上会留下一张空白页，要再返回一次才回到
/// 发现页。path 驱动 + 值注册在整个 iOS 16 区间实测可靠（详情页 legacy 通路同源），
/// 16.4+ 不再走隐藏链接。
struct PathBoundNavigationRoot<Content: View>: View {
    @Binding var path: [AppRoute]
    private let content: () -> Content

    init(
        path: Binding<[AppRoute]>,
        @ViewBuilder content: @escaping () -> Content
    ) {
        _path = path
        self.content = content
    }

    var body: some View {
        if #available(iOS 16.0, *) {
            if RootNavigationMechanism.usesPathDrivenStack {
                NavigationStack(path: $path) {
                    content()
                }
            } else {
                NavigationStack {
                    content()
                }
            }
        } else {
            NavigationView {
                content()
            }
            .navigationViewStyle(StackNavigationViewStyle())
        }
    }
}

private enum QuickGroupMoveTarget: Equatable, Identifiable {
    case online(String)
    case local(String)

    var id: String {
        switch self {
        case .online(let id): return "online:\(id)"
        case .local(let id): return "local:\(id)"
        }
    }
}

enum HomeMode: String, CaseIterable, Identifiable {
    case bookshelf = "书架"
    case discover = "发现"
    case recommend = "推荐"
    case stats = "统计"
    case settings = "设置"

    var id: String { rawValue }

    var title: String {
        switch self {
        // Own keys: the header switch is narrow, so English uses a shorter word than the shelf title.
        case .bookshelf: String(localized: "home.mode.bookshelf", defaultValue: "书架")
        case .discover: String(localized: "home.mode.discover", defaultValue: "发现")
        case .recommend: String(localized: "home.mode.recommend", defaultValue: "推荐")
        case .stats: String(localized: "home.mode.stats", defaultValue: "统计")
        case .settings: String(localized: "home.mode.settings", defaultValue: "设置")
        }
    }

    var accessibilityKey: String {
        switch self {
        case .bookshelf: return "bookshelf"
        case .discover: return "discover"
        case .recommend: return "recommend"
        case .stats: return "stats"
        case .settings: return "settings"
        }
    }
}

private struct RootHomeHeaderMetrics {
    let screenWidth: CGFloat

    private var normalizedWidth: CGFloat {
        max(screenWidth, 320)
    }

    private var isCompactPhone: Bool {
        normalizedWidth < 390
    }

    var touchTarget: CGFloat { 44 }
    var iconSpacing: CGFloat { isCompactPhone ? 2 : 6 }
    var textButtonSpacing: CGFloat { isCompactPhone ? 8 : 14 }
    var actionIconSize: CGFloat { isCompactPhone ? 20 : 21 }
    /// 香色首页导航栏：UIKit 标准 44pt，图标贴边 8pt（加 44pt 点击区后视觉边距约 16pt）。
    var bookshelfHorizontalPadding: CGFloat { 8 }
    var bookshelfTopPadding: CGFloat { 0 }
    var bookshelfBottomPadding: CGFloat { 0 }
    var bookshelfMinHeight: CGFloat { AppControlMetrics.homeBarHeight }

    var modePickerWidth: CGFloat {
        let reservedSideWidth = touchTarget * 2 + iconSpacing
        let available = normalizedWidth - bookshelfHorizontalPadding * 2 - reservedSideWidth * 2 - 4
        return min(Self.twoItemModePickerPreferredWidth, max(104, available))
    }

    /// 120pt fits two two-character Chinese titles (`书架 | 发现`).
    private static let twoItemModePickerPreferredWidth: CGFloat = {
        let font = UIFont.systemFont(ofSize: 15, weight: .semibold)
        let widest = [HomeMode.bookshelf, .discover]
            .map { ceil(($0.title as NSString).size(withAttributes: [.font: font]).width) }
            .max() ?? 0
        return max(120, (widest + 24) * 2)
    }()
}

/// 导航路由使用全局 AppRoute（支持书源感知、工作流上下文与类型安全序列化）

private struct HistoryLocalReaderPresentation: Identifiable {
    let book: LocalBook
    let epubSpineLayout: EPUBPublicationParser.SpineLayout
    var isComic: Bool

    var id: String { book.id }
}

private struct PendingExternalBackup: Identifiable {
    let prepared: PreparedLocalBackupRestore
    var id: UUID { prepared.id }
}

private struct PendingExternalLayoutPreset: Identifiable {
    let id = UUID()
    let transferFile: ReaderLayoutPresetTransferFile
}

private struct PendingExternalLayoutTrial: Identifiable {
    let id = UUID()
    let preset: ReaderCustomLayoutPreset
    let preferences: ReaderPreferencesStore
    let previewContext: ReaderLivePreviewContext
}

private final class RootDrawerMetadataCache {
    private var cachedGroupsJSON: String?
    private var cachedGroups: [BookshelfCustomGroup] = []
    private var cachedMenuJSON: String?
    private var cachedMenuGroupsJSON: String?
    private var cachedMenuConfig: DrawerMenuConfiguration?

    func customGroups(from json: String) -> [BookshelfCustomGroup] {
        if cachedGroupsJSON == json {
            return cachedGroups
        }
        let decoded = BookshelfCustomGroups.decode(json)
        cachedGroupsJSON = json
        cachedGroups = decoded
        return decoded
    }

    func menuConfiguration(from json: String, groupsJSON: String) -> DrawerMenuConfiguration {
        if cachedMenuJSON == json, cachedMenuGroupsJSON == groupsJSON, let cachedMenuConfig {
            return cachedMenuConfig
        }
        let groups = customGroups(from: groupsJSON)
        let decoded = DrawerMenuConfiguration.decoded(from: json, customGroups: groups)
        cachedMenuJSON = json
        cachedMenuGroupsJSON = groupsJSON
        cachedMenuConfig = decoded
        return decoded
    }
}

struct RootView: View {
    let container: DependencyContainer
    @ObservedObject private var skinStore: AppSkinStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.windowMetrics) private var windowMetrics

    @StateObject private var bookshelfViewModel: BookshelfViewModel
    @StateObject private var discoverViewModel: DiscoverViewModel
    @StateObject private var readingStatsViewModel: ReadingStatsViewModel
    @StateObject private var recommendationViewModel: RecommendationFeedViewModel
    @StateObject private var homeMeViewModel: MeViewModel
    @StateObject private var sourceLibraryViewModel: SourceLibraryViewModel
    @StateObject private var searchViewModelHolder: RootSearchViewModelHolder

    private var searchViewModel: SearchViewModel {
        searchViewModelHolder.searchViewModel
    }

    @State private var homeMode: HomeMode = .bookshelf
    /// 从侧滑抽屉进入推荐页时记录来源，供推荐页液态返回键退回；Dock 标签切换不设置。
    @State private var enteredRecommendFromDrawer = false
    @State private var homeModeBeforeRecommend: HomeMode = .bookshelf

    /// 悬浮导航栏（沉浸顶栏 + 底部悬浮导航栏）开关。
    @AppStorage(HomeDockSettings.modeKey) private var homeDockModeRaw = HomeDockSettings.defaultMode.rawValue
    /// 悬浮导航栏自定义按键配置（顺序 + 开关）。
    @AppStorage(HomeDockConfiguration.dockConfigStorageKey) private var dockConfigRaw = ""
    private var homeDockEnabled: Bool {
        HomeDockSettings.isEnabled(mode: HomeDockSettings.mode(fromRaw: homeDockModeRaw))
    }

    /// 原生标签栏的显隐改由透明度跟手渐隐：抽屉、子路由覆盖时保留系统标签栏本体，
    /// 只把它的 alpha 压到 0；仅书架编辑态仍交给系统直接隐藏（避免和编辑工具栏重叠）。
    private var isHomeDockChromeVisible: Bool {
        homeDockEnabled && !isBookshelfEditing
    }

    private var visibleHomeModes: [HomeMode] { [.bookshelf, .discover] }
    /// 书架删除先确认：移出会连带删掉阅读进度、书签和自定义封面，没有撤销。
    @State private var pendingBookshelfDeletion: BookshelfItemViewData?
    /// 发现页各入口共用的详情面板；支持右滑和下拉收起，关闭后回到发现页当前浏览位置。
    @State private var discoverDetailBook: SearchBookItem?
    @State private var recommendAuthorSearch: RootAuthorSearchPresentation?
    /// 过滤规则被自动停用的提示。多半发生在阅读页里：主页那条 toast 在导航栈内容里，
    /// 会被推入的阅读页盖住，所以单独挂在导航栈外层。
    @State private var filterRuleToast: String?
    @StateObject private var drawerController = HomeDrawerMotionController()
    @State private var drawerMetadataCache = RootDrawerMetadataCache()
    @State private var isLegacyDiscoverDismissing = false
    @State private var forwardedReaderStatusBar: ReaderStatusBarForwardedPreference?
    @State private var discoverDismissOffset: CGFloat = 0
    @StateObject private var navigationCoordinator = RootNavigationCoordinator<AppRoute>()
    @State private var routedReaderSourceSwitchItem: BookshelfItemViewData?
    @State private var historyLocalReader: HistoryLocalReaderPresentation?
    @State private var historyLocalOpeningBookID: String?
    @State private var historyTrialReaderItem: ReadingHistoryItem?
    @State private var historyDetailItem: ReadingHistoryItem?
    @Namespace private var historyDetailZoomNamespace
    @State private var pendingExternalBackup: PendingExternalBackup?
    @State private var externalBackupReportAlert: LocalBackupRestoreReport?
    @State private var pendingExternalLayoutPreset: PendingExternalLayoutPreset?
    @State private var queuedExternalLayoutTrial: ReaderCustomLayoutPreset?
    @State private var pendingExternalLayoutTrial: PendingExternalLayoutTrial?
    @State private var historyStatsPresentationID: UUID?
    @State private var historyRefreshRevision = 0
    @StateObject private var appState = RootAppStateController()
    @ObservedObject private var checkJobs: SourceCheckCoordinator
    @ObservedObject private var readAloudSession: ReadAloudSessionStore = .shared
    @ObservedObject private var audioBookSession: AudioBookSessionStore = .shared
    @ObservedObject private var localReaderPresentation: LocalReaderPresentationState = .shared
    @ObservedObject private var miniPillDismissal: ListeningMiniPillDismissal = .shared
    @ObservedObject private var voicePackCoordinator: VoicePackImportCoordinator = .shared
    @State private var pendingDiscoverSourceAlias: String?
    @State private var sourcePickerSettingsAlias: String?
    /// 底部半屏书源选择器点击齿轮后，待弹窗关闭再推入书源详情的别名。
    @State private var pendingSourcePickerSettingsAlias: String?
    /// 关闭动画期间 sheet 绑定已复位，等 onDismiss 处理完书源设置跳转再恢复导入。
    @State private var sourcePickerSheetOnScreen = false
    /// 切换书源页最近一次关闭的时刻（`ProcessInfo.systemUptime`），给 DiscoverBackGuard 用。
    @State private var sourcePickerClosedAt: TimeInterval?
    @State private var isBookshelfEditing = false
    @State private var quickGroupMoveTarget: QuickGroupMoveTarget?
    @State private var didBootstrap = false
    @State private var didCompleteBootstrap = false
    /// UI 测试启动参数驱动的 deeplink 只处理一次（替代测试里不可编译的 Process/simctl）。
    @State private var didHandleBootDeeplink = false
    @State private var didAttemptAutoResumeOnLaunch = false
    @State private var autoResumeLaunchTask: Task<Void, Never>?
    @State private var pendingSpotlightIdentifier: String?
    @State private var pendingWidgetLink: ReadingWidgetLink?
    @State private var widgetOpeningTask: Task<Void, Never>?
    @State private var widgetTrialItem: BookshelfItemViewData?
    @StateObject private var localBookLibrary: LocalBookLibrary
    @State private var showsDocumentImport = false
    @State private var showsSourceQRScanner = false
    @State private var pendingScannedSourceText: String?
    @State private var hasActiveBookshelfPresentation = false
    @State private var settingsToolRoute: AppRoute?
    @State private var allowsLANReading = true
    @State private var lanReadingPaywallFeature: PremiumFeature?
    @State private var lanReadingAccessTask: Task<Void, Never>?
    @State private var externalSourceFiles = ExternalFileImportQueue()
    @State private var externalSourceImportTask: Task<Void, Never>?
    @State private var publicationImportTask: Task<Void, Error>?
    @State private var publicationImportName = ""
    @State private var publicationImportProgress: LocalBookImportProgress?
    /// 合并同一轮多次发布触发的外部队列续接任务。
    @State private var externalSourceResumeTask: Task<Void, Never>?
    /// 从「文件」App 打开 `.mtskconfig` 时，用它拉起配置管理页并预载文件。
    @State private var pendingConfigurationImport: PendingConfigurationImport?
    @SceneStorage("root.navigation.path.snapshot") private var rootNavigationPathSnapshot = ""
    private let isUITesting: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.arguments.contains("-ui-testing")
        #else
        return false
        #endif
    }()
    private let usesDiscoverUITestFixture: Bool = {
        #if DEBUG
        let processInfo = ProcessInfo.processInfo
        let databaseName = processInfo.environment["MTSK_UI_TEST_DATABASE"]
            .map { URL(fileURLWithPath: $0).lastPathComponent }
        return processInfo.arguments.contains("-ui-testing")
            && processInfo.arguments.contains("-ui-test-discover-fixture")
            && databaseName?.hasPrefix("mtsk-discover-") == true
            && databaseName?.hasSuffix(".sqlite") == true
        #else
        return false
        #endif
    }()
    private let usesReadingUITestFixture: Bool = {
        #if DEBUG
        let processInfo = ProcessInfo.processInfo
        return processInfo.arguments.contains("-ui-testing")
            && processInfo.arguments.contains(C15ReadingFlowFixture.argument)
        #else
        return false
        #endif
    }()
    private var usesAnyUITestFixture: Bool {
        usesDiscoverUITestFixture || usesReadingUITestFixture
            || usesComicUITestFixture || usesAliceHouseToastUITestFixture
    }
    private let usesComicUITestFixture: Bool = {
        #if DEBUG
        let processInfo = ProcessInfo.processInfo
        return processInfo.arguments.contains("-ui-testing")
            && processInfo.arguments.contains(C15ComicReaderFixture.argument)
        #else
        return false
        #endif
    }()
    private let usesAliceHouseToastUITestFixture: Bool = {
        #if DEBUG
        let processInfo = ProcessInfo.processInfo
        return processInfo.arguments.contains("-ui-testing")
            && processInfo.arguments.contains(C15AliceHouseToastFixture.argument)
        #else
        return false
        #endif
    }()
    @AppStorage("bookshelf.display.mode") private var bookshelfDisplayModeRaw = BookshelfDisplayMode.list.rawValue
    @AppStorage(AppAppearanceMode.defaultsKey) private var appAppearanceRaw = AppAppearanceMode.system.rawValue
    /// 书架顶部“快速检测中 N/M”进度条。默认隐藏，设置里可以打开；隐藏时只在检测完成后提示一下。
    @AppStorage("sourceCheck.showBanner") private var showSourceCheckBanner = false
    @AppStorage("bookshelf.active.shelf") private var selectedShelfRaw = BookshelfShelfSelection.primary.rawValue
    @AppStorage(BookshelfCustomGroups.storageKey) private var customGroupsJSON = ""
    @AppStorage(DrawerMenuConfiguration.storageKey) private var drawerMenuConfigurationJSON = ""

    init(container: DependencyContainer) {
        self.container = container
        _localBookLibrary = StateObject(wrappedValue: container.localBookLibrary)
        _allowsLANReading = State(initialValue: container.premiumGate.allows(.lanReading))
        _skinStore = ObservedObject(wrappedValue: container.skinStore)
        _checkJobs = ObservedObject(wrappedValue: container.sourceCheckCoordinator)
        _bookshelfViewModel = StateObject(wrappedValue: container.makeBookshelfViewModel())
        _discoverViewModel = StateObject(
            wrappedValue: DiscoverViewModel(
                sourceRepository: container.sourceRepository,
                fetchSourceBookWorldUseCase: container.fetchSourceBookWorldUseCase,
                discoverEntryResolver: container.discoverEntryResolver,
                appLogger: container.logger,
                onInvalidateResponseCache: { container.invalidateXBSResponseCache(for: [$0]) },
                fetchBookDetailUseCase: container.fetchBookDetailUseCase
            )
        )
        _readingStatsViewModel = StateObject(
            wrappedValue: ReadingStatsViewModel(repository: container.readingStatsRepository)
        )
        _recommendationViewModel = StateObject(
            wrappedValue: RecommendationFeedViewModel(
                searchBooksUseCase: container.searchBooksUseCase,
                fetchSearchHistoryUseCase: container.fetchSearchHistoryUseCase,
                readingStatsRepository: container.readingStatsRepository,
                logger: container.logger,
                sourceRepository: container.sourceRepository,
                progressRepository: container.progressRepository,
                localBookLibrary: container.localBookLibrary,
                bookmarkRepository: container.bookmarkRepository,
                annotationRepository: container.bookAnnotationRepository,
                categoryRepository: container.bookCategoryRepository,
                fetchSourceBookWorldUseCase: container.fetchSourceBookWorldUseCase,
                discoverEntryResolver: container.discoverEntryResolver,
                promoteBookToBookshelfUseCase: container.promoteBookToBookshelfUseCase
            )
        )
        _homeMeViewModel = StateObject(
            wrappedValue: Self.makeMeViewModel(container: container)
        )
        _sourceLibraryViewModel = StateObject(
            wrappedValue: SourceLibraryViewModel(
                importSourcesUseCase: container.importSourcesUseCase,
                sourceRepository: container.sourceRepository,
                logger: container.logger,
                fetchSourceBookWorldUseCase: container.fetchSourceBookWorldUseCase,
                replaySourceWorkflowUseCase: container.replaySourceWorkflowUseCase,
                discoverEntryResolver: container.discoverEntryResolver,
                sourceCheckService: container.sourceCheckService,
                checkCoordinator: container.sourceCheckCoordinator,
                onInvalidateXBSResponseCache: { [weak container] summaries in
                    container?.invalidateXBSResponseCache(for: summaries)
                }
            )
        )
        _searchViewModelHolder = StateObject(
            wrappedValue: RootSearchViewModelHolder(
                SearchViewModel(
                    searchBooksUseCase: container.searchBooksUseCase,
                    fetchSearchHistoryUseCase: container.fetchSearchHistoryUseCase,
                    saveSearchHistoryUseCase: container.saveSearchHistoryUseCase,
                    logger: container.logger
                )
            )
        )
    }

    private var bookshelfDisplayMode: BookshelfDisplayMode {
        BookshelfDisplayMode(rawValue: bookshelfDisplayModeRaw) ?? .list
    }

    private var selectedShelf: BookshelfShelfSelection {
        let selection = BookshelfShelfSelection(rawValue: selectedShelfRaw) ?? .primary
        if case .custom(let id) = selection,
           !customGroups.contains(where: { $0.id == id }) { return .primary }
        return selection
    }

    private var customGroups: [BookshelfCustomGroup] {
        drawerMetadataCache.customGroups(from: customGroupsJSON)
    }

    private var drawerMenuConfiguration: DrawerMenuConfiguration {
        drawerMetadataCache.menuConfiguration(from: drawerMenuConfigurationJSON, groupsJSON: customGroupsJSON)
    }

    private var shelfCounts: (defaultCount: Int, customCounts: [String: Int]) {
        BookshelfCustomGroups.shelfCounts(
            onlineBooks: bookshelfViewModel.books,
            localBooks: localBookLibrary.books,
            groups: customGroups
        )
    }

    private var discoverSourceName: String {
        let name = discoverViewModel.selectedSource?.source.sourceName
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? String(localized: "未选择书源") : name
    }

    private var discoverSourceIdentifier: String {
        guard let alias = discoverViewModel.selectedSource?.alias, !alias.isEmpty else {
            return "discover.source.none"
        }
        return "discover.source.\(alias)"
    }

    /// 应用级默认明暗：自适应主题遵循用户「外观模式」（跟随系统 / 日间 / 夜间）；
    /// 固定单色导入主题保留其系统状态栏明暗，避免文字不可读。
    private var rootDefaultColorScheme: ColorScheme? {
        AppAppearanceMode.resolvedColorScheme(for: skinStore.theme, rawValue: appAppearanceRaw)
    }

    private var isAtRootNavigationRoute: Bool {
        navigationCoordinator.route == nil && navigationCoordinator.path.isEmpty
    }

    private var drawerContainerConfiguration: HomeDrawerConfiguration {
        let isStandaloneLegacy: Bool
        if #available(iOS 26.0, *), homeDockEnabled {
            isStandaloneLegacy = false
        } else {
            isStandaloneLegacy = true
        }
        let spring = HomeDrawerConfiguration.springCurve(for: AppSkinTokens.active.drawer)
        return HomeDrawerConfiguration(
            currentPage: homeMode,
            orderedPages: orderedHomePages(isStandaloneLegacy: isStandaloneLegacy),
            isStandaloneLegacy: isStandaloneLegacy,
            isEditingBookshelf: isBookshelfEditing,
            isAtRootRoute: isAtRootNavigationRoute,
            isDockRouteVisible: isHomeDockChromeVisible && isAtRootNavigationRoute,
            usesModernWidth: AppSkinLayout.active.rootDrawer.isInk,
            usesPushEffect: AppSkinLayout.active.drawerPush.isInk,
            reduceMotion: reduceMotion,
            springResponse: spring.response,
            springDamping: spring.damping
        )
    }

    private var drawerSwipeCallbacks: HomeDrawerSwipeCallbacks {
        HomeDrawerSwipeCallbacks(
            canStepBackDiscover: { !isDiscoverBackGuarded(trigger: "homeSwipe") },
            onLegacyDiscoverDragChanged: { deltaX, pageWidth in
                isLegacyDiscoverDismissing = true
                if DiscoverHeaderPolicy.usesOpaqueTrailingSlide(
                    isStandaloneLegacy: true,
                    reduceMotion: reduceMotion
                ) {
                    discoverDismissOffset = min(max(deltaX, 0), max(pageWidth, 1))
                }
            },
            onLegacyDiscoverDragEnded: { translation, predicted, pageWidth, isCancelled in
                isLegacyDiscoverDismissing = false
                if !isCancelled,
                   BookshelfDrawerPolicy.shouldCommitStepBack(
                       pageWidth: pageWidth,
                       translation: translation,
                       predicted: predicted
                   ) {
                    homeMode = .bookshelf
                } else {
                    withAnimation(AppMotion.navigation(reduceMotion: reduceMotion)) {
                        discoverDismissOffset = 0
                    }
                }
            },
            onDockStepBack: { target in
                homeMode = target
            }
        )
    }

    private func applyHostedRootEnvironment<V: View>(_ content: V) -> some View {
        content
            .environment(\.appSkin, skinStore.skin)
            .tint(skinStore.theme.palette.optional(.appTint))
            .environment(\.windowMetrics, windowMetrics)
            .environment(\.appRootColorScheme, rootDefaultColorScheme)
            .appContainerEnvironment(container)
            .environmentObject(container.sourceAuthCoordinator)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // iPad 与 iPhone 共用香色外壳（头部 + 抽屉）：系统分栏侧栏在 iOS 26 竖屏会浮在
            // 内容和阅读器之上，功能又和抽屉重复。抽屉容器跑在 UIKit 渲染层，拖动期间不重算根视图树。
            HomeDrawerContainer(
                controller: drawerController,
                configuration: drawerContainerConfiguration,
                callbacks: drawerSwipeCallbacks,
                backdrop: {
                    applyHostedRootEnvironment(homeBackdrop())
                },
                drawer: {
                    let counts = shelfCounts
                    applyHostedRootEnvironment(
                        DrawerSidebar(
                            selectedShelf: selectedShelf,
                            defaultShelfCount: counts.defaultCount,
                            customGroups: customGroups,
                            customShelfCounts: counts.customCounts,
                            menuConfiguration: drawerMenuConfiguration,
                            onTapItem: handleDrawerItem,
                            onEditMenu: handleDrawerEdit
                        )
                        .modifier(ThemeRenderIdentity(skinStore: skinStore))
                    )
                },
                content: {
                    applyHostedRootEnvironment(
                        PathBoundNavigationRoot(path: $navigationCoordinator.path) {
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    if !homeDockEnabled {
                                        homeBackdrop()
                                    }

                                    // 全 App 唯一的登录/验证呈现入口；产品页只发 request。
                                    SourceAuthenticationHost(
                                        coordinator: container.sourceAuthCoordinator,
                                        service: container.legadoAccessActionService,
                                        toastCenter: container.sourceScriptToastCenter,
                                        loginRejections: container.sourceLoginRejections,
                                        sourceRepository: container.sourceRepository,
                                        onInvalidateSourceCache: { sources in
                                            container.invalidateXBSResponseCache(for: sources)
                                            discoverViewModel.markAuthStateChanged(for: sources)
                                        },
                                        onFailedLoginFormWrite: { transition in
                                            discoverViewModel.recordFailedLoginFormTransition(transition)
                                        }
                                    )

                                    homeRootPage(size: geo.size, insets: geo.safeAreaInsets)

                                    if let toastMessage = appState.toastMessage {
                                        VStack {
                                            Spacer()
                                            AppToastBanner(message: toastMessage)
                                                .padding(.bottom, 28)
                                        }
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .transition(.opacity)
                                        .allowsHitTesting(false)
                                    }

                                    if showSourceCheckBanner, let checkLine = checkJobs.bannerLine {
                                        VStack {
                                            Button {
                                                navigationCoordinator.present(.siteManager)
                                            } label: {
                                                HStack(spacing: 6) {
                                                    Text(checkLine)
                                                        .appFont(size: 12, weight: .semibold)
                                                        .foregroundStyle(Color.primary)
                                                        .lineLimit(1)
                                                    Text("查看")
                                                        .appFont(size: 12, weight: .semibold)
                                                        .foregroundStyle(Color.teal)
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 9)
                                                .background(Color(uiColor: .systemBackground))
                                                .clipShape(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))
                                                .shadow(color: .black.opacity(0.12), radius: 10, y: 5)
                                            }
                                            .padding(.top, AppSpacing.small)
                                            Spacer()
                                        }
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        .transition(.opacity)
                                    }
                                }
                                .ignoresSafeArea(.keyboard)
                                .onAppear {
                                    // 根视图状态栏可见：趁窗口 top 还是真实值时记下本屏幕的物理刘海高度，
                                    // 视频页隐藏状态栏后窗口报 0 时用它补回（见 ScreenCutoutTopInsetCache）。
                                    ScreenCutoutTopInsetCache.syncFromKeyWindow()
                                }
                                .onChangeCompat(of: geo.safeAreaInsets.top) { _ in
                                    ScreenCutoutTopInsetCache.syncFromKeyWindow()
                                }
                            }
                            .hidesNavigationBarCompat(isNavigationRoot: true, keepsInvisibleBarOnRoot: true)
                            .onChangeCompat(of: checkJobs.display) { display in
                                // 进度条默认隐藏：检测跑完只提示一下，两秒后自动消失（toast 自带）。
                                if let summary = display.completionSummary {
                                    appState.showToast(summary)
                                }
                            }
                            .rootRouteDestination(route: $navigationCoordinator.route) { route in
                                switch route {
                                case .siteManager, .readingHistory, .lanReading, .wifiTransfer, .shelfGroups, .drawerMenuEditor, .downloadManagement:
                                    libraryToolDestination(route)
                                case .sourceDetail(let alias):
                                    sourceDetailDestination(alias: alias)
                case .meSettings(let initialDestination):
                    if initialDestination == .shelfCustomization {
                        BookshelfCustomizationView()
                            .hidesNavigationBarCompat(false)
                    } else if initialDestination == .rssSubscriptions {
                        RSSSubscriptionsPage(container: container)
                            .navigationBarTitleDisplayMode(.inline)
                            .immersiveNavigationBarCompat()
                    } else {
                        MeTabView(
                            viewModel: makeMeViewModel(),
                            initialDestination: initialDestination,
                            localLibrary: localBookLibrary,
                            sourceLibrary: sourceLibraryViewModel,
                                            onNavigate: openFromSettings
                                        )
                                        .compatibleNestedNavigationDestination(item: $settingsToolRoute) { tool in
                                            libraryToolDestination(tool)
                                        }
                                        .onDisappear {
                                            if navigationCoordinator.route == nil { settingsToolRoute = nil }
                                        }
                    }

                case .cloudBackup:
                    CloudBackupPage(viewModel: makeMeViewModel(), localLibrary: localBookLibrary)

                case .announcement:
                    AnnouncementPage()
                case .about:
                    AboutPage()
                case .search(let query, let scopeID):
                    searchRouteView(query: query, scopeID: scopeID)
                case .discoverSourcePicker:
                    sourcePickerPage
                case .bookDetail(let sourceID, let detailURL, let bookID):
                    makeBookDetailView(sourceID: sourceID, detailURL: detailURL, bookID: bookID)
                case .chapterList(let sourceID, let detailURL, let bookID):
                    makeChapterListView(sourceID: sourceID, detailURL: detailURL, bookID: bookID)
                case .reader(let bookID, let sourceID, let locator):
                    makeReaderView(bookID: bookID, sourceID: sourceID, locator: locator)
                // 根栈内二级页面（仅 iOS 16.x path 驱动时经此处渲染，其余系统仍由页面内目的地推送）。
                // 单独隔离成方法：RootView.body 已经很大，集中写在这里会让类型推断变慢。
                case .discoverCollectionList, .readerSourceSwitch, .historyTrialReader, .historyDetail, .readingStats,
                     .meDestination, .meExtra:
                    nestedRouteDestination(route)
                }
            }
                        }
                        .onPreferenceChange(HomeSwipeReservedFrames.self) { [weak drawerController] frames in
                            drawerController?.reservedSwipeFrames = frames
                        }
                        .forwardReaderSystemStatusBarPreference { next in
                            if forwardedReaderStatusBar != next {
                                forwardedReaderStatusBar = next
                            }
                        }
                    )
                }
            )
            .ignoresSafeArea()
            .applyForwardedReaderSystemStatusBarPreference(forwardedReaderStatusBar)

        let activeMiniPill = AudioBookSessionStore.resolveActiveMiniPill(
            readAloudVisible: readAloudSession.isMiniPillVisible && !readAloudSession.isFullPlayerPresented
                && !miniPillDismissal.isSuppressing(.readAloud),
            readAloudActive: readAloudSession.isMiniPillActivelyPlaying,
            readAloudSequence: readAloudSession.miniPillActivationSequence,
            audioBookVisible: audioBookSession.isMiniPillVisible && !miniPillDismissal.isSuppressing(.audioBook),
            audioBookActive: audioBookSession.isMiniPillActivelyPlaying,
            audioBookSequence: audioBookSession.miniPillActivationSequence
        )
        if activeMiniPill == .readAloud {
            ReadAloudMiniPillBar(sessionStore: readAloudSession) {
                readAloudSession.isFullPlayerPresented = true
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
        // 关闭悬浮胶囊后的撤销条（听书 L3）：几秒内可撤销，过时才真正停止听书。
        if let pending = miniPillDismissal.pending {
            ListeningMiniPillUndoOverlay(pending: pending)
        }
    }
    // iOS 16 不重建整树（防 AttributeGraph 布局环）；iOS 26+ 开启悬浮导航栏时外层同样保活
    // `NavigationStack` 与 `TabView`（把 `.id(renderIdentity)` 下沉到各标签页内容与抽屉），
    // 防止在「设置」页切主题时整棵销毁重建 `UITabBarController` 导致底栏选区从「书架」滑回「设置」。
    .modifier(ThemeRenderIdentity(skinStore: skinStore, preservesHost: homeDockEnabled))
    // 主题导入确认页（设置里「导入主题…」和外部打开共用）。挂在 .id 外面：装好切主题时内容树重建，确认页不受影响。
    .sheet(item: $skinStore.pendingImport, onDismiss: skinStore.importPresentationDidDismiss) { request in
        ThemeImportPreviewView(store: skinStore, request: request)
    }
    .sheet(item: Binding(
        get: { voicePackCoordinator.isPresentedInManager ? nil : voicePackCoordinator.pendingImport },
        set: { voicePackCoordinator.pendingImport = $0 }
    )) { pending in
        VoicePackImportPreviewSheet(coordinator: voicePackCoordinator, pending: pending)
    }
    .background(externalBackupConfirmationHook)
    .background(externalLayoutPresetHooks)
    .background(discoverSourcePickerSheetHost)
    .premiumPaywallSheet(
        feature: Binding(
            get: {
                if let lanReadingPaywallFeature { return lanReadingPaywallFeature }
                return voicePackCoordinator.isPresentedInManager ? nil : voicePackCoordinator.paywallFeature
            },
            set: { newValue in
                if lanReadingPaywallFeature != nil {
                    lanReadingPaywallFeature = newValue
                } else {
                    voicePackCoordinator.paywallFeature = newValue
                }
            }
        ),
        onUnlocked: { unlocked in
            if unlocked == .lanReading {
                presentFromCurrentPage(.lanReading)
            }
        }
    )
    .onReceive(container.premiumGate.accessChanges(for: .lanReading)) { allowsLANReading = $0 }
    .onChangeCompat(of: voicePackCoordinator.toastMessage) { message in
        guard let message else { return }
        appState.showToast(message)
        voicePackCoordinator.toastMessage = nil
    }
    .onChangeCompat(of: voicePackCoordinator.errorMessage) { message in
        guard let message else { return }
        appState.showToast(message)
        voicePackCoordinator.errorMessage = nil
    }
    // UI 测试：夹具书源是启动后异步导入的。导入完成前不让首页进无障碍树，
    // 否则测试抢在导入前搜索会得到「没有找到匹配结果」（以前共享库里有旧书源，掩盖了这个竞态）。
    .accessibilityHidden(usesAnyUITestFixture && !didCompleteBootstrap)
    // 书源脚本提示的根宿主：登录弹窗关闭后，未显示完的提示（如“登录成功”）在这里继续显示。
    .sheet(isPresented: $showsDocumentImport) {
        // 「导入书籍或书源」同时接收本地书（PDF / EPUB / TXT）和书源（JSON / JS / 香色 xbs）。
        LocalDocumentImportPicker(allowedContentTypes: SourceImportFileTypes.bookOrSourceContentTypes, allowsMultipleSelection: true,
            onPick: { result in
                showsDocumentImport = false
                switch result {
                case .success(let urls): for url in urls { handleOpenURL(url) }
                case .failure(let error): appState.showToast(String(localized: "文件选择失败：\(error.localizedDescription)"))
                }
            }, onCancel: { showsDocumentImport = false })
    }
    .sheet(isPresented: $showsSourceQRScanner, onDismiss: handleDismissedSourceQRScanner) {
        SourceQRCodeScannerSheet { scannedText in
            pendingScannedSourceText = scannedText
        }
    }
    .overlay(alignment: .bottom) { publicationImportBanner }
    .alert("本地书籍", isPresented: Binding(get: { localBookLibrary.errorMessage != nil }, set: { if !$0 { localBookLibrary.errorMessage = nil } })) {
        Button("确定", role: .cancel) { localBookLibrary.errorMessage = nil }
    } message: { Text(localBookLibrary.errorMessage ?? "") }
    .task {
        // 推荐空闲预取：ViewModel 内延迟并按保守条件判定（授权/间隔/Wi-Fi），
        // 这里只负责启动后挂一次；UI 测试不发预取请求。
        if !isUITesting {
            recommendationViewModel.scheduleIdlePrefetch()
        }
        await localBookLibrary.load()
        #if DEBUG
        if isUITesting && ProcessInfo.processInfo.arguments.contains("-ui-test-local-reading-fixture") {
            do { try await AppSkinLocalReadingFixture.seed(into: localBookLibrary) }
            catch { localBookLibrary.errorMessage = "本地阅读测试数据加载失败：\(error.localizedDescription)" }
        }
        #endif
        openPendingSpotlightItem()
        scheduleSpotlightReindex()
    }
    .sourceScriptToastHost(container.sourceScriptToastCenter)
    .fullScreenCover(item: $historyLocalReader, onDismiss: { historyRefreshRevision += 1 }) { presentation in
        localReader(for: presentation)
    }
    .sheet(item: $discoverDetailBook, onDismiss: {
        recommendationViewModel.noteDetailReturned()
    }) { item in
        CompatibleNavigationRoot {
            makeBookDetailView(item, allowsRootFullScreenBack: true, presentsReadersFullScreen: true)
        }
        .appContainerEnvironment(container)
        .environmentObject(container.sourceAuthCoordinator)
    }
    .sheet(item: $recommendAuthorSearch) { presentation in
        CompatibleNavigationRoot {
            makeAuthorSearchView(author: presentation.author)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(String(localized: "关闭")) {
                            recommendAuthorSearch = nil
                        }
                    }
                }
        }
        .appContainerEnvironment(container)
        .environmentObject(container.sourceAuthCoordinator)
    }
    // 详情里点「开始收听」（或目录点章节）只置会话的 isFullPlayerPresented，
    // 播放页 cover 挂在根视图、会被在场的详情 sheet 挡住。请求到达时先关
    // 详情 sheet，cover 绑定在 sheet 关闭后才变 true（见策略注释）。
    .onChangeCompat(of: audioBookSession.isFullPlayerPresented) { presented in
        if AudioPlayerPresentationPolicy.shouldDismissDiscoverDetail(
            isFullPlayerPresented: presented,
            hasDiscoverDetail: discoverDetailBook != nil
        ) {
            recommendationViewModel.noteDetailPositiveAction()
            discoverDetailBook = nil
        }
    }
    // 本地阅读器以全屏模态覆盖根视图时，播放页由本地阅读器自己按会话状态呈现；
    // 这里在本地阅读器打开期间让出 cover，避免两个 fullScreenCover 冲突（深链“回到播放页”）。
    .fullScreenCover(isPresented: readAloudFullPlayerBinding) {
        AudioBookPlayerModalView(sessionStore: readAloudSession)
            .appContainerEnvironment(container)
    }
    .fullScreenCover(isPresented: audioBookFullPlayerBinding) {
        if let activeAudioVM = audioBookSession.activeViewModel {
            CompatibleNavigationRoot {
                AudioBookPlayerView(viewModel: activeAudioVM)
            }
            .appContainerEnvironment(container)
        }
    }
    .task {
            guard !didBootstrap else { return }
            didBootstrap = true
            defer {
                didCompleteBootstrap = true
                processExternalSourceFilesIfNeeded()
                openPendingSpotlightItem()
                scheduleSpotlightReindex()
            }
            if isUITesting, ProcessInfo.processInfo.arguments.contains("-ui-test-reset-navigation") {
                // Background/foreground UI cases persist SceneStorage independently
                // of their isolated databases. Only those fixtures request a reset.
                rootNavigationPathSnapshot = ""
            } else {
                navigationCoordinator.restorePath(from: rootNavigationPathSnapshot)
            }
            migrateLegacySettingsIfNeeded()
            // 进度修复要扫一遍全部进度行；和首次读书架同时跑，书架不用等它。
            // 修复通常为 0（只修旧版本留下的坏数据），真修了再重读一次书架。
            let sanitizeUseCase = container.sanitizeReadingDataUseCase
            async let repairs = isUITesting ? 0 : sanitizeUseCase.executeCriticalProgressRepairs()
            await bookshelfViewModel.load()
            let criticalProgressRepairCount = await repairs
            if criticalProgressRepairCount > 0 {
                await bookshelfViewModel.load()
            }
            // 对标安卓 SearchViewModel.init：从书架加载匹配键集合
            searchViewModel.updateBookshelfKeys(from: bookshelfViewModel.books)
            recommendationViewModel.updateBookshelfStatus(from: bookshelfViewModel.books)
            if isUITesting {
                if usesDiscoverUITestFixture {
                    await loadDiscoverUITestFixture()
                }
                if usesReadingUITestFixture {
                    await loadReadingUITestFixture()
                    #if DEBUG
                    let args = ProcessInfo.processInfo.arguments
                    if let index = args.firstIndex(of: "-ui-test-feedback-shelf-count"), index + 1 < args.count,
                       let count = Int(args[index + 1]), (1...40).contains(count) {
                        do {
                            try await C15ReadingFlowFixture.seedFeedbackShelf(count: count, repository: container.progressRepository)
                            await bookshelfViewModel.load()
                        } catch { appState.showToast(String(localized: "反馈测试书架加载失败")) }
                    }
                    #endif
                }
                if usesComicUITestFixture {
                    await loadComicUITestFixture()
                }
                if usesAliceHouseToastUITestFixture {
                    await loadAliceHouseToastUITestFixture()
                }
                searchViewModel.loadHistories()
                return
            }
            Task { [weak container] in
                guard let container else { return }
                do {
                    // 真装了示例书时 PromoteBookToBookshelfUseCase 会发 bookshelfDidChange 触发重载；
                    // 已装过时什么都没变，不再无条件重载（冷启动多出一次全量加载）。
                    try await container.builtinSampleBooks.installIfNeeded()
                } catch {
                    container.logger.log("builtin samples failed: \(error.localizedDescription)", category: "bookshelf")
                    appState.showToast(String(localized: "示例书籍安装失败，不影响导入和阅读其他书籍"))
                }
                searchViewModel.loadHistories()
            }
            Task { [weak container] in
                guard let container else { return }
                // 后台静默执行一次性旧缓存自愈与进度结构修复，仅写 storage 日志，不打扰用户。
                _ = await container.sanitizeReadingDataUseCase.execute()
            }
        }
        .onChangeCompat(of: homeMode) { mode in
            if mode != .recommend {
                enteredRecommendFromDrawer = false
            }
            if mode == .bookshelf {
                discoverViewModel.cancelActiveLoads()
            } else {
                isBookshelfEditing = false
                if mode == .discover, discoverDismissOffset != 0 {
                    withAnimation(AppMotion.navigation(reduceMotion: reduceMotion)) {
                        discoverDismissOffset = 0
                    }
                }
            }
            if drawerController.isOpen {
                closeDrawer(animated: false)
            }
        }
        .onChangeCompat(of: homeDockModeRaw) { _ in
            if !homeDockEnabled, homeMode == .settings || homeMode == .stats {
                homeMode = .bookshelf
            }
        }
        .onChangeCompat(of: drawerMenuConfigurationJSON) { _ in
            reconcileSelectedShelfWithDrawerMenu()
        }
        // 对标安卓：书架成员或书名/作者键变化时同步更新搜索页的 bookshelf 匹配集合
        .onChangeCompat(of: bookshelfViewModel.identityRevision) { _ in
            searchViewModel.updateBookshelfKeys(from: bookshelfViewModel.books)
            recommendationViewModel.updateBookshelfStatus(from: bookshelfViewModel.books)
        }
        // 书源库变化（删除/导入/启用）后同步刷新发现页书源列表，
        // 否则切换书源里还留着已删除的书源
        .onReceive(sourceLibraryViewModel.$sources.dropFirst()) { _ in
            guard discoverViewModel.hasLoadedSourceCatalog else { return }
            Task {
                await discoverViewModel.refreshSourceCatalog()
            }
        }
        .onReceive(sourceLibraryViewModel.$importPreview.combineLatest(sourceLibraryViewModel.$isImporting)) { preview, importing in
            guard ExternalSourceImportPreviewGate.shouldAttemptResume(
                hasPendingFiles: !externalSourceFiles.isEmpty,
                hasPreview: preview != nil,
                isImporting: importing
            ) else { return }
            scheduleExternalSourceResume()
        }
        .onReceive(sourceLibraryViewModel.$isExternalImportPreviewPending) { pending in
            guard !pending, !externalSourceFiles.isEmpty else { return }
            scheduleExternalSourceResume()
        }
        .onChangeCompat(of: canPresentDeferredSiteManagerImportPreview) { ready in
            guard ready else { return }
            Task { @MainActor in
                await Task.yield()
                guard canPresentDeferredSiteManagerImportPreview else { return }
                navigationCoordinator.present(.siteManager)
            }
        }
        .onChangeCompat(of: discoverViewModel.isSourceSheetPresented) { isPresented in
            guard isPresented else { return }
            pendingDiscoverSourceAlias = discoverViewModel.selectedSource?.alias
        }
        .onChangeCompat(of: navigationCoordinator.route) { route in
            rootNavigationPathSnapshot = navigationCoordinator.encodedPathSnapshot()
            if route != .discoverSourcePicker {
                sourcePickerSettingsAlias = nil
            }
            if route != .readingHistory {
                historyStatsPresentationID = nil
            }
        }
        .onOpenURL { url in
            handleOpenURL(url)
        }
        // UI 测试启动参数：测试目标用 iOS Simulator SDK 编译，不能调 Process/simctl，
        // 改由这里读取环境变量把 URL scheme 喂给同一套 handleOpenURL 逻辑。
        .task(id: didCompleteBootstrap) {
            guard isUITesting, didCompleteBootstrap, !didHandleBootDeeplink else { return }
            guard let raw = ProcessInfo.processInfo.environment["MTSK_UI_TEST_BOOT_DEEPLINK"],
                  let url = URL(string: raw) else { return }
            didHandleBootDeeplink = true
            handleOpenURL(url)
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            handleSpotlightActivity(activity)
        }
        .onChangeCompat(of: bookshelfViewModel.booksRevision) { _ in
            scheduleSpotlightReindex()
        }
        .onChangeCompat(of: localBookLibrary.books) { _ in
            scheduleSpotlightReindex()
        }
        .sheet(item: $quickGroupMoveTarget) { target in
            BookshelfGroupNameEditor(
                title: String(localized: "新建分组"),
                saveTitle: String(localized: "创建并移入"),
                onSave: { name in try await createGroupAndMove(name: name, target: target) }
            )
        }
        .onAppear { PerfTrace.markOnce("coldStart.rootAppear") }
        .sheet(item: $pendingConfigurationImport, onDismiss: processExternalSourceFilesIfNeeded) { pending in
            NavigationView {
                ConfigTransferView(
                    initialFileURL: pending.url,
                    onResetAllData: { try await AppDataReset.perform(using: container) }
                )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(String(localized: "关闭")) { pendingConfigurationImport = nil }
                        }
                    }
            }
            .navigationViewStyle(.stack)
        }
        .onReceive(NotificationCenter.default.publisher(for: ReaderContentFilterStore.didAutoDisableRulesNotification)) { note in
            guard let names = note.userInfo?["names"] as? [String], !names.isEmpty else { return }
            let message = ReaderContentFilterStore.autoDisabledMessage(names: names)
            withAnimation(AppMotion.standard) { filterRuleToast = message }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard filterRuleToast == message else { return }
                withAnimation(AppMotion.standard) { filterRuleToast = nil }
            }
        }
        .overlay(alignment: .bottom) {
            if let filterRuleToast {
                AppToastBanner(message: filterRuleToast)
                    .padding(.bottom, 28)
                    .padding(.horizontal, 16)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            PerfTrace.mark("memoryWarning")
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            PerfTrace.mark("background")
        }
        .pageLifecycleLog("RootView") {
            "mode=\(homeMode.rawValue) books=\(bookshelfViewModel.books.count) sources=\(discoverViewModel.sources.count)"
        }
        // ★ t7: 接收 JSRuntime 发出的禁用/删除书源通知，执行实际数据库操作
        .onReceive(NotificationCenter.default.publisher(for: .legadoDisableSourceRequested)) { notification in
            appState.handleSourceMutationNotification(
                notification,
                action: .disable,
                container: container,
                sourceLibraryViewModel: sourceLibraryViewModel,
                discoverViewModel: discoverViewModel
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .legadoDeleteSourceRequested)) { notification in
            appState.handleSourceMutationNotification(
                notification,
                action: .delete,
                container: container,
                sourceLibraryViewModel: sourceLibraryViewModel,
                discoverViewModel: discoverViewModel
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookshelfDidChange)) { notification in
            recommendationViewModel.noteDetailPositiveAction()
            let event = BookshelfChangeEvent.decode(from: notification)
            container.readingWidgets?.refresh()
            bookshelfViewModel.requestChange(event) { _ in
                container.logger.log(
                    "bookshelfDidChange synced event=\(event) books=\(bookshelfViewModel.books.count)",
                    category: "bookshelf"
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .mtskOpenAppDeepLink)) { notification in
            guard let url = notification.object as? URL else { return }
            handleOpenURL(url)
        }
        .environment(\.appSkin, skinStore.skin)
        // Observe the selected theme here so controls update without relaunching.
        .tint(skinStore.theme.palette.optional(.appTint))
        .readerSystemStatusBarHost(
            defaultColorScheme: rootDefaultColorScheme,
            isFullPlayerPresented: readAloudSession.isFullPlayerPresented || audioBookSession.isFullPlayerPresented
        )
        .overlay(alignment: .bottomLeading) {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-test-skin-state") {
                RootSkinStateDiagnosticProbe(
                    bookshelfViewModel: bookshelfViewModel,
                    searchViewModel: searchViewModel,
                    rootObjectIDs: [
                        ObjectIdentifier(bookshelfViewModel), ObjectIdentifier(discoverViewModel),
                        ObjectIdentifier(sourceLibraryViewModel), ObjectIdentifier(searchViewModel),
                        ObjectIdentifier(navigationCoordinator), ObjectIdentifier(appState),
                        ObjectIdentifier(localBookLibrary)
                    ].map { String(describing: $0) },
                    listeningSessionID: String(describing: ObjectIdentifier(readAloudSession))
                )
            }
            #endif
        }
    }

    /// 抽屉和透明页面共用固定底图。系统标签页内也要绘制，避免被 TabView 的背景挡住。
    /// 传入 `fixedSize` 时不忽略安全区，供无悬浮栏发现页滑入层复用。
    @ViewBuilder
    private func homeBackdrop(fixedSize: CGSize? = nil) -> some View {
        if HomeHeaderAppearanceKind.active.usesPaperBackdrop {
            DengxiaBackdrop(fixedSize: fixedSize)
        } else if fixedSize != nil {
            InkPaper.pageCanvas
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            InkPaper.pageCanvas.ignoresSafeArea()
        }
    }

    @ViewBuilder
    private func homeRootPage(size: CGSize, insets: EdgeInsets) -> some View {
        if #available(iOS 26.0, *), homeDockEnabled {
            HomeDockView(
                mode: $homeMode,
                items: visibleHomeDockItems,
                barVisible: isHomeDockChromeVisible,
                dockVisibility: drawerController.dockVisibility,
                themeIdentity: skinStore.renderIdentity,
                onSearch: { presentSearch() },
                importActions: homeImportActions
            ) { page in
                homePage(tab: page, screenSize: size, insets: insets)
                    .background { homeBackdrop() }
                    .tint(skinStore.theme.palette.optional(.appTint))
                    .id(skinStore.renderIdentity)
            }
        } else {
            // 不再对整页挂 `.animation(..., value: homeMode)` 交叉淡化：
            // 无悬浮栏模式下发现页由 `legacyHomePage` 独立不透明右滑推入，避免双顶栏重影与书封透底残影。
            homePage(tab: nil, screenSize: size, insets: insets)
        }
    }

    /// 系统标签各自持有页面，拖动透镜时不替换正在浏览的内容。旧首页共用一个容器并保留书架。
    @ViewBuilder
    private func homePage(tab: HomeMode?, screenSize: CGSize, insets: EdgeInsets) -> some View {
        let page = tab ?? homeMode
        if let tab, !isBookshelfEditing {
            nativeHomePage(tab: tab, screenSize: screenSize, insets: insets)
        } else {
            legacyHomePage(tab: tab, page: page, screenSize: screenSize, insets: insets)
        }
    }

    /// iOS 26 原生标签页：页面根直接是各自的 ScrollView / List，不再套 ZStack / VStack。
    /// 系统才能把这些滚动视图识别为主滚动视图，启用标签栏最小化、内容透到玻璃后面与底部安全区。
    private func nativeHomePage(tab: HomeMode, screenSize: CGSize, insets: EdgeInsets) -> some View {
        let topInset = insets.top
        // 原生悬浮标签栏也按旧 Dock 的 84pt 占位给底部留白，页面本身透明铺到屏幕底，
        // 滚动内容才能从玻璃标签栏后面穿过，而不是只露出一条页面底色。
        let bottomInset = insets.bottom + 84
        return Group {
            switch tab {
            case .bookshelf:
                bookshelfPageContent(screenSize: screenSize, topInset: topInset, bottomInset: bottomInset,
                                     scrollHeader: AnyView(dockHeaderContent(for: .bookshelf)))
            case .discover:
                discoverPageContent(bottomInset: bottomInset, topInset: topInset,
                                    scrollHeader: AnyView(dockHeaderContent(for: .discover)))
            case .recommend:
                RecommendedBooksPage(
                    viewModel: recommendationViewModel,
                    onSelectBook: { discoverDetailBook = $0 },
                    onSearchAuthor: { recommendAuthorSearch = RootAuthorSearchPresentation(author: $0) },
                    onExit: recommendExitAction,
                    bottomSafeAreaInset: insets.bottom,
                    topContentInset: topInset
                )
                .pageLifecycleLog("RecommendedBooksPage") {
                    "branch=nativeTab width=\(Int(screenSize.width)) topInset=\(Int(topInset))"
                }
            case .stats:
                statsPageContent(bottomInset: bottomInset, topInset: topInset,
                                 scrollHeader: AnyView(dockHeaderContent(for: .stats)))
            case .settings:
                settingsPageContent(bottomInset: bottomInset, topInset: topInset, showsDockHeader: true)
            }
        }
        .background(HomeHeaderAppearanceKind.active.hasTransparentPageBackground ? Color.clear : InkPaper.pageCanvas)
        .ignoresSafeArea(.container, edges: .bottom)
    }

    /// 旧布局（iOS < 26、手动关闭悬浮栏）或原生书架编辑态。
    /// 无悬浮栏模式（`tab == nil`）把发现页拆为独立不透明页面从右侧推入：
    /// 书架与发现各自持有完整顶栏与画布，杜绝双顶栏叠影、高度跳动与书封透底残影。
    private func legacyHomePage(tab: HomeMode?, page: HomeMode, screenSize: CGSize, insets: EdgeInsets) -> some View {
        let isStandaloneLegacy = (tab == nil)
        let bottomInset: CGFloat = insets.bottom
        let pageHeight: CGFloat? = isStandaloneLegacy ? screenSize.height + insets.bottom : nil
        let slidesDiscover = DiscoverHeaderPolicy.usesOpaqueTrailingSlide(
            isStandaloneLegacy: isStandaloneLegacy,
            reduceMotion: reduceMotion
        )
        let isShowingDiscover = (page == .discover)
        let discoverDismissProgress: CGFloat = (slidesDiscover && isShowingDiscover && screenSize.width > 0)
            ? min(max(discoverDismissOffset / screenSize.width, 0), 1)
            : 0

        return ZStack(alignment: .topLeading) {
            Group {
                if page == .recommend {
                    RecommendedBooksPage(
                        viewModel: recommendationViewModel,
                        onSelectBook: { discoverDetailBook = $0 },
                        onSearchAuthor: { recommendAuthorSearch = RootAuthorSearchPresentation(author: $0) },
                        onExit: recommendExitAction,
                        bottomSafeAreaInset: bottomInset,
                        topContentInset: insets.top
                    )
                    .pageLifecycleLog("RecommendedBooksPage") {
                        "branch=legacyStandalone width=\(Int(screenSize.width)) topInset=\(Int(insets.top))"
                    }
                } else if isStandaloneLegacy {
                    ZStack(alignment: .topLeading) {
                        // 底层固定为书架（经典两段顶栏：书架 | 发现）；切入发现页时保持自身顶栏与书架状态并轻微左移视差。
                        VStack(spacing: 0) {
                            homeHeader(
                                for: .bookshelf,
                                screenWidth: screenSize.width,
                                isCoveredByDiscover: isShowingDiscover
                            )

                            bookshelfPageContent(
                                screenSize: screenSize,
                                topInset: 0,
                                bottomInset: bottomInset,
                                scrollHeader: nil
                            )
                            .allowsHitTesting(!isShowingDiscover)
                        }
                        .frame(width: screenSize.width, height: pageHeight)
                        .offset(x: slidesDiscover && isShowingDiscover ? -screenSize.width * 0.22 * (1 - discoverDismissProgress) : 0)
                        .overlay {
                            if slidesDiscover && isShowingDiscover {
                                Color.black.opacity(0.06 * (1 - discoverDismissProgress))
                                    .allowsHitTesting(false)
                                    .transition(.opacity)
                            }
                        }
                        .allowsHitTesting(!isShowingDiscover)
                        .accessibilityHidden(isShowingDiscover)

                        // 上层：发现页自带独立单行顶栏与不透明底，物理遮盖书架右滑推入（减弱动态效果时零重影瞬切）。
                        if isShowingDiscover {
                            VStack(spacing: 0) {
                                discoverLegacyHeader
                                discoverPageContent(bottomInset: bottomInset, topInset: 0, scrollHeader: nil)
                            }
                            .allowsHitTesting(!isLegacyDiscoverDismissing)
                            .frame(width: screenSize.width, height: pageHeight)
                            .background {
                                homeBackdrop(fixedSize: CGSize(
                                    width: screenSize.width,
                                    height: screenSize.height + insets.top + insets.bottom
                                ))
                                .frame(width: screenSize.width, height: pageHeight, alignment: .bottom)
                                .clipped()
                                .compositingGroup()
                                .shadow(
                                    color: .black.opacity(slidesDiscover ? 0.14 * (1 - discoverDismissProgress) : 0),
                                    radius: 16,
                                    x: -4,
                                    y: 0
                                )
                            }
                            .offset(x: slidesDiscover ? discoverDismissOffset : 0)
                            .transition(slidesDiscover ? .move(edge: .trailing) : .identity)
                            .onDisappear {
                                discoverDismissOffset = 0
                            }
                            .zIndex(1)
                        }
                    }
                    .clipped()
                    .animation(
                        slidesDiscover ? AppMotion.navigation(reduceMotion: false) : nil,
                        value: isShowingDiscover
                    )
                } else {
                    // 原生标签栏书架编辑态回落：每个 Tab 仅渲染自身页面。
                    VStack(spacing: 0) {
                        if page == .discover {
                            discoverLegacyHeader
                        } else if page != .settings {
                            homeHeader(for: page, screenWidth: screenSize.width)
                        }
                        switch page {
                        case .bookshelf:
                            bookshelfPageContent(screenSize: screenSize, topInset: 0, bottomInset: bottomInset, scrollHeader: nil)
                        case .discover: discoverPageContent(bottomInset: bottomInset, topInset: 0, scrollHeader: nil)
                        case .recommend:
                            RecommendedBooksPage(
                                viewModel: recommendationViewModel,
                                onSelectBook: { discoverDetailBook = $0 },
                                onSearchAuthor: { recommendAuthorSearch = RootAuthorSearchPresentation(author: $0) },
                                onExit: recommendExitAction,
                                bottomSafeAreaInset: bottomInset,
                                topContentInset: 0
                            )
                            .pageLifecycleLog("RecommendedBooksPage") {
                                "branch=legacyTab width=\(Int(screenSize.width)) topInset=0"
                            }
                        case .stats: statsPageContent(bottomInset: bottomInset, topInset: 0, scrollHeader: nil)
                        case .settings: settingsPageContent(bottomInset: bottomInset, topInset: 0, showsDockHeader: false)
                        }
                    }
                }
            }
            .frame(width: screenSize.width, height: pageHeight)
            .background(HomeHeaderAppearanceKind.active.hasTransparentPageBackground ? Color.clear : InkPaper.pageCanvas)
        }
        .frame(width: screenSize.width, height: pageHeight, alignment: .topLeading)
        .ignoresSafeArea(.container, edges: isStandaloneLegacy ? .bottom : [])
    }

    @ViewBuilder
    private func bookshelfPageContent(screenSize: CGSize, topInset: CGFloat, bottomInset: CGFloat, scrollHeader: AnyView?) -> some View {
        BookshelfHomePane(
            viewModel: bookshelfViewModel,
            localLibrary: localBookLibrary,
            viewportWidth: screenSize.width,
            bottomSafeAreaInset: bottomInset,
            topContentInset: topInset,
            displayMode: bookshelfDisplayMode,
            selectedShelf: selectedShelf,
            customGroups: customGroups,
            isEditing: $isBookshelfEditing,
            navigationResetRevision: navigationCoordinator.resetRevision,
            onOpenDiscover: { homeMode = .discover },
            onShowPrimaryShelf: { selectedShelfRaw = BookshelfShelfSelection.primary.rawValue },
            onToast: { appState.showToast($0) },
            onToggleDisplayMode: {
                bookshelfDisplayModeRaw = (bookshelfDisplayMode == .cover ? BookshelfDisplayMode.list : .cover).rawValue
            },
            onCreateGroupAndMoveOnline: { quickGroupMoveTarget = .online($0) },
            onCreateGroupAndMoveLocal: { quickGroupMoveTarget = .local($0) },
            authorSearchFactory: { author in
                AnyView(makeAuthorSearchView(author: author))
            },
            detailFactory: { item, opensSourceSwitch, onSourceSwitchCompleted in
                makeBookshelfDetailView(item, autoPresentSourceSwitch: opensSourceSwitch,
                                       onSourceSwitchCompleted: onSourceSwitchCompleted)
            },
            readerFactory: { item, onSourceSwitch in readerDestination(for: item, onSourceSwitch: onSourceSwitch) },
            opensOutsideNavigation: { presentAudioBookIfNeeded($0) },
            onDelete: { pendingBookshelfDeletion = $0 },
            scrollHeader: scrollHeader,
            onActivePresentationChange: { hasActiveBookshelfPresentation = $0 }
        )
        .alert(
            "从书架删除《\(pendingBookshelfDeletion?.title ?? "")》？",
            isPresented: Binding(
                get: { pendingBookshelfDeletion != nil },
                set: { if !$0 { pendingBookshelfDeletion = nil } }
            ),
            presenting: pendingBookshelfDeletion
        ) { item in
            Button("取消", role: .cancel) { pendingBookshelfDeletion = nil }
            Button("删除", role: .destructive) {
                pendingBookshelfDeletion = nil
                Task { await bookshelfViewModel.remove(bookID: item.bookID) }
            }
        } message: { _ in
            Text("阅读进度、书签、自定义封面与简介会一起删除，且无法恢复。")
        }
    }

    private func discoverPageContent(bottomInset: CGFloat, topInset: CGFloat, scrollHeader: AnyView?) -> some View {
        DiscoverView(
            viewModel: discoverViewModel,
            bottomSafeAreaInset: bottomInset,
            topContentInset: topInset,
            onManageSources: { navigationCoordinator.present(.siteManager) },
            onSearch: { query, sourceID in presentSearch(query: query, sourceID: sourceID) },
            onSelectBook: { discoverDetailBook = $0 },
            onOpenCollectionList: { entry in
                navigationCoordinator.push(.discoverCollectionList(entry: entry))
            },
            scrollHeader: scrollHeader
        )
    }

    private func statsPageContent(bottomInset: CGFloat, topInset: CGFloat, scrollHeader: AnyView?) -> some View {
        ReadingStatsPage(
            viewModel: readingStatsViewModel,
            embedsInHome: true,
            bottomSafeAreaInset: bottomInset,
            topContentInset: topInset,
            scrollHeader: scrollHeader
        )
    }

    private func settingsPageContent(bottomInset: CGFloat, topInset: CGFloat, showsDockHeader: Bool) -> some View {
        MeTabView(
            viewModel: homeMeViewModel,
            initialDestination: nil,
            localLibrary: localBookLibrary,
            sourceLibrary: sourceLibraryViewModel,
            onNavigate: openFromSettings,
            embedsInHome: true,
            bottomSafeAreaInset: bottomInset,
            topContentInset: topInset,
            showsDockHeader: showsDockHeader
        )
    }

    private var visibleHomeDockItems: [HomeDockItemID] {
        HomeDockConfiguration.decoded(from: dockConfigRaw).visibleItems
    }

    /// 五页（书架/发现/推荐/统计/设置）共用的悬浮顶栏说明（设置页在 `MeTabView`、推荐页在 `RecommendedBooksPage` 直接复用 `HomeDockHeader`）。
    /// 全部复用 `HomeDockHeader` 统一 36pt 第一行行高与 38pt 标题字号，切页零跳动。
    @ViewBuilder
    private func dockHeaderContent(for page: HomeMode) -> some View {
        VStack(spacing: 0) {
            switch page {
            case .bookshelf:
                // 与上游一致：书架顶栏右上角为「+」导入菜单（复用 HomeImportMenuItems），左侧保留滑动抽屉；
                // 问候副标题独立位于标题行下方，并按本地时段动态切换。
                HomeDockHeader(title: String(localized: "书架"), showsDynamicGreeting: true) {
                    Menu {
                        HomeImportMenuItems(actions: homeImportActions)
                    } label: {
                        HomeDockHeaderCircleIcon(systemImage: "plus")
                    }
                    .accessibilityLabel("导入书籍或书源")
                    .accessibilityIdentifier("root.siteManager.button")
                }
            case .discover:
                HomeDockHeader(title: String(localized: "发现"), prioritizesSingleLineTitle: true) {
                    discoverDockHeaderTrailing
                }
            case .stats:
                HomeDockHeader(title: String(localized: "home.mode.stats", defaultValue: "统计"))
            case .recommend:
                HomeDockHeader(title: String(localized: "home.mode.recommend", defaultValue: "推荐"))
            case .settings:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    /// 开启底部悬浮栏时的发现页单行顶栏右侧（方案 C）：
    /// 复用 `HomeDockHeader` 的标题行骨架，右侧仅提供组合玻璃（书源切换胶囊 + 登录/更多融合胶囊；底栏关闭搜索时自动补位 🔍）。
    private var discoverDockHeaderTrailing: some View {
        let showsSearch = DiscoverHeaderPolicy.showsSearchButton(
            isDockMode: true,
            dockHasSearch: visibleHomeDockItems.contains(.search)
        )
        return DiscoverDockHeaderTrailingContainer {
            AppGlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    discoverSourceSwitchCapsule
                    discoverHeaderActionPill(
                        showsSearch: showsSearch,
                        searchAccessibilityID: "home.dock.header.search"
                    )
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(2)
                }
            }
        }
    }

    /// 关闭底部悬浮栏时的发现页独立顶栏（方案 C 无标题变体）：
    /// 省略「发现」二字给书源名留出宽裕空间：左侧返回圆钮 + 书源切换胶囊 + 右侧融合工具组（含搜索/登录/更多）。
    private var discoverLegacyHeader: some View {
        let showsSearch = DiscoverHeaderPolicy.showsSearchButton(
            isDockMode: false,
            dockHasSearch: false
        )
        return AppGlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    guard !isDiscoverBackGuarded(trigger: "button") else { return }
                    homeMode = .bookshelf
                } label: {
                    HomeDockHeaderCircleIcon(systemImage: "chevron.left", fontSize: 16, weight: .semibold)
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityLabel("返回书架")
                .accessibilityIdentifier("root.discover.back.button")
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)

                discoverSourceSwitchCapsule

                Spacer(minLength: 4)

                discoverHeaderActionPill(
                    showsSearch: showsSearch,
                    searchAccessibilityID: "root.search.button"
                )
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
            }
        }
        .frame(minHeight: 48)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    /// 发现页单行顶栏共用的书源切换胶囊：固定带 `chevron.up.chevron.down` 切换指示，点开底部半屏滑选小窗。
    private var discoverSourceSwitchCapsule: some View {
        Button {
            discoverViewModel.isSourceSheetPresented = true
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: DiscoverHeaderPolicy.sourceLabel(discoverSourceName))
                    .modifier(InkDiscoverTitleFont())
                    .foregroundStyle(InkPaper.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(InkPaper.secondaryText)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .frame(height: homeDockHeaderRowHeight)
            .homeHeaderGlassCapsule(interactive: true)
            .appControlTarget()
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel("当前书源\(discoverSourceName)，切换书源")
        .accessibilityIdentifier(discoverSourceIdentifier)
        .reservesHomeSwipe()
    }

    /// 发现页右侧单组融合玻璃工具胶囊：按状态收敛为 `[⋯]`、`[👤 | ⋯]`、`[🔍 | ⋯]` 或 `[🔍 | 👤 | ⋯]`。
    private func discoverHeaderActionPill(showsSearch: Bool, searchAccessibilityID: String) -> some View {
        HStack(spacing: 0) {
            if showsSearch {
                Button {
                    presentSearch()
                } label: {
                    discoverHeaderPillSlot { Image(systemName: "magnifyingglass") }
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityLabel("搜索")
                .accessibilityIdentifier(searchAccessibilityID)

                discoverHeaderPillDivider
            }

            DiscoverSourceLoginButton(
                source: discoverViewModel.selectedSource,
                container: container,
                viewModel: discoverViewModel,
                authCoordinator: container.sourceAuthCoordinator
            ) { source in
                discoverHeaderPillSlot {
                    SourceLoginStatusLabel(source: source, iconOnly: true, showsStatusDot: true)
                }
            } trailing: {
                discoverHeaderPillDivider
            }

            DiscoverHeaderMenu(
                viewModel: discoverViewModel,
                sourceAlias: discoverViewModel.selectedSource?.alias,
                openSettings: { navigationCoordinator.present(.sourceDetail(alias: $0)) },
                manageSources: { navigationCoordinator.present(.siteManager) }
            )
            .frame(width: 44, height: 44)
        }
        .frame(height: homeDockHeaderRowHeight)
        .homeHeaderGlassCapsule()
        .reservesHomeSwipe()
    }

    private func discoverHeaderPillSlot<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(.system(size: 15.5, weight: .semibold))
            .foregroundStyle(InkPaper.primaryText)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var discoverHeaderPillDivider: some View {
        Rectangle()
            .fill(InkPaper.separator)
            .frame(width: 0.5, height: 16)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func homeHeader(
        for page: HomeMode,
        screenWidth: CGFloat,
        isCoveredByDiscover: Bool = false
    ) -> some View {
        let metrics = RootHomeHeaderMetrics(screenWidth: screenWidth)

        if HomeHeaderAppearanceKind.active.headerStyle == .dengxia {
            dengxiaHomeHeader(
                for: page,
                metrics: metrics,
                isCoveredByDiscover: isCoveredByDiscover
            )
        } else {
            ZStack {
                homeModePicker(
                    metrics: metrics,
                    isCoveredByDiscover: isCoveredByDiscover
                )

                HStack(spacing: metrics.iconSpacing) {
                    homeHeaderLeading(for: page, metrics: metrics)
                    Spacer()
                    homeHeaderTrailing(metrics: metrics)
                }
            }
            .frame(minHeight: metrics.bookshelfMinHeight)
            .padding(.horizontal, metrics.bookshelfHorizontalPadding)
            .padding(.top, metrics.bookshelfTopPadding)
            .padding(.bottom, metrics.bookshelfBottomPadding)
        }
    }

    private func dengxiaHomeHeader(
        for page: HomeMode,
        metrics: RootHomeHeaderMetrics,
        isCoveredByDiscover: Bool = false
    ) -> some View {
        ZStack {
            homeModePicker(
                metrics: metrics,
                isCoveredByDiscover: isCoveredByDiscover,
                segmentAccessibilityIdentifier: { "home.mode.\($0.accessibilityKey)" }
            )

            HStack(spacing: metrics.iconSpacing) {
                if page == .bookshelf {
                    homeImportMenuButton(metrics: metrics, tint: InkPaper.ink)
                }

                Spacer()

                homeHeaderTrailing(metrics: metrics, tint: InkPaper.ink)
            }
        }
        .frame(minHeight: 50)
        .padding(.horizontal, metrics.bookshelfHorizontalPadding)
        .padding(.top, 2)
    }

    /// 首页顶部分段选择器：无悬浮栏切入发现页时以无过渡事务立刻卸载原生 `UISegmentedControl`，
    /// 销毁 iOS 26+ 系统抬升的液态玻璃选区透镜，防止透镜穿透上层发现页造成约 0.35s 闪烁。
    private func homeModePicker(
        metrics: RootHomeHeaderMetrics,
        isCoveredByDiscover: Bool,
        segmentAccessibilityIdentifier: ((HomeMode) -> String)? = nil
    ) -> some View {
        let width = metrics.modePickerWidth
        return Group {
            if isCoveredByDiscover {
                HStack(spacing: 0) {
                    ForEach(visibleHomeModes) { mode in
                        Text(mode.title)
                            .appChromeFont(size: 13.5, weight: mode == .discover ? .semibold : .medium)
                            .foregroundStyle(InkPaper.primaryText.opacity(mode == .discover ? 0.9 : 0.65))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background {
                                if mode == .discover {
                                    Capsule(style: .continuous)
                                        .fill(InkPaper.surface.opacity(0.85))
                                        .padding(2)
                                }
                            }
                    }
                }
                .frame(width: width, height: 32)
                .background(Capsule(style: .continuous).fill(InkPaper.fieldFill))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            } else {
                AppSegmentedControl(
                    options: visibleHomeModes.map { (value: $0, title: $0.title) },
                    selection: $homeMode,
                    style: .surface,
                    height: 34,
                    accessibilityIdentifier: "home.mode.picker",
                    segmentAccessibilityIdentifier: segmentAccessibilityIdentifier,
                    providesSelectionFeedback: false
                )
                .frame(width: width)
            }
        }
        .transition(.identity)
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private func homeHeaderLeading(for page: HomeMode, metrics: RootHomeHeaderMetrics) -> some View {
        if page == .bookshelf {
            homeImportMenuButton(metrics: metrics)
        } else {
            Color.clear
                .frame(width: metrics.touchTarget, height: metrics.touchTarget)
                .accessibilityHidden(true)
        }
    }

    /// 书架顶栏的导入按钮（所有主题共用）：加号 + 共享导入菜单（复用底部导航栏的导入条目）。
    private func homeImportMenuButton(metrics: RootHomeHeaderMetrics, tint: Color = AppPalette.navigationTint) -> some View {
        Menu {
            HomeImportMenuItems(actions: homeImportActions)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: metrics.actionIconSize + 1, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: metrics.touchTarget, height: metrics.touchTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: "导入书籍或书源"))
        .accessibilityIdentifier("root.siteManager.button")
    }

    private var homeImportActions: HomeImportActions {
        HomeImportActions(
            onImportDocument: { showsDocumentImport = true },
            onScanSourceQRCode: { showsSourceQRScanner = true },
            onImportSourceFromClipboard: { importSourceFromClipboardFromHome() },
            onWiFiTransfer: { navigationCoordinator.present(.wifiTransfer) },
            onLANReading: { openLANReading() },
            showsLANProBadge: !allowsLANReading
        )
    }

    private func handleDismissedSourceQRScanner() {
        guard let scannedText = pendingScannedSourceText else { return }
        pendingScannedSourceText = nil
        presentSiteManagerAndImportSource(
            loadingMessage: String(localized: "正在解析二维码书源…"),
            failureFallback: String(localized: "二维码书源导入失败"),
            presentBeforeParse: false
        ) {
            await sourceLibraryViewModel.importFromScannedText(scannedText)
        }
    }

    private func importSourceFromClipboardFromHome() {
        #if canImport(UIKit)
        let validation = SourceImportLinkParser.validatedClipboardText(UIPasteboard.general.string)
        guard let raw = validation.text else {
            appState.showToast(validation.errorMessage ?? String(localized: "剪贴板为空"))
            return
        }
        presentSiteManagerAndImportSource(
            loadingMessage: String(localized: "正在解析剪贴板书源…"),
            failureFallback: String(localized: "剪贴板书源导入失败"),
            presentBeforeParse: false
        ) {
            await sourceLibraryViewModel.importFromURL(raw)
        }
        #else
        appState.showToast(String(localized: "当前平台不支持剪贴板导入"))
        #endif
    }

    private var isAtHomeIdleForSiteManagerPresentation: Bool {
        navigationCoordinator.path.isEmpty
            && navigationCoordinator.route == nil
            && !isBookshelfEditing
            && !discoverViewModel.isSourceSheetPresented
            && !sourcePickerSheetOnScreen
            && !hasActiveBookshelfPresentation
            && historyLocalReader == nil
            && historyLocalOpeningBookID == nil
            && discoverDetailBook == nil
            && !readAloudSession.isFullPlayerPresented
            && !audioBookSession.isFullPlayerPresented
            && !showsSourceQRScanner
            && !showsDocumentImport
            && pendingExternalBackup == nil
            && pendingConfigurationImport == nil
            && pendingExternalLayoutPreset == nil
            && pendingExternalLayoutTrial == nil
            && skinStore.pendingImport == nil
            && voicePackCoordinator.pendingImport == nil
            && lanReadingPaywallFeature == nil
    }

    private var canPresentDeferredSiteManagerImportPreview: Bool {
        sourceLibraryViewModel.isExternalImportPreviewPending
            && sourceLibraryViewModel.importPreview != nil
            && !sourceLibraryViewModel.isImporting
            && isAtHomeIdleForSiteManagerPresentation
    }

    /// 复用书源管理页现有的导入预览确认弹窗，避免首页再复制一份解析预览宿主。
    private func presentSiteManagerAndImportSource(
        loadingMessage: String,
        failureFallback: String,
        resetsNavigationPath: Bool = false,
        presentBeforeParse: Bool = true,
        operation: @escaping @MainActor () async -> Bool?
    ) {
        guard !isSourceImportChannelBusy else {
            appState.showToast(String(localized: "正在处理书源导入，请稍候…"))
            return
        }
        if presentBeforeParse {
            if resetsNavigationPath {
                navigationCoordinator.resetPath()
            }
            navigationCoordinator.present(.siteManager)
        }
        Task { @MainActor in
            appState.showToast(loadingMessage)
            guard let parsed = await operation() else { return }
            if parsed {
                if !presentBeforeParse {
                    let isAlreadyInSiteManager = navigationCoordinator.route == .siteManager
                        && !hasActiveBookshelfPresentation
                        && historyLocalReader == nil
                        && discoverDetailBook == nil
                        && !readAloudSession.isFullPlayerPresented
                        && !audioBookSession.isFullPlayerPresented
                    switch ExternalSourceImportPreviewGate.presentationAction(
                        isAlreadyInSiteManager: isAlreadyInSiteManager,
                        isAtHomeIdle: isAtHomeIdleForSiteManagerPresentation
                    ) {
                    case .alreadyInSiteManager:
                        sourceLibraryViewModel.isExternalImportPreviewPending = true
                    case .presentNow:
                        if resetsNavigationPath {
                            navigationCoordinator.resetPath()
                        }
                        navigationCoordinator.present(.siteManager)
                        sourceLibraryViewModel.isExternalImportPreviewPending = true
                    case .deferUntilHomeIdle:
                        sourceLibraryViewModel.isExternalImportPreviewPending = true
                        appState.showToast(String(localized: "书源已解析，返回首页或打开书源管理即可确认导入"))
                    }
                } else {
                    sourceLibraryViewModel.isExternalImportPreviewPending = true
                }
            } else {
                appState.showToast(sourceLibraryViewModel.notice?.message ?? failureFallback)
            }
        }
    }

    private func openFromSettings(_ route: AppRoute) {
        if route == .lanReading {
            openLANReading()
        } else {
            presentFromCurrentPage(route)
        }
    }

    /// 悬浮栏设置位于首页。侧栏推入的设置需保留原页面及搜索内容。
    private func presentFromCurrentPage(_ route: AppRoute) {
        guard case .meSettings? = navigationCoordinator.route else {
            navigationCoordinator.present(route)
            return
        }
        if RootNavigationMechanism.usesPathDrivenStack {
            navigationCoordinator.push(route)
        } else {
            settingsToolRoute = route
        }
    }

    @ViewBuilder
    private func libraryToolDestination(_ route: AppRoute) -> some View {
        switch route {
        case .siteManager:
            SiteManagerReplicaView(viewModel: sourceLibraryViewModel)
                .appContainerEnvironment(container)
        case .downloadManagement(let book):
            downloadManagementRouteView(book: book)
        case .readingHistory:
            makeReadingHistoryView()
        case .lanReading:
            LANReadingSheet(container: container)
        case .wifiTransfer:
            LocalWiFiTransferSheet(
                initialTab: .book,
                localLibrary: localBookLibrary
            )
        case .shelfGroups:
            let counts = shelfCounts
            BookshelfGroupManagerView(
                selectedShelf: selectedShelf,
                defaultShelfCount: counts.defaultCount,
                customShelfCounts: counts.customCounts,
                onSelectShelf: { shelf in
                    homeMode = .bookshelf
                    selectedShelfRaw = shelf.rawValue
                },
                onDeleteGroup: { groupID in
                    await deleteCustomGroup(groupID)
                }
            )
        case .drawerMenuEditor:
            DrawerMenuEditorView(customGroups: customGroups)
                .hidesNavigationBarCompat(false)
        default:
            EmptyView()
        }
    }

    private func openLANReading() {
        lanReadingAccessTask?.cancel()
        let gate = container.premiumGate
        if gate.allows(.lanReading) {
            presentFromCurrentPage(.lanReading)
            return
        }
        if gate.resolvedAccess(to: .lanReading) == false {
            lanReadingPaywallFeature = .lanReading
            return
        }
        lanReadingAccessTask = Task { @MainActor in
            defer { lanReadingAccessTask = nil }
            do {
                try await gate.requireResolved(.lanReading)
                presentFromCurrentPage(.lanReading)
            } catch is CancellationError {
                return
            } catch let required as PremiumRequiredError {
                lanReadingPaywallFeature = required.feature
            } catch {
                appState.showToast(error.localizedDescription)
            }
        }
    }

    @ViewBuilder
    private func homeHeaderTrailing(metrics: RootHomeHeaderMetrics, tint: Color = AppPalette.navigationTint) -> some View {
        AppTopBarIconButton(
            systemImage: "magnifyingglass",
            accessibilityLabel: String(localized: "搜索"),
            accessibilityIdentifier: "root.search.button",
            tint: tint,
            iconSize: metrics.actionIconSize
        ) {
            presentSearch()
        }
    }

    /// 独立的书源切换底部半屏弹窗宿主（避免与其他 `.sheet` 共挂同一层级导致低版本吞弹窗）。
    private var discoverSourcePickerSheetHost: some View {
        Color.clear
            .sheet(
                isPresented: $discoverViewModel.isSourceSheetPresented,
                onDismiss: handleSourcePickerSheetDismiss
            ) {
                sourcePickerSheet
            }
    }

    private func makeDiscoverSourcePicker(
        compactSheet: Bool,
        onOpenSourceSettings: @escaping (String) -> Void,
        onSelect: @escaping (SourceSummary) -> Void
    ) -> some View {
        DiscoverSourcePickerView(
            catalog: discoverViewModel.sourceCatalog,
            current: discoverViewModel.selectedSource.map { selected in
                discoverViewModel.sourceCatalog.summary(for: selected.alias) ?? SourceSummary(selected)
            },
            selectedAlias: pendingDiscoverSourceAlias,
            compactSheet: compactSheet,
            onOpenSourceSettings: { alias in
                if let selected = discoverViewModel.selectedSource, selected.alias == alias {
                    discoverViewModel.beginSettingsRoundTrip(for: selected)
                }
                onOpenSourceSettings(alias)
            }
        ) { source in
            pendingDiscoverSourceAlias = source.alias
            sourcePickerClosedAt = ProcessInfo.processInfo.systemUptime
            discoverViewModel.isSourceSheetPresented = false
            onSelect(source)
            discoverViewModel.startSourceSwitch(source)
        }
        .navigationTitle("切换书源")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            pendingDiscoverSourceAlias = discoverViewModel.selectedSource?.alias
        }
    }

    private var sourcePickerSheet: some View {
        CompatibleNavigationRoot {
            makeDiscoverSourcePicker(
                compactSheet: true,
                onOpenSourceSettings: { alias in
                    pendingSourcePickerSettingsAlias = alias
                    discoverViewModel.isSourceSheetPresented = false
                },
                onSelect: { _ in }
            )
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        discoverViewModel.isSourceSheetPresented = false
                    }
                }
            }
        }
        .appContainerEnvironment(container)
        .discoverSheetDetents(showsDragIndicator: true)
        .onAppear { sourcePickerSheetOnScreen = true }
    }

    private func handleSourcePickerSheetDismiss() {
        sourcePickerClosedAt = ProcessInfo.processInfo.systemUptime
        if let alias = pendingSourcePickerSettingsAlias {
            pendingSourcePickerSettingsAlias = nil
            navigationCoordinator.present(.sourceDetail(alias: alias))
        }
        sourcePickerSheetOnScreen = false
    }

    private func sourceDetailDestination(alias: String) -> some View {
        SourceDetailLoader(
            alias: alias,
            library: sourceLibraryViewModel,
            initialSource: discoverViewModel.settingsSource
        )
        .id(alias)
        .appContainerEnvironment(container)
    }

    private var sourcePickerPage: some View {
        makeDiscoverSourcePicker(
            compactSheet: false,
            onOpenSourceSettings: { alias in
                if RootNavigationMechanism.usesPathDrivenStack {
                    // iOS 16.x：齿轮设置走根路由值注册，压在切换书源页之上。
                    navigationCoordinator.push(.sourceDetail(alias: alias))
                } else {
                    sourcePickerSettingsAlias = alias
                }
            },
            onSelect: { _ in
                // 选中就关页，不等新书源加载完：避免选择页停留时误触返回书架。
                sourcePickerSettingsAlias = nil
                navigationCoordinator.dismissPresentedRoute()
            }
        )
        .compatibleNestedNavigationDestination(item: $sourcePickerSettingsAlias) { alias in
            sourceDetailDestination(alias: alias)
        }
        .onDisappear {
            // iOS 16.x path 驱动：齿轮进入书源设置是压在切换书源页之上的根路由 push，
            // 此时选择页只是被盖住，不算关闭。
            guard !isSourceDetailCoveringSourcePicker else { return }
            guard sourcePickerSettingsAlias == nil else { return }
            discoverViewModel.isSourceSheetPresented = false
            // 点「<」或左滑关掉也一样记下：保护期从选择页真正离开屏幕时算起。
            sourcePickerClosedAt = ProcessInfo.processInfo.systemUptime
        }
    }

    /// iOS 16.x path 驱动下，切换书源页之上是否压着齿轮进入的书源设置路由。
    private var isSourceDetailCoveringSourcePicker: Bool {
        guard RootNavigationMechanism.usesPathDrivenStack,
              let last = navigationCoordinator.path.last else { return false }
        if case .sourceDetail = last { return true }
        return false
    }

    /// 切换书源页刚关上的一小会儿里，发现页不回书架，见 DiscoverBackGuard。
    /// 挡下时记一行日志，误触回书架这类问题能直接从 app.log 里对上。
    private func isDiscoverBackGuarded(trigger: String) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        guard let closedAt = sourcePickerClosedAt,
              !DiscoverBackGuard.allowsBack(now: now, pickerClosedAt: closedAt) else { return false }
        container.logger.log(
            "discover back ignored trigger=\(trigger) sincePickerClosed=\(String(format: "%.2f", now - closedAt))s",
            category: "page"
        )
        return true
    }

    /// 仅抽屉进入推荐页时返回来源页；Dock 标签进入时为 nil。
    private var recommendExitAction: (() -> Void)? {
        guard enteredRecommendFromDrawer, homeMode == .recommend else { return nil }
        return {
            enteredRecommendFromDrawer = false
            homeMode = homeModeBeforeRecommend
        }
    }

    private func handleDrawerItem(_ item: DrawerMenuItem) {
        let staysOnHomeRoot: Bool
        switch item {
        case .recommend, .defaultShelf, .customShelf:
            staysOnHomeRoot = true
        case .settings:
            staysOnHomeRoot = homeDockEnabled && visibleHomeDockItems.contains(.settings)
        case .lanReading:
            staysOnHomeRoot = !container.premiumGate.allows(.lanReading)
        default:
            staysOnHomeRoot = false
        }
        closeDrawer(animated: staysOnHomeRoot)
        switch item {
        case .recommend:
            homeModeBeforeRecommend = homeMode
            enteredRecommendFromDrawer = true
            homeMode = .recommend
        case .readingHistory:
            navigationCoordinator.present(.readingHistory)
        case .cloudBackup:
            navigationCoordinator.present(.cloudBackup)
        case .siteManager:
            navigationCoordinator.present(.siteManager)
        case .rssSubscriptions:
            navigationCoordinator.present(.meSettings(initialDestination: .rssSubscriptions))
        case .defaultShelf:
            homeMode = .bookshelf
            selectedShelfRaw = BookshelfShelfSelection.primary.rawValue
        case .customShelf(let group):
            homeMode = .bookshelf
            selectedShelfRaw = BookshelfShelfSelection.custom(group.id).rawValue
        case .manageGroups:
            navigationCoordinator.present(.shelfGroups)
        case .shelfCustomization:
            navigationCoordinator.present(.meSettings(initialDestination: .shelfCustomization))
        case .about:
            navigationCoordinator.present(.about)
        case .settings:
            if homeDockEnabled && visibleHomeDockItems.contains(.settings) {
                homeMode = .settings
            } else {
                navigationCoordinator.present(.meSettings(initialDestination: nil))
            }
        case .lanReading:
            openLANReading()
        case .wifiTransfer:
            navigationCoordinator.present(.wifiTransfer)
        case .readingStats:
            navigationCoordinator.present(.readingStats)
        case .cacheManagement:
            navigationCoordinator.present(.meDestination(.cacheManagement))
        case .downloadManagement:
            navigationCoordinator.present(.downloadManagement())
        case .themeManager:
            navigationCoordinator.present(.meExtra(.themeManager))
        }
    }

    /// 编辑侧滑菜单：关闭抽屉后推入独立页面，返回或完成后回到书架。
    private func handleDrawerEdit() {
        closeDrawer(animated: false)
        navigationCoordinator.present(.drawerMenuEditor)
    }

    /// 侧滑菜单配置即时生效：当前所在的自定义分组被隐藏时，回到默认书架。
    private func reconcileSelectedShelfWithDrawerMenu() {
        guard case .custom(let groupID) = selectedShelf else { return }
        let entryID = DrawerMenuEntryID.customGroup(groupID)
        guard !drawerMenuConfiguration.isEnabled(entryID) else { return }
        selectedShelfRaw = BookshelfShelfSelection.primary.rawValue
        appState.showToast(String(localized: "当前分组已隐藏，已回到默认书架"))
    }

    @MainActor
    private func createGroupAndMove(name: String, target: QuickGroupMoveTarget) async throws {
        var groups = try BookshelfCustomGroups(json: customGroupsJSON)
        let created = try groups.add(name: name)
        customGroupsJSON = try groups.encoded()
        do {
            switch target {
            case .online(let bookID):
                try await bookshelfViewModel.move(bookID: bookID, toGroupID: created.id)
            case .local(let bookID):
                try await localBookLibrary.move(id: bookID, toGroupID: created.id)
            }
        } catch {
            if var latest = try? BookshelfCustomGroups(json: customGroupsJSON) {
                latest.remove(id: created.id)
                if let restored = try? latest.encoded() { customGroupsJSON = restored }
            }
            throw error
        }
        appState.showToast(String(localized: "已新建「\(created.name)」并移入书籍"))
    }

    @MainActor
    private func deleteCustomGroup(_ groupID: String) async {
        if case .custom(let activeID) = BookshelfShelfSelection(rawValue: selectedShelfRaw),
           activeID == groupID {
            selectedShelfRaw = BookshelfShelfSelection.primary.rawValue
        }
        try? await bookshelfViewModel.clearGroupID(groupID)
        try? await localBookLibrary.clearGroupID(groupID)
    }

    private func handleOpenURL(_ url: URL) {
        autoResumeLaunchTask?.cancel()
        autoResumeLaunchTask = nil
        didAttemptAutoResumeOnLaunch = true
        if let link = ReadingWidgetLink(url: url) {
            widgetOpeningTask?.cancel()
            pendingWidgetLink = link
            openPendingWidgetItem()
            return
        }
        if url.isFileURL {
            guard ExternalFileImportKind.canAcceptFileURL(url) else {
                appState.showToast(Self.unsupportedExternalFileMessage)
                return
            }
            guard !externalSourceFiles.contains(url) else { return }
            externalSourceFiles.append(url: url, didAccess: url.startAccessingSecurityScopedResource())
            processExternalSourceFilesIfNeeded()
            return
        }
        if VoicePackImportParser.isSupportedVoicePackDeepLink(url) {
            Task { @MainActor in
                await voicePackCoordinator.importFromDeepLink(url)
            }
            return
        }
        // 统一支持 yuedu://booksource/importonline?src=...、legado://import/bookSource?src=...、
        // xiangse://...、xsreader://...、mtsk://import?src=... 及直接书源文件链接。
        if let remoteSourceURL = SourceImportLinkParser.extractRemoteURL(fromDeepLink: url)
            ?? (SourceImportLinkParser.isDirectSourceFileURL(url) ? url.absoluteString : nil) {
            presentSiteManagerAndImportSource(
                loadingMessage: String(localized: "正在下载书源…"),
                failureFallback: String(localized: "书源下载失败"),
                resetsNavigationPath: true,
                presentBeforeParse: true
            ) {
                await sourceLibraryViewModel.importFromURL(remoteSourceURL)
            }
            return
        }
        let routeKey = (url.host ?? url.pathComponents.dropFirst().first ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryItems = components?.queryItems ?? []
        func queryValue(for keys: [String]) -> String? {
            for key in keys {
                if let item = queryItems.first(where: { $0.name.lowercased() == key.lowercased() }),
                   let value = item.value, !value.isEmpty {
                    return value
                }
            }
            return nil
        }

        switch routeKey {
        case "bookshelf", "shelf":
            homeMode = .bookshelf
            navigationCoordinator.resetPath()
        case "discover":
            homeMode = .discover
            navigationCoordinator.resetPath()
        case "search":
            let query = queryValue(for: ["q", "query", "keyWord", "keyword"])
            let scopeID = queryValue(for: ["source", "sourceID", "scopeID", "scope"])
            presentSearch(query: query, sourceID: scopeID)
        case "book", "bookdetail", "detail":
            if let sourceID = queryValue(for: ["source", "sourceID"]),
               let detailURL = queryValue(for: ["detailUrl", "url", "detailURL"]) {
                let bookID = queryValue(for: ["bookID", "bookId", "id"])
                navigationCoordinator.present(.bookDetail(sourceID: sourceID, detailURL: detailURL, bookID: bookID))
            }
        case "chapterlist", "toc", "catalog":
            if let sourceID = queryValue(for: ["source", "sourceID"]),
               let detailURL = queryValue(for: ["detailUrl", "url", "detailURL"]) {
                let bookID = queryValue(for: ["bookID", "bookId", "id"])
                navigationCoordinator.present(.chapterList(sourceID: sourceID, detailURL: detailURL, bookID: bookID))
            }
        case "reader", "read":
            if let bookID = queryValue(for: ["bookID", "bookId", "id"]),
               let sourceID = queryValue(for: ["source", "sourceID"]) {
                presentReaderRoute(bookID: bookID, sourceID: sourceID)
            }
        case "import":
            // `mtsk://import?src=https://…/书源.json`：下载、解析，弹出预览由用户确认，不会直接写入。
            guard let src = queryValue(for: ["src", "url"]) else {
                appState.showToast(String(localized: "导入链接缺少书源地址。"))
                return
            }
            presentSiteManagerAndImportSource(
                loadingMessage: String(localized: "正在下载书源…"),
                failureFallback: String(localized: "书源下载失败"),
                resetsNavigationPath: true,
                presentBeforeParse: true
            ) {
                await sourceLibraryViewModel.importFromURL(src)
            }
        case "sources", "site", "site-manager":
            navigationCoordinator.present(.siteManager)
        case "settings":
            navigationCoordinator.present(.meSettings(initialDestination: nil))
        case "reading-history", "reading_history", "history", "footprint":
            navigationCoordinator.present(.readingHistory)
        case "rss", "rss-subscriptions", "rss_subscriptions":
            navigationCoordinator.present(.meSettings(initialDestination: .rssSubscriptions))
        case "cloudbackup", "cloud-backup", "cloud_backup":
            navigationCoordinator.present(.cloudBackup)
        case "about":
            navigationCoordinator.present(.about)
        case "announcement", "announcements":
            navigationCoordinator.present(.announcement)
        default:
            break
        }
    }

    /// Spotlight 搜索 PR5：系统搜索结果点击后回调。只认 SpotlightBookIdentifier 编码过的
    /// identifier；解不出来（比如书已经被删、或来自其它来源的活动）就提示一下，不静默失败。
    private func handleSpotlightActivity(_ activity: NSUserActivity) {
        pendingSpotlightIdentifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String
        openPendingSpotlightItem()
    }

    private func openPendingWidgetItem() {
        guard didCompleteBootstrap, localBookLibrary.hasLoadedOnce, let link = pendingWidgetLink else { return }
        pendingWidgetLink = nil
        widgetOpeningTask = Task { @MainActor in
            do {
                switch link.library {
                case .local:
                    await localBookLibrary.load()
                    guard !Task.isCancelled else { return }
                    if let book = localBookLibrary.books.first(where: { ReadingWidgetLink.digest($0.id) == link.token }) {
                        audioBookSession.isFullPlayerPresented = false
                        readAloudSession.isFullPlayerPresented = false
                        openLocalBook(bookID: book.id, replacingCurrent: true)
                        return
                    }
                case .online:
                    guard let entry = try await container.progressRepository.widgetEntry(token: link.token) else { break }
                    let item = await container.fetchBookshelfUseCase.itemForResuming(entry)
                    guard !Task.isCancelled else { return }
                    historyLocalOpeningBookID = nil
                    historyLocalReader = nil
                    readAloudSession.isFullPlayerPresented = false
                    if readerDestinationKind(for: item) == .audio {
                        audioBookSession.presentFullPlayer(with: bookshelfViewModel.makeAudioPlayerViewModel(for: item, isInBookshelf: entry.isInBookshelf))
                    } else {
                        audioBookSession.isFullPlayerPresented = false
                        widgetTrialItem = entry.isInBookshelf ? nil : item
                        navigationCoordinator.present(.reader(bookID: entry.bookID, sourceID: item.sourceID, locator: entry.locator))
                    }
                    return
                }
                if !Task.isCancelled { appState.showToast(String(localized: "这本书的阅读记录已移除")) }
            } catch {
                if !Task.isCancelled { appState.showToast(String(localized: "无法读取这本书的进度")) }
            }
        }
    }

    private func openPendingSpotlightItem() {
        openPendingWidgetItem()
        if didCompleteBootstrap, localBookLibrary.hasLoadedOnce, let identifier = pendingSpotlightIdentifier {
            pendingSpotlightIdentifier = nil
            autoResumeLaunchTask?.cancel()
            autoResumeLaunchTask = nil
            didAttemptAutoResumeOnLaunch = true
            if let bookID = SpotlightBookIdentifier.onlineBookID(from: identifier) {
                guard let item = bookshelfViewModel.books.first(where: { $0.bookID == bookID }) else {
                    appState.showToast(String(localized: "这本书可能已被移出书架"))
                    return
                }
                presentReaderRoute(bookID: item.bookID, sourceID: item.sourceID)
                return
            }
            if let bookID = SpotlightBookIdentifier.localBookID(from: identifier) {
                openLocalBook(bookID: bookID)
                return
            }
        }
        resumeLastReadingOnLaunchIfNeeded()
    }

    private func resumeLastReadingOnLaunchIfNeeded() {
        guard didCompleteBootstrap, localBookLibrary.hasLoadedOnce, !didAttemptAutoResumeOnLaunch else { return }
        didAttemptAutoResumeOnLaunch = true

        let hasPendingExternalNavigation = pendingWidgetLink != nil
            || widgetOpeningTask != nil
            || pendingSpotlightIdentifier != nil
            || !externalSourceFiles.isEmpty
            || externalSourceImportTask != nil
            || pendingExternalBackup != nil
            || pendingExternalLayoutPreset != nil
            || queuedExternalLayoutTrial != nil
            || pendingExternalLayoutTrial != nil
            || sourceLibraryViewModel.isExternalImportPreviewPending
        let hasActiveRoute = homeMode != .bookshelf || !drawerController.isSettledClosed
            || !navigationCoordinator.path.isEmpty
            || navigationCoordinator.route != nil
            || historyLocalReader != nil
            || historyLocalOpeningBookID != nil
            || readAloudSession.isFullPlayerPresented
            || audioBookSession.isFullPlayerPresented

        guard AutoResumeLastReadingPolicy.shouldResume(
            isEnabled: UserDefaults.standard.bool(forKey: AutoResumeLastReadingPolicy.userDefaultsKey),
            isUITesting: isUITesting,
            hasPendingExternalNavigation: hasPendingExternalNavigation,
            hasActiveRoute: hasActiveRoute
        ) else {
            return
        }

        // 仅依据用户真正进入阅读的记录续读；从未实际阅读过（仅加书架/装示例书/恢复备份）则静默留在书架。
        guard let lastActualReading = LastActualReadingStore.shared.latest else {
            return
        }

        autoResumeLaunchTask = Task { @MainActor in
            defer { autoResumeLaunchTask = nil }
            let online: ReadingProgressEntry?
            if lastActualReading.isLocal {
                online = nil
            } else {
                do {
                    online = try await container.progressRepository.fetch(bookID: lastActualReading.bookID)
                } catch {
                    container.logger.log("auto resume online lookup failed: \(error.localizedDescription)", category: "bookshelf")
                    online = nil
                }
            }
            guard !Task.isCancelled else { return }
            let availableLocalBookIDs = Set(localBookLibrary.books.map(\.id))
            guard let target = AutoResumeLastReadingPolicy.selectTarget(
                lastActualReading: lastActualReading,
                onlineEntry: online,
                availableLocalBookIDs: availableLocalBookIDs
            ) else {
                // 记录对应的书已被移除或不再可用：静默留在书架，不误打开其他未读过的书。
                return
            }

            let stillIdle = homeMode == .bookshelf && drawerController.isSettledClosed
                && navigationCoordinator.path.isEmpty
                && navigationCoordinator.route == nil
                && historyLocalReader == nil
                && historyLocalOpeningBookID == nil
                && pendingWidgetLink == nil
                && widgetOpeningTask == nil
                && pendingSpotlightIdentifier == nil
                && externalSourceFiles.isEmpty
                && externalSourceImportTask == nil
                && pendingExternalBackup == nil
                && pendingExternalLayoutPreset == nil
                && queuedExternalLayoutTrial == nil
                && pendingExternalLayoutTrial == nil
                && !sourceLibraryViewModel.isExternalImportPreviewPending
                && !readAloudSession.isFullPlayerPresented
                && !audioBookSession.isFullPlayerPresented
            guard stillIdle else { return }

            switch target {
            case .local(let bookID):
                guard localBookLibrary.books.contains(where: { $0.id == bookID }) else { return }
                openLocalBook(bookID: bookID, replacingCurrent: false)
            case .online(let entry):
                let item = await container.fetchBookshelfUseCase.itemForResuming(entry)
                guard !Task.isCancelled,
                      homeMode == .bookshelf, drawerController.isSettledClosed,
                      navigationCoordinator.path.isEmpty,
                      navigationCoordinator.route == nil,
                      historyLocalReader == nil,
                      historyLocalOpeningBookID == nil else {
                    return
                }
                if readerDestinationKind(for: item) == .audio {
                    audioBookSession.presentFullPlayer(
                        with: bookshelfViewModel.makeAudioPlayerViewModel(
                            for: item,
                            isInBookshelf: entry.isInBookshelf
                        )
                    )
                } else {
                    widgetTrialItem = entry.isInBookshelf ? nil : item
                    navigationCoordinator.present(
                        .reader(bookID: entry.bookID, sourceID: item.sourceID, locator: entry.locator)
                    )
                }
            }
        }
    }

    /// Spotlight 搜索 PR5：书架或本地书库变化后调用；内部自带防抖，连续触发只会在
    /// 最后一次改动后真正索引一次。
    private func scheduleSpotlightReindex() {
        guard didCompleteBootstrap, localBookLibrary.hasLoadedOnce,
              !bookshelfViewModel.isShowingProvisionalBooks else { return }
        SpotlightBookIndexer.shared.scheduleReindex(
            bookshelfItems: bookshelfViewModel.books,
            localBooks: localBookLibrary.books,
            coverStore: container.coverStore
        )
    }

    private static var unsupportedExternalFileMessage: String {
        String(localized: "支持 PDF、EPUB、TXT、MOBI、AZW3 书籍、JSON/JS/XBS 书源、MTSKARCHIVE/MTSKBACKUP 备份、MTSKCONFIG 配置文件、排版方案、TTF/OTF/TTC 字体、XMS 阅读主题、MTSKTHEME 界面主题及语音包。")
    }

    private func makeLocalBackupCoordinator() -> LocalBackupCoordinator {
        container.makeLocalBackupCoordinator(localLibrary: localBookLibrary)
    }

    private var externalBackupConfirmationHook: some View {
        Color.clear
            .sheet(
                item: Binding(
                    get: { pendingExternalBackup },
                    set: { newValue in
                        if newValue == nil, let previous = pendingExternalBackup {
                            previous.prepared.cleanup()
                        }
                        pendingExternalBackup = newValue
                    }
                ),
                onDismiss: {
                    processExternalSourceFilesIfNeeded()
                }
            ) { pending in
                LocalBackupRestoreSheet(
                    coordinator: makeLocalBackupCoordinator(),
                    prepared: pending.prepared,
                    onRestoreCompleted: { report in
                        pending.prepared.cleanup()
                        pendingExternalBackup = nil
                        if report.failedItems.isEmpty && report.warnings.isEmpty {
                            appState.showToast(report.headline)
                        } else {
                            externalBackupReportAlert = report
                        }
                    },
                    onCancel: {
                        pending.prepared.cleanup()
                        pendingExternalBackup = nil
                    }
                )
            }
            .alert(
                externalBackupReportAlert?.headline ?? "",
                isPresented: Binding(
                    get: { externalBackupReportAlert != nil },
                    set: { if !$0 { externalBackupReportAlert = nil } }
                ),
                presenting: externalBackupReportAlert
            ) { _ in
                Button("知道了", role: .cancel) { externalBackupReportAlert = nil }
            } message: { report in
                Text(report.formattedMessage)
            }
    }

    private var externalLayoutPresetHooks: some View {
        ZStack {
            Color.clear
                .sheet(
                    item: $pendingExternalLayoutPreset,
                    onDismiss: handleExternalLayoutPresetSheetDismissed
                ) { pending in
                    ReaderLayoutPresetImportSheet(
                        presetStore: ReaderLayoutPresetStore.shared,
                        appearanceLibrary: ReaderAppearanceLibrary.shared,
                        transferFile: pending.transferFile,
                        onImported: { preset, applyNow in
                            handleExternalLayoutPresetImported(preset, applyNow: applyNow)
                        }
                    )
                }

            Color.clear
                .fullScreenCover(
                    item: $pendingExternalLayoutTrial,
                    onDismiss: {
                        processExternalSourceFilesIfNeeded()
                    }
                ) { trial in
                    ReaderUnifiedTypographyEditorView(
                        preferences: trial.preferences,
                        presetStore: ReaderLayoutPresetStore.shared,
                        appearance: ReaderAppearanceLibrary.shared,
                        previewContext: trial.previewContext,
                        forceStandardScope: true,
                        initialTrialPreset: trial.preset,
                        onDidCommit: { _ in
                            ReaderPreferencesStore.notifyStandardLayoutReloaded(in: .standard)
                            appState.showToast(String(localized: "已保存默认排版设置。"))
                        },
                        onDidCancel: {
                            appState.showToast(String(localized: "已取消试用，方案「\(trial.preset.name)」已保留在方案库。"))
                        }
                    )
                }
        }
    }

    private func handleExternalLayoutPresetImported(
        _ preset: ReaderCustomLayoutPreset,
        applyNow: Bool
    ) {
        guard applyNow else {
            appState.showToast(String(localized: "已导入排版方案「\(preset.name)」到方案库。"))
            return
        }
        if pendingExternalLayoutPreset != nil {
            queuedExternalLayoutTrial = preset
        } else {
            presentExternalLayoutTrial(preset)
        }
    }

    private func handleExternalLayoutPresetSheetDismissed() {
        if let preset = queuedExternalLayoutTrial {
            queuedExternalLayoutTrial = nil
            presentExternalLayoutTrial(preset)
            return
        }
        processExternalSourceFilesIfNeeded()
    }

    private func presentExternalLayoutTrial(_ preset: ReaderCustomLayoutPreset) {
        let preferences = ReaderPreferencesStore()
        preferences.syncStandardPreferencesFromDefaults()
        let theme = ReaderAppearanceLibrary.shared.theme(for: preferences.themeIndex)
        let previewContext = ReaderLivePreviewContextFactory.sample(
            viewportSize: WindowMetrics.current.size,
            safeAreaInsets: ReaderViewportLayout.currentWindowSafeAreaInsets(),
            theme: theme,
            allowsDoubleColumn: preferences.iPadDoubleCol,
            turnPageType: preferences.turnPageType
        )
        pendingExternalLayoutTrial = PendingExternalLayoutTrial(
            preset: preset,
            preferences: preferences,
            previewContext: previewContext
        )
    }

    /// 续接推迟到 @Published 属性落值后的主线程任务，并合并同一轮多次发布变化；
    /// 任务进入时 `processExternalSourceFilesIfNeeded()` 会重新读取属性并检查所有门槛。
    private func scheduleExternalSourceResume() {
        guard externalSourceResumeTask == nil else { return }
        externalSourceResumeTask = ExternalSourceImportPreviewGate.scheduleResume { [self] in
            externalSourceResumeTask = nil
            processExternalSourceFilesIfNeeded()
        }
    }

    /// 书源预览 / 解析 / 写入 / 待弹出的外部预览占用导入通道时为 true：外部队列必须暂停出队。
    private var isSourceImportChannelBusy: Bool {
        ExternalSourceImportPreviewGate.isBusy(
            hasPreview: sourceLibraryViewModel.importPreview != nil,
            isImporting: sourceLibraryViewModel.isImporting,
            isExternalPreviewPending: sourceLibraryViewModel.isExternalImportPreviewPending
        )
    }

    private func processExternalSourceFilesIfNeeded() {
        guard didCompleteBootstrap,
              externalSourceImportTask == nil,
              pendingExternalBackup == nil,
              pendingConfigurationImport == nil,
              pendingExternalLayoutPreset == nil,
              queuedExternalLayoutTrial == nil,
              pendingExternalLayoutTrial == nil,
              !isSourceImportChannelBusy,
              !externalSourceFiles.isEmpty else { return }
        externalSourceImportTask = Task { @MainActor in
            defer { externalSourceImportTask = nil }
            while !externalSourceFiles.isEmpty {
                // 书源预览未结束前暂停出队：后到的文件保留在队列中，确认 / 取消后再由发布回调续接。
                guard ExternalSourceImportPreviewGate.canDequeueNext(
                    hasPendingFiles: !externalSourceFiles.isEmpty,
                    hasPreview: sourceLibraryViewModel.importPreview != nil,
                    isImporting: sourceLibraryViewModel.isImporting,
                    isExternalPreviewPending: sourceLibraryViewModel.isExternalImportPreviewPending
                ) else { break }
                closeDrawer(animated: false)
                // 在后台单次读取顶层结构完成分流，避免主线程重复读取大文件。
                let snapshot = externalSourceFiles
                guard let step = await snapshot.planNext(classify: { entry in
                    await Task.detached(priority: .userInitiated) {
                        ExternalFileImportKind(fileURL: entry.url)
                    }.value
                }) else { break }
                externalSourceFiles.commit(step)
                switch step {
                case .unsupported(let file):
                    appState.showToast(Self.unsupportedExternalFileMessage)
                    if file.didAccess { file.url.stopAccessingSecurityScopedResource() }
                    continue
                case .sourceBatch(let batchFiles):
                    // 先预览再导入：分享来的书源包常有几百上千个，与站点管理里的「导入」一致，由用户确认。
                    // 一次多选进来的其他书源文件并成同一批：一次预览、一次确认；非书源文件留在队列里按原顺序继续处理。
                    // 预览读文件期间保持安全作用域访问：整批在预览返回后统一结束。
                    let batchURLs = batchFiles.map(\.url)
                    navigationCoordinator.resetPath()
                    navigationCoordinator.present(.siteManager)
                    appState.showToast(String(localized: "正在解析共享的书源文件…"))
                    // 单文件与多文件都走同一个入口，由 ViewModel 按数量决定预览方式。
                    let parsed = await sourceLibraryViewModel.previewFileImports(at: batchURLs)
                    if parsed == true {
                        sourceLibraryViewModel.isExternalImportPreviewPending = true
                    } else if parsed == false {
                        appState.showToast(sourceLibraryViewModel.notice?.message ?? String(localized: "书源文件解析失败"))
                    }
                    batchFiles.forEach { if $0.didAccess { $0.url.stopAccessingSecurityScopedResource() } }
                    if ExternalSourceImportPreviewGate.shouldPauseQueue(afterPreviewOpened: parsed) {
                        // 书源预览已打开：保留队列中后到的文件，确认 / 取消后由 onReceive 重新驱动。
                        return
                    }
                case .single(let file, let kind):
                    let fileURL = file.url
                    switch kind {
                    case .source:
                        break // planNext 已把书源文件归入 .sourceBatch。
                    case .backup:
                        appState.showToast(String(localized: "正在校验备份文件…"))
                        do {
                            let prepared = try await makeLocalBackupCoordinator().inspectRestoreSource(at: fileURL)
                            pendingExternalBackup = PendingExternalBackup(prepared: prepared)
                        } catch LocalBackupArchiveError.configurationFileDetected {
                            do {
                                let staged = try await Task.detached(priority: .userInitiated) {
                                    try Self.stageConfigurationFileForImport(fileURL)
                                }.value
                                pendingConfigurationImport = PendingConfigurationImport(url: staged)
                            } catch {
                                appState.showToast(String(localized: "读取配置文件失败：\(error.localizedDescription)"))
                            }
                        } catch {
                            appState.showToast(String(localized: "读取备份失败：\(error.localizedDescription)"))
                        }
                    case .layoutPreset:
                        appState.showToast(String(localized: "正在解析排版方案…"))
                        do {
                            let transferFile = try await Task.detached(priority: .userInitiated) {
                                try ReaderLayoutPresetTransferFile.readTransferFile(from: fileURL)
                            }.value
                            pendingExternalLayoutPreset = PendingExternalLayoutPreset(transferFile: transferFile)
                        } catch {
                            appState.showToast(String(localized: "读取排版方案失败：\(error.localizedDescription)"))
                        }
                    case .appTheme:
                        // 先确认再安装：确认页会列出主题信息，或把校验问题列出来供复制给 AI。
                        // 读取在后台进行；外部文件的安全访问在读完前一直有效。
                        await skinStore.readImport(from: fileURL)
                    case .voicePack:
                        appState.showToast("正在解析语音包…")
                        await voicePackCoordinator.importFromFileURL(fileURL)
                    case .configuration:
                        do {
                            let staged = try await Task.detached(priority: .userInitiated) {
                                try Self.stageConfigurationFileForImport(fileURL)
                            }.value
                            pendingConfigurationImport = PendingConfigurationImport(url: staged)
                        } catch {
                            appState.showToast(String(localized: "读取配置文件失败：\(error.localizedDescription)"))
                        }
                    case .appearance:
                        do {
                            let isTheme = fileURL.pathExtension.lowercased() == "xms"
                            let result = try await ReaderAppearanceLibrary.shared.importAndSelectSharedFile(fileURL)
                            if isTheme {
                                appState.showToast(String(localized: "主题已导入并设为当前阅读主题。"))
                            } else if let font = result.font {
                                appState.showToast(result.isNew ? String(localized: "已导入并应用字体：\(font.title)") : String(localized: "已切换为字体：\(font.title)"))
                            } else {
                                appState.showToast(String(localized: "字体已导入并设为正文字体。"))
                            }
                        } catch { appState.showToast(error.localizedDescription) }
                    case .publication:
                        do {
                            let count = localBookLibrary.books.count
                            try await importPublication(fileURL)
                            container.logger.log("local publication import completed format=\(fileURL.pathExtension.lowercased()) duplicate=\(localBookLibrary.books.count == count)", category: "storage")
                            homeMode = .bookshelf
                            selectedShelfRaw = BookshelfShelfSelection.primary.rawValue
                            navigationCoordinator.resetPath()
                            appState.showToast(localBookLibrary.books.count == count ? String(localized: "本地书架已存在这本书。") : String(localized: "已导入本地书架，可离线阅读。"))
                        } catch is CancellationError {
                            appState.showToast(String(localized: "已取消导入这本书。"))
                        } catch {
                            container.logger.log("local publication import failed: \(error.localizedDescription)", category: "storage", level: .error)
                            let message = "\(fileURL.lastPathComponent)：\(error.localizedDescription)"
                            localBookLibrary.errorMessage = [localBookLibrary.errorMessage, message].compactMap { $0 }.joined(separator: "\n")
                        }
                    }
                    if file.didAccess { file.url.stopAccessingSecurityScopedResource() }
                }
                if pendingExternalBackup != nil || pendingConfigurationImport != nil
                    || pendingExternalLayoutPreset != nil {
                    break
                }
            }
        }
    }

    @ViewBuilder private var publicationImportBanner: some View {
        if let progress = publicationImportProgress {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(publicationImportName).font(.subheadline.weight(.semibold)).lineLimit(1)
                    if let fraction = progress.fraction {
                        ProgressView(value: fraction) {
                            Text(publicationImportStatus(progress.phase))
                        } currentValueLabel: {
                            Text(fraction, format: .percent.precision(.fractionLength(0)))
                        }
                    } else {
                        ProgressView { Text(publicationImportStatus(progress.phase)) }
                    }
                }
                Button("取消") {
                    publicationImportProgress = .init(.cancelling)
                    publicationImportTask?.cancel()
                }
                .buttonStyle(.bordered)
                .disabled(progress.phase == .cancelling || progress.phase == .saving)
            }
            .padding(12)
            .frame(maxWidth: 440)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 16)
            .padding(.bottom, 28)
        }
    }

    private func publicationImportStatus(_ phase: LocalBookImportProgress.Phase) -> LocalizedStringKey {
        switch phase {
        case .preparing: return "正在准备导入"
        case .downloading: return "正在从 iCloud 下载"
        case .copying: return "正在复制原文件"
        case .checking: return "正在校验原文件"
        case .checkingSpace: return "正在检查存储空间"
        case .extracting: return "正在解包 EPUB"
        case .readingCatalog: return "正在读取书籍目录"
        case .saving: return "正在保存到本地书架"
        case .cancelling: return "正在取消导入"
        }
    }

    private func importPublication(_ url: URL) async throws {
        let library = localBookLibrary
        let (updates, continuation) = AsyncStream<LocalBookImportProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let measurement = ReaderPerformance.begin("LocalPublicationImport")
        publicationImportName = url.lastPathComponent
        publicationImportProgress = .init(.preparing)
        let importer = Task {
            defer { continuation.finish() }
            try await library.importFile(url) { progress in
                continuation.yield(progress)
            }
        }
        publicationImportTask = importer
        let observer = Task { @MainActor in
            for await progress in updates {
                guard !Task.isCancelled, publicationImportProgress?.phase != .cancelling else { return }
                publicationImportProgress = progress
            }
        }
        defer {
            observer.cancel()
            publicationImportTask = nil
            publicationImportProgress = nil
            ReaderPerformance.end("LocalPublicationImport", id: measurement)
        }
        try await withTaskCancellationHandler {
            try await importer.value
        } onCancel: {
            importer.cancel()
        }
    }

    /// 把外部打开的配置文件复制到临时目录再交给导入页。
    ///
    /// 「文件」App 传进来的安全作用域 URL 在外部文件处理循环结束后就会失效，
    /// 而导入预览是稍后异步进行的，先复制一份最稳。
    nonisolated private static func stageConfigurationFileForImport(_ url: URL) throws -> URL {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let destination = directory.appendingPathComponent(
            "mtsk-config-import-\(UUID().uuidString).\(ConfigTransferPackage.fileExtension)"
        )
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: url, to: destination)
        return destination
    }

    private func closeDrawer(animated: Bool) {
        drawerController.close(animated: animated)
        isLegacyDiscoverDismissing = false
        BookshelfSwipeGate.isDrawerDragging = false
    }

    private func orderedHomePages(isStandaloneLegacy: Bool) -> [HomeMode] {
        if isStandaloneLegacy {
            return visibleHomeModes
        }
        return visibleHomeDockItems.compactMap(\.page)
    }

    private func loadDiscoverUITestFixture() async {
        let fixture = """
        {
          "ui-test-discover": {
            "sourceName": "发现测试书源",
            "sourceUrl": "https://10.255.255.1",
            "sourceType": "text",
            "enable": 1,
            "weight": "100",
            "searchBook": {
              "actionID": "searchBook",
              "parserID": "DOM",
              "host": "https://10.255.255.1",
              "requestInfo": "https://10.255.255.1/search?q=%@keyWord",
              "responseFormatType": "html",
              "list": "//li",
              "bookName": "//a/text()",
              "detailUrl": "//a/@href"
            },
            "bookDetail": {
              "actionID": "bookDetail",
              "parserID": "DOM",
              "host": "https://10.255.255.1",
              "requestInfo": "https://10.255.255.1/book/1",
              "responseFormatType": "html",
              "title": "//h1/text()",
              "chapterListUrl": "//a/@href"
            },
            "chapterList": {
              "actionID": "chapterList",
              "parserID": "DOM",
              "host": "https://10.255.255.1",
              "requestInfo": "https://10.255.255.1/book/1/list",
              "responseFormatType": "html",
              "list": "//a",
              "title": "//text()",
              "url": "//@href"
            },
            "chapterContent": {
              "actionID": "chapterContent",
              "parserID": "DOM",
              "host": "https://10.255.255.1",
              "requestInfo": "https://10.255.255.1/book/1/1",
              "responseFormatType": "html",
              "content": "//div[@id='content']"
            },
            "bookWorld": {
              "category": {
                "actionID": "category",
                "parserID": "DOM",
                "host": "https://10.255.255.1",
                "requestInfo": "https://10.255.255.1/category?page=%@page",
                "responseFormatType": "html",
                "list": "//li",
                "bookName": "//a/text()",
                "detailUrl": "//a/@href",
                "moreKeys": {
                  "legadoDisplayName": "分类",
                  "requestFilters": "[{'key':'cat','title':'分类','items':[{'title':'全部','value':''},{'title':'玄幻','value':'1'},{'title':'奇幻','value':'2'},{'title':'武侠','value':'3'},{'title':'仙侠','value':'4'},{'title':'都市','value':'5'},{'title':'现实','value':'6'},{'title':'军事','value':'7'},{'title':'历史','value':'8'},{'title':'游戏','value':'9'},{'title':'体育','value':'10'},{'title':'科幻','value':'11'},{'title':'诸天无限','value':'12'},{'title':'悬疑','value':'13'},{'title':'轻小说','value':'14'},{'title':'短篇','value':'15'}]},{'key':'size','title':'字数','items':[{'title':'全部','value':''},{'title':'30万字以下','value':'1'},{'title':'30-50万字','value':'2'},{'title':'50-100万字','value':'3'},{'title':'100-200万字','value':'4'},{'title':'200万字以上','value':'5'}]},{'key':'status','title':'状态','items':[{'title':'全部','value':''},{'title':'连载','value':'1'},{'title':'完本','value':'2'}]},{'key':'vip','title':'属性','items':[{'title':'全部','value':''},{'title':'免费','value':'1'},{'title':'VIP','value':'2'}]},{'key':'sign','title':'品质','items':[{'title':'全部','value':''},{'title':'签约作品','value':'1'},{'title':'精品小说','value':'2'}]},{'key':'period','title':'更新','items':[{'title':'更新时间','value':''},{'title':'三日内','value':'1'},{'title':'七日内','value':'2'},{'title':'半月内','value':'3'},{'title':'一月内','value':'4'}]},{'key':'order','title':'排序','items':[{'title':'人气排序','value':''},{'title':'总收藏','value':'1'},{'title':'总字数','value':'2'},{'title':'总推荐票','value':'3'},{'title':'月推荐票','value':'4'},{'title':'周推荐票','value':'5'}]}]"
                }
              },
              "ranking": {
                "actionID": "ranking",
                "parserID": "DOM",
                "host": "https://10.255.255.1",
                "requestInfo": "https://10.255.255.1/ranking?page=%@page",
                "responseFormatType": "html",
                "list": "//li",
                "bookName": "//a/text()",
                "detailUrl": "//a/@href",
                "moreKeys": {
                  "legadoDisplayName": "榜单"
                }
              }
            }
          }
        }
        """

        do {
            let rawJSON: String
            if ProcessInfo.processInfo.arguments.contains("-ui-test-discover-category-index"),
               var sources = try JSONSerialization.jsonObject(with: Data(fixture.utf8)) as? [String: [String: Any]],
               let sample = sources["ui-test-discover"] {
                for index in 1...15 {
                    var source = sample
                    source["sourceName"] = "文本测试来源 \(index)"
                    source["sourceUrl"] = "https://text-\(index).example"
                    sources["ui-test-discover-text-\(index)"] = source
                }
                var audio = sample
                audio["sourceName"] = "音频测试来源"
                audio["sourceUrl"] = "https://audio.example"
                audio["sourceType"] = "audio"
                sources["ui-test-discover-audio"] = audio
                rawJSON = String(decoding: try JSONSerialization.data(withJSONObject: sources), as: UTF8.self)
            } else {
                rawJSON = fixture
            }
            let report = try await container.importSourcesUseCase.execute(rawJSON: rawJSON)
            guard report.failedCount == 0 else {
                throw ReaderError.invalidSource("UI test discover fixture import failed")
            }
            await sourceLibraryViewModel.loadSources()
            await discoverViewModel.loadSourceCatalogIfNeeded()
        } catch {
            container.logger.log(
                "discover UI fixture failed: \(error.localizedDescription)",
                category: "test"
            )
            appState.showToast(String(localized: "发现测试数据加载失败"))
        }
    }

    private func loadComicUITestFixture() async {
        #if DEBUG
        do {
            let report = try await container.importSourcesUseCase.execute(
                rawJSON: C15ComicReaderFixture.sourceJSON
            )
            container.logger.log(
                "comic UI fixture imported=\(report.importedCount) failed=\(report.failedCount)",
                category: "test"
            )
        } catch {
            container.logger.log(
                "comic UI fixture failed: \(error.localizedDescription)",
                category: "test"
            )
        }
        #endif
    }

    private func loadAliceHouseToastUITestFixture() async {
        #if DEBUG
        do {
            let report = try await container.importSourcesUseCase.execute(
                rawJSON: C15AliceHouseToastFixture.sourceJSON
            )
            guard report.failedCount == 0 else {
                throw ReaderError.invalidSource("Alice House toast UI fixture import failed")
            }
            container.logger.log(
                "Alice House toast UI fixture imported=\(report.importedCount) updated=\(report.updatedCount)",
                category: "test"
            )
            await sourceLibraryViewModel.loadSources()
        } catch {
            container.logger.log(
                "Alice House toast UI fixture failed: \(error.localizedDescription)",
                category: "test"
            )
            appState.showToast(String(localized: "重试提示测试数据加载失败"))
        }
        #endif
    }

    private func loadReadingUITestFixture() async {
        #if DEBUG
        do {
            let report = try await container.importSourcesUseCase.execute(
                rawJSON: C15ReadingFlowFixture.sourceJSON
            )
            let reportDetails = report.reports.map { item in
                "\(item.sourceAlias): passed=\(item.passed), errors=\(item.errors.joined(separator: ";")), warnings=\(item.warnings.joined(separator: ";"))"
            }.joined(separator: " | ")
            container.logger.log(
                "reading flow UI fixture report imported=\(report.importedCount) updated=\(report.updatedCount) failed=\(report.failedCount) details=\(reportDetails)",
                category: "test"
            )
            guard report.failedCount == 0 else {
                throw ReaderError.invalidSource("UI test reading fixture import failed")
            }
            if let library = ReaderAppearanceLibrary.xmsTestLibrary, library.themes.isEmpty {
                _ = try await library.addTheme(title: "XMS 测试主题", imageData: nil)
            }
            if ProcessInfo.processInfo.arguments.contains("-ui-test-widget-trial") {
                try await C15ReadingFlowFixture.seedWidgetTrial(repository: container.progressRepository)
            }
            if ProcessInfo.processInfo.arguments.contains("-ui-test-catalog-cache-marks") {
                try await C15ReadingFlowFixture.cacheSecondChapter(using: container.fetchChapterContentUseCase)
            }
            if ProcessInfo.processInfo.arguments.contains("-ui-test-saved-listening-position") {
                try await C15ReadingFlowFixture.seedSavedListeningPosition(repository: container.readAloudProgressRepository)
            }
            await sourceLibraryViewModel.loadSources()
        } catch {
            container.logger.log(
                "reading flow UI fixture failed: \(error.localizedDescription)",
                category: "test"
            )
            appState.showToast(String(localized: "阅读闭环测试数据加载失败"))
        }
        #endif
    }

    private func presentSearch(query: String? = nil, sourceID: String? = nil) {
        discoverViewModel.cancelActiveLoads()
        let effectiveSourceID: String?
        if let sourceID, !sourceID.isEmpty {
            effectiveSourceID = sourceID
        } else if homeMode == .discover, let currentID = discoverViewModel.selectedSource?.id, !currentID.isEmpty {
            effectiveSourceID = currentID
        } else {
            effectiveSourceID = nil
        }
        if let effectiveSourceID {
            searchViewModel.prepareForPresentation(
                sourceID: effectiveSourceID,
                sourceName: sourceDisplayName(for: effectiveSourceID)
            )
        } else {
            searchViewModel.prepareForPresentation(source: nil)
        }
        navigationCoordinator.present(.search(query: query, scopeID: effectiveSourceID))
    }

    private func makeMeViewModel() -> MeViewModel {
        Self.makeMeViewModel(container: container)
    }

    private static func makeMeViewModel(container: DependencyContainer) -> MeViewModel {
        MeViewModel(
            sourceRepository: container.sourceRepository,
            cacheRepository: container.cacheRepository,
            progressRepository: container.progressRepository,
            coverStore: container.coverStore,
            fetchSearchHistoryUseCase: container.fetchSearchHistoryUseCase,
            saveSearchHistoryUseCase: container.saveSearchHistoryUseCase,
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            appLogger: container.logger,
            bookDataStore: container.backupBookDataStore,
            imageCaches: ImageCacheMaintenance(
                comicPipeline: container.comicImagePipeline,
                decodedImages: .shared
            ),
            premiumGate: container.premiumGate,
            onClearXBSResponseCache: { [weak container] in
                container?.invalidateAllXBSResponseCache()
            }
        )
    }

    private func migrateLegacySettingsIfNeeded() {
        let userDefaults = UserDefaults.standard
        if userDefaults.object(forKey: "tr_useLongPress") == nil,
           let legacyValue = userDefaults.object(forKey: "tr_longPressSelectText") {
            userDefaults.set(legacyValue, forKey: "tr_useLongPress")
        }
    }

    /// iOS 16.0–16.x 搜索页开详情：搜索页内嵌套 destination 不可用（16.0-16.3 不 push、
    /// NavigationLink(isActive:) 在 NavigationStack 内闪退），走栈根路由——与书架/发现页
    /// 开书同一通路，NavigationStack(path:) 数组驱动在 iOS 16 上可靠。
    private func pushSearchDetailLegacy(_ item: SearchBookItem) {
        navigationCoordinator.push(
            .bookDetail(sourceID: item.sourceID, detailURL: item.detailUrl, bookID: nil)
        )
    }

    /// 搜索页路由视图。SearchView 是泛型构造且带闭包参数，直接写在巨型 body 里会让
    /// 类型推断超时（"unable to type-check in reasonable time"），必须隔离成独立方法。
    private func searchRouteView(query: String?, scopeID: String?) -> some View {
        SearchView(
            viewModel: searchViewModel,
            currentSourceID: scopeID ?? discoverViewModel.currentSearchSourceID,
            initialQuery: query,
            initialScope: scopeID.map { .single(sourceID: $0, sourceName: sourceDisplayName(for: $0)) },
            detailFactory: { makeBookDetailView($0) },
            pushDetailLegacy: { pushSearchDetailLegacy($0) }
        )
    }

    @ViewBuilder
    private func downloadManagementRouteView(book: DownloadManagementBook?) -> some View {
        if let book {
            DownloadManagementBookView(service: container.downloadManagement, book: book)
        } else {
            DownloadManagementView(service: container.downloadManagement, pushBook: pathDrivenDownloadBookPush)
        }
    }

    private var pathDrivenDownloadBookPush: ((DownloadManagementBook) -> Void)? {
        guard RootNavigationMechanism.usesPathDrivenStack else { return nil }
        return { navigationCoordinator.push(.downloadManagement(book: $0)) }
    }

    private func makeBookDetailView(
        _ item: SearchBookItem,
        preferredBookID: String? = nil,
        autoPresentSourceSwitch: Bool = false,
        onSourceSwitchCompleted: ((PreparedSourceSwitch) -> Void)? = nil,
        allowsRootFullScreenBack: Bool = false,
        presentsReadersFullScreen: Bool = false
    ) -> BookDetailView {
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
                preferredBookID: preferredBookID,
                appLogger: container.logger,
                comicProgressRepository: container.comicReadingProgressRepository
            ),
            autoPresentSourceSwitch: autoPresentSourceSwitch,
            onSourceSwitchCompleted: onSourceSwitchCompleted,
            authorSearchFactory: { author in
                AnyView(makeAuthorSearchView(author: author))
            },
            allowsRootFullScreenBack: allowsRootFullScreenBack,
            presentsReadersFullScreen: presentsReadersFullScreen,
            pushDownloadBook: presentsReadersFullScreen ? nil : pathDrivenDownloadBookPush
        )
    }

    private func makeAuthorSearchView(author: String) -> some View {
        StableViewModelHost {
            let vm = SearchViewModel(
                searchBooksUseCase: container.searchBooksUseCase,
                fetchSearchHistoryUseCase: container.fetchSearchHistoryUseCase,
                saveSearchHistoryUseCase: container.saveSearchHistoryUseCase,
                logger: container.logger,
                sessionMode: .temporaryAuthor
            )
            vm.updateBookshelfKeys(from: bookshelfViewModel.books)
            return vm
        } content: { vm in
            SearchView(
                viewModel: vm,
                initialQuery: author,
                detailFactory: { makeBookDetailView($0) }
            )
            .onReceive(bookshelfViewModel.$identityRevision.dropFirst()) { _ in
                vm.updateBookshelfKeys(from: bookshelfViewModel.books)
            }
        }
    }

    private func makeBookDetailView(
        sourceID: String,
        detailURL: String,
        bookID: String? = nil
    ) -> BookDetailView {
        // 书架里已有这本书时，用已有标题/作者/封面先渲染，避免详情页在网络返回前显示占位标题。
        if let bookID,
           let shelfItem = bookshelfViewModel.books.first(where: { $0.bookID == bookID }),
           shelfItem.sourceID == sourceID,
           let item = shelfItem.asSearchBookItem(sourceName: sourceDisplayName(for: sourceID)) {
            return makeBookDetailView(item, preferredBookID: bookID)
        }
        let name = sourceDisplayName(for: sourceID)
        let placeholderItem = SearchBookItem(
            sourceID: sourceID,
            sourceName: name,
            sourceType: nil,
            weight: 0,
            bookName: "书籍详情",
            author: nil,
            detailUrl: detailURL,
            url: detailURL,
            cover: nil,
            desc: nil,
            category: nil,
            status: nil,
            lastChapterTitle: nil,
            wordCount: nil
        )
        return makeBookDetailView(placeholderItem, preferredBookID: bookID)
    }

    private func makeChapterListView(
        sourceID: String,
        detailURL: String,
        bookID: String?
    ) -> ChapterListView {
        let name = sourceDisplayName(for: sourceID)
        let resolvedBookID = bookID ?? "\(sourceID)::\(detailURL)"
        let isBookshelf = bookshelfViewModel.books.contains(where: { $0.bookID == resolvedBookID })
        let detail = BookDetailModel(
            sourceID: sourceID,
            sourceName: name,
            title: String(localized: "目录"),
            chapterListUrl: detailURL,
            url: detailURL
        )
        let vm = ChapterListViewModel(
            detail: detail,
            bookID: resolvedBookID,
            isPersistedBookshelfEntry: isBookshelf,
            fetchChapterListUseCase: container.fetchChapterListUseCase,
            searchBooksUseCase: container.searchBooksUseCase,
            fetchBookDetailUseCase: container.fetchBookDetailUseCase,
            fetchChapterContentUseCase: container.fetchChapterContentUseCase,
            saveReadingProgressUseCase: container.saveReadingProgressUseCase,
            progressRepository: container.progressRepository,
            bookExtraRepository: container.bookExtraRepository,
            switchBookSourceUseCase: container.switchBookSourceUseCase,
            appLogger: container.logger,
            commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase
        )
        return ChapterListView(viewModel: vm)
    }

    @ViewBuilder
    private func makeReaderView(
        bookID: String,
        sourceID: String,
        locator: ReaderLocator?
    ) -> some View {
        if let item = bookshelfViewModel.books.first(where: { $0.bookID == bookID }) {
            // 深链 / 小组件 /  Spotlight / 启动续读 / 历史等路由开书同样先走开书前类型识别，
            // 与书架点击共用一套判定；否则未识别过的聚合源漫画 / 听书会按书源默认落进文字阅读器。
            ReaderRouteHost(viewModel: bookshelfViewModel, item: item) { resolved in
                readerDestination(for: resolved, onSourceSwitch: {
                    if RootNavigationMechanism.usesPathDrivenStack {
                        // iOS 16.x：阅读器换源详情走根路由值注册，压在阅读器之上。
                        navigationCoordinator.push(.readerSourceSwitch(item: resolved))
                    } else {
                        routedReaderSourceSwitchItem = resolved
                    }
                })
            }
                .compatibleNestedNavigationDestination(item: $routedReaderSourceSwitchItem) { switching in
                    makeBookshelfDetailView(switching, autoPresentSourceSwitch: true) { prepared in
                        routedReaderSourceSwitchItem = nil
                        Task { @MainActor in
                            await bookshelfViewModel.load()
                            guard bookshelfViewModel.books.contains(where: { $0.bookID == prepared.targetBookID }) else { return }
                            presentReaderRoute(bookID: prepared.targetBookID, sourceID: prepared.targetSourceID)
                        }
                    }
                }
        } else if let item = widgetTrialItem, item.bookID == bookID {
            ReaderRouteHost(viewModel: bookshelfViewModel, item: item) { resolved in
                readerDestination(for: resolved, isInBookshelf: false)
            }
        } else {
            let chapterURL = locator?.chapterURL ?? ""
            let chapterTitle = locator?.chapterTitle ?? String(localized: "正文")
            let chapterIndex = locator?.chapterIndex ?? 0
            let chapter = ChapterItem(
                sourceID: sourceID,
                title: chapterTitle,
                url: chapterURL,
                detailUrl: ReadingDataHealth.detailURL(from: bookID),
                bookUrl: ReadingDataHealth.detailURL(from: bookID),
                index: chapterIndex
            )
            let detailURL = ReadingDataHealth.detailURL(from: bookID)
            let shelfItem = bookshelfViewModel.books.first(where: { $0.bookID == bookID })
            let isBookshelf = shelfItem != nil
            let vm = ReaderViewModel(
                bookID: bookID,
                bookTitle: chapterTitle,
                bookCoverURL: shelfItem?.coverURL,
                bookCoverLocalPath: shelfItem?.localCoverPath,
                bookDetailURL: detailURL,
                chapter: chapter,
                chapterListLoader: { forceRefresh, refreshContext in
                    guard let detailURL else { return [] }
                    let context = ["bookUrl": detailURL, "url": detailURL]
                    let detail = try await container.fetchBookDetailUseCase.execute(
                        sourceID: sourceID, detailURL: detailURL, book: context).0
                    let tocURL = preferredChapterListURL(for: detail, fallback: detailURL)
                    var tocContext = context
                    tocContext["tocUrl"] = tocURL
                    tocContext["chapterListUrl"] = tocURL
                    tocContext["bookName"] = detail.displayTitle
                    return try await container.fetchChapterListUseCase.execute(
                        sourceID: sourceID, chapterListURL: tocURL, forceRefresh: forceRefresh,
                        refreshContext: refreshContext, bookContext: tocContext).0
                },
                searchBooksUseCase: container.searchBooksUseCase,
                fetchBookDetailUseCase: container.fetchBookDetailUseCase,
                fetchChapterListUseCase: container.fetchChapterListUseCase,
                fetchChapterContentUseCase: container.fetchChapterContentUseCase,
                saveReadingProgressUseCase: container.saveReadingProgressUseCase,
                progressRepository: container.progressRepository,
                bookExtraRepository: container.bookExtraRepository,
                restoreSavedProgress: true,
                isPersistedBookshelfEntry: isBookshelf,
                switchBookSourceUseCase: container.switchBookSourceUseCase,
                commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase
            )
            ReaderView(viewModel: vm)
        }
    }

    @ViewBuilder
    private func makeReadingHistoryView() -> some View {
        ReadingHistoryView(
            viewModel: ReadingHistoryViewModel(
                progressRepository: container.progressRepository,
                sourceRepository: container.sourceRepository,
                localBookLibrary: localBookLibrary
            ),
            onOpenBook: { item in
                openReadingHistoryItem(item)
            },
            onOpenDetail: { item in
                openReadingHistoryDetail(item)
            },
            onOpenStats: {
                if RootNavigationMechanism.usesPathDrivenStack {
                    navigationCoordinator.push(.readingStats)
                } else {
                    historyStatsPresentationID = UUID()
                }
            },
            refreshRevision: historyRefreshRevision,
            detailZoomNamespace: historyDetailZoomNamespace
        )
        .compatibleNestedNavigationDestination(item: $historyTrialReaderItem) { item in
            makeHistoryTrialReaderView(for: item)
        }
        .compatibleNestedNavigationDestination(item: $historyDetailItem) { item in
            makeHistoryDetailView(for: item)
                .appZoomDestination(id: item.id, in: historyDetailZoomNamespace)
        }
        .compatibleNestedNavigationDestination(item: $historyStatsPresentationID) { _ in
            ReadingStatsPage(
                viewModel: ReadingStatsViewModel(repository: container.readingStatsRepository)
            )
            .immersiveNavigationBarCompat()
        }
    }

    /// 根视图层面的听书 / 有声书全屏播放页绑定：本地阅读器覆盖期间让出 cover，
    /// 让覆盖在最上层的本地阅读器自己按全局会话状态呈现（避免两个 fullScreenCover 冲突）；
    /// 有声书播放页另在发现详情 sheet 关闭前不呈现（见 AudioPlayerPresentationPolicy）。
    private var readAloudFullPlayerBinding: Binding<Bool> {
        Binding(
            get: { readAloudSession.isFullPlayerPresented && !localReaderPresentation.isActive
                && historyLocalReader == nil && historyLocalOpeningBookID == nil },
            set: { presented in
                if !presented { readAloudSession.isFullPlayerPresented = false }
            }
        )
    }

    private var audioBookFullPlayerBinding: Binding<Bool> {
        Binding(
            get: {
                AudioPlayerPresentationPolicy.shouldPresentFullPlayer(
                    isFullPlayerPresented: audioBookSession.isFullPlayerPresented,
                    hasDiscoverDetail: discoverDetailBook != nil,
                    isLocalReaderActive: localReaderPresentation.isActive,
                    hasHistoryLocalReader: historyLocalReader != nil,
                    isHistoryLocalOpening: historyLocalOpeningBookID != nil
                )
            },
            set: { presented in
                if !presented { audioBookSession.isFullPlayerPresented = false }
            }
        )
    }

    private func localReader(for presentation: HistoryLocalReaderPresentation) -> some View {
        Group {
            if presentation.isComic {
                // 本地漫画唯一宿主：PDF 与 EPUB 的差异由适配器解析，这里不再分派。
                LocalComicReaderView(
                    book: presentation.book,
                    library: localBookLibrary
                )
            } else {
                LocalBookReaderView(
                    book: presentation.book,
                    library: localBookLibrary,
                    epubSpineLayout: presentation.epubSpineLayout,
                    onChangeReadingMode: { mode in
                        applyHistoryReadingMode(mode, book: presentation.book)
                    }
                )
            }
        }
        .environment(\.bookCloseAction, BookCloseAction {
            historyLocalReader = nil
            return true
        })
        .readerSystemStatusBarHost(defaultColorScheme: nil)
    }

    private func openReadingHistoryItem(_ item: ReadingHistoryItem) {
        switch item.origin {
        case .online(let bookID, let sourceID, _, let detailURL, let chapterURL, _, let locator):
            if bookshelfViewModel.books.contains(where: { $0.bookID == bookID }) {
                presentReaderRoute(bookID: bookID, sourceID: sourceID, locator: locator)
                return
            }
            let resolvedSourceType = BookRuntimeKindStore.shared.resolvedSourceType(
                sourceID: sourceID, bookID: bookID,
                urls: [detailURL, chapterURL].compactMap { $0 }, fallbackSourceType: item.sourceType
            )
            let kind = ReaderDestinationKind(sourceType: resolvedSourceType)
            if kind == .text, !chapterURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if RootNavigationMechanism.usesPathDrivenStack {
                    navigationCoordinator.push(.historyTrialReader(item: item))
                } else {
                    historyTrialReaderItem = item
                }
            } else if let resolvedDetail = detailURL ?? ReadingDataHealth.detailURL(from: bookID),
                      !resolvedDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if RootNavigationMechanism.usesPathDrivenStack {
                    navigationCoordinator.push(.historyDetail(item: item))
                } else {
                    historyDetailItem = item
                }
            } else {
                appState.showToast(String(localized: "该记录缺少章节或详情链接，无法打开"))
            }

        case .local(let bookID, _):
            openLocalBook(bookID: bookID)
        }
    }

    /// Spotlight 搜索 PR5：原来只在"阅读足迹"的 `.local` 分支里内联；现在搜索结果点击
    /// 也要走同一条打开逻辑，抽成独立方法，两处共用、行为不变。
    /// 足迹/Spotlight 打开的阅读器里改阅读方式：就地换阅读器，ePub 版式沿用当前这份。
    private func applyHistoryReadingMode(_ mode: LocalBookReadingMode, book: LocalBook) {
        LocalBookReadingMode.store(mode, bookID: book.id)
        guard book.format != .txt, !book.isMOBIComic else { return }
        let epubRoot = book.format == .epub ? LocalBookReaderView.contentRoot(for: book, in: localBookLibrary) : nil
        let pdfURL = book.format == .pdf
            ? LocalBookFiles.directory(book.id).appendingPathComponent("original.pdf")
            : nil
        Task {
            let isComic = await LocalBookReadingKindResolver.resolveIsComic(
                mode: mode, book: book, epubRoot: epubRoot, pdfURL: pdfURL
            )
            guard var presentation = historyLocalReader, presentation.book.id == book.id else { return }
            presentation.isComic = isComic
            historyLocalReader = presentation
        }
    }

    private func openLocalBook(bookID: String, replacingCurrent: Bool = false) {
        guard let book = localBookLibrary.books.first(where: { $0.id == bookID }) else {
            appState.showToast(String(localized: "本地书籍已被移除"))
            return
        }
        if replacingCurrent { historyLocalOpeningBookID = nil }
        else if historyLocalOpeningBookID != nil || historyLocalReader != nil { return }
        guard book.format == .epub else {
            // PDF：与书架/详情入口一致，手动模式优先，自动模式查判定缓存，未判定过再异步采样。
            guard book.format == .pdf else {
                historyLocalReader = HistoryLocalReaderPresentation(
                    book: book,
                    epubSpineLayout: .unknown,
                    // 图片型 MOBI / AZW3 只有漫画一条路。
                    isComic: book.format.isMOBIComic
                )
                return
            }
            let mode = LocalBookReadingMode.stored(bookID: book.id)
            let decided: LocalPDFContentKind?
            switch mode {
            case .text: decided = .text
            case .comic: decided = .comic
            case .auto: decided = LocalPDFContentKindDetector.cachedKind(bookID: book.id)
            }
            if let decided {
                historyLocalReader = HistoryLocalReaderPresentation(
                    book: book,
                    epubSpineLayout: .unknown,
                    isComic: decided == .comic
                )
                return
            }
            let url = LocalBookFiles.directory(book.id).appendingPathComponent("original.pdf")
            historyLocalOpeningBookID = book.id
            Task {
                let kind = await Task.detached(priority: .userInitiated) {
                    LocalPDFContentKindDetector.detect(url: url, bookID: bookID)
                }.value
                guard historyLocalOpeningBookID == bookID else { return }
                historyLocalOpeningBookID = nil
                historyLocalReader = HistoryLocalReaderPresentation(
                    book: book,
                    epubSpineLayout: .unknown,
                    isComic: kind == .comic
                )
            }
            return
        }
        let readingMode = LocalBookReadingMode.stored(bookID: book.id)
        let root = LocalBookReaderView.contentRoot(for: book, in: localBookLibrary)
        historyLocalOpeningBookID = book.id
        Task {
            let (layout, isComic) = await Task.detached(priority: .userInitiated) {
                let layout = (try? EPUBPublicationParser.spineLayout(in: root)) ?? .unknown
                let isComic: Bool
                switch readingMode {
                case .comic:
                    isComic = true
                case .text:
                    isComic = false
                case .auto:
                    // 「原页」偏好只决定正文怎么排版，不再替用户否决漫画判定。
                    isComic = !layout.containsFixedPage && LocalComicPages.isComic(book, root: root)
                }
                return (layout, isComic)
            }.value
            guard historyLocalOpeningBookID == bookID else { return }
            historyLocalOpeningBookID = nil
            historyLocalReader = HistoryLocalReaderPresentation(
                book: book,
                epubSpineLayout: layout,
                isComic: isComic
            )
        }
    }

    private func openReadingHistoryDetail(_ item: ReadingHistoryItem) {
        guard case .online(let bookID, _, _, let detailURL, _, _, _) = item.origin else { return }
        if let bookshelfItem = bookshelfViewModel.books.first(where: { $0.bookID == bookID }) {
            let resolvedDetail = bookshelfItem.detailURL ?? detailURL ?? ReadingDataHealth.detailURL(from: bookID)
            guard let resolvedDetail, !resolvedDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                appState.showToast(String(localized: "该书籍缺少详情链接"))
                return
            }
            if RootNavigationMechanism.usesPathDrivenStack {
                navigationCoordinator.push(.historyDetail(item: item))
            } else {
                historyDetailItem = item
            }
            return
        }
        guard let resolvedDetail = detailURL ?? ReadingDataHealth.detailURL(from: bookID),
              !resolvedDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            appState.showToast(String(localized: "该记录缺少详情链接"))
            return
        }
        if RootNavigationMechanism.usesPathDrivenStack {
            navigationCoordinator.push(.historyDetail(item: item))
        } else {
            historyDetailItem = item
        }
    }

    @ViewBuilder
    private func makeHistoryTrialReaderView(for item: ReadingHistoryItem) -> some View {
        if case .online(let bookID, let sourceID, _, let detailURL, let chapterURL, let chapterTitle, let locator) = item.origin {
            let resolvedDetailURL = detailURL ?? ReadingDataHealth.detailURL(from: bookID)
            let chapter = ChapterItem(
                sourceID: sourceID,
                title: chapterTitle.isEmpty ? String(localized: "正文") : chapterTitle,
                url: chapterURL,
                detailUrl: resolvedDetailURL,
                bookUrl: resolvedDetailURL,
                index: locator?.chapterIndex ?? 0
            )
            let isBookshelf = bookshelfViewModel.books.contains(where: { $0.bookID == bookID })
            let vm = ReaderViewModel(
                bookID: bookID,
                bookTitle: item.title,
                bookAuthor: item.author == String(localized: "未知作者") ? nil : item.author,
                bookCoverURL: item.coverURL,
                bookCoverLocalPath: item.localCoverPath,
                bookDetailURL: resolvedDetailURL,
                sourceType: item.sourceType ?? "text",
                chapter: chapter,
                chapterListLoader: { forceRefresh, refreshContext in
                    guard let resolvedDetailURL else { return [] }
                    let context = ["bookUrl": resolvedDetailURL, "url": resolvedDetailURL]
                    let detail = try await container.fetchBookDetailUseCase.execute(
                        sourceID: sourceID, detailURL: resolvedDetailURL, book: context).0
                    let tocURL = preferredChapterListURL(for: detail, fallback: resolvedDetailURL)
                    var tocContext = context
                    tocContext["tocUrl"] = tocURL
                    tocContext["chapterListUrl"] = tocURL
                    tocContext["bookName"] = detail.displayTitle
                    return try await container.fetchChapterListUseCase.execute(
                        sourceID: sourceID, chapterListURL: tocURL, forceRefresh: forceRefresh,
                        refreshContext: refreshContext, bookContext: tocContext).0
                },
                searchBooksUseCase: container.searchBooksUseCase,
                fetchBookDetailUseCase: container.fetchBookDetailUseCase,
                fetchChapterListUseCase: container.fetchChapterListUseCase,
                fetchChapterContentUseCase: container.fetchChapterContentUseCase,
                saveReadingProgressUseCase: container.saveReadingProgressUseCase,
                progressRepository: container.progressRepository,
                bookExtraRepository: container.bookExtraRepository,
                restoreSavedProgress: true,
                isPersistedBookshelfEntry: isBookshelf,
                switchBookSourceUseCase: container.switchBookSourceUseCase,
                commitPreparedSourceSwitchUseCase: container.commitPreparedSourceSwitchUseCase
            )
            ReaderView(viewModel: vm)
        }
    }

    @ViewBuilder
    private func makeHistoryDetailView(for item: ReadingHistoryItem) -> some View {
        if case .online(let bookID, let sourceID, let sourceName, let detailURL, _, let chapterTitle, _) = item.origin {
            if let bookshelfItem = bookshelfViewModel.books.first(where: { $0.bookID == bookID }) {
                makeBookshelfDetailView(bookshelfItem, autoPresentSourceSwitch: false)
            } else {
                let resolvedDetailURL = detailURL ?? ReadingDataHealth.detailURL(from: bookID) ?? ""
                let searchItem = SearchBookItem(
                    sourceID: sourceID,
                    sourceName: sourceName,
                    sourceType: item.sourceType,
                    weight: 0,
                    bookName: item.title,
                    author: item.author == String(localized: "未知作者") ? nil : item.author,
                    detailUrl: resolvedDetailURL,
                    url: resolvedDetailURL,
                    cover: item.coverURL,
                    desc: nil,
                    category: nil,
                    status: nil,
                    lastChapterTitle: chapterTitle.isEmpty ? nil : chapterTitle,
                    wordCount: nil
                )
                makeBookDetailView(searchItem, preferredBookID: bookID)
            }
        }
    }

    private func readerDestinationKind(for item: BookshelfItemViewData) -> ReaderDestinationKind {
        // 经统一入口解析（手动模式 > 已确认正文类型 > 目录脚本声明 > 书源默认类型），
        // 带上 bookID 与详情/目录地址；聚合源里的漫画/听书不再落进文字阅读器。
        item.resolvedReadingDestinationKind()
    }

    /// 有声书统一由根视图全屏呈现（与悬浮球、详情页、目录同一入口）。返回 false 时照常推阅读页。
    private func presentAudioBookIfNeeded(_ item: BookshelfItemViewData) -> Bool {
        guard readerDestinationKind(for: item) == .audio else { return false }
        audioBookSession.presentFullPlayer(with: bookshelfViewModel.makeAudioPlayerViewModel(for: item))
        return true
    }

    /// 应用内跳转到阅读器：有声书改为全屏播放器，其余照常走 `.reader` 路由。
    private func presentReaderRoute(bookID: String, sourceID: String, locator: ReaderLocator? = nil) {
        if let item = bookshelfViewModel.books.first(where: { $0.bookID == bookID }),
           presentAudioBookIfNeeded(item) {
            return
        }
        navigationCoordinator.present(.reader(bookID: bookID, sourceID: sourceID, locator: locator))
    }

    /// 根栈内二级页面（仅 iOS 16.x path 驱动时经根路由值注册渲染）。
    /// 内容与其余系统页面内 `compatibleNestedNavigationDestination` 的 destination 保持一致。
    @ViewBuilder
    private func nestedRouteDestination(_ route: AppRoute) -> some View {
        switch route {
        case .discoverCollectionList(let entry):
            DiscoverCollectionListPage(
                entry: entry,
                sourceName: discoverSourceName,
                viewModel: discoverViewModel,
                onSelectBook: { discoverDetailBook = $0 }
            )
        case .readerSourceSwitch(let item):
            makeBookshelfDetailView(item, autoPresentSourceSwitch: true) { prepared in
                // 关掉换源详情回到阅读器，再把目标书的新源阅读页推到根路由。
                navigationCoordinator.pop()
                Task { @MainActor in
                    await bookshelfViewModel.load()
                    guard bookshelfViewModel.books.contains(where: { $0.bookID == prepared.targetBookID }) else { return }
                    presentReaderRoute(bookID: prepared.targetBookID, sourceID: prepared.targetSourceID)
                }
            }
        case .historyTrialReader(let item):
            makeHistoryTrialReaderView(for: item)
        case .historyDetail(let item):
            makeHistoryDetailView(for: item)
                .appZoomDestination(id: item.id, in: historyDetailZoomNamespace)
        case .readingStats:
            ReadingStatsPage(
                viewModel: ReadingStatsViewModel(repository: container.readingStatsRepository)
            )
            .hidesNavigationBarCompat(false)
        case .meDestination, .meExtra:
            StableViewModelHost(make: { makeMeViewModel() }) { viewModel in
                MeRoutePage(route: route, viewModel: viewModel, localLibrary: localBookLibrary,
                            sourceLibrary: sourceLibraryViewModel, onNavigate: { navigationCoordinator.push($0) })
                    .appContainerEnvironment(container)
            }
            .id(route)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func readerDestination(
        for item: BookshelfItemViewData,
        isInBookshelf: Bool = true,
        onSourceSwitch: (() -> Void)? = nil
    ) -> some View {
        switch readerDestinationKind(for: item) {
        case .audio:
            // 兜底：书架、详情、目录和链接都已改走全屏播放器，只有直接恢复的 `.reader` 路由会落到这里。
            StableViewModelHost(make: {
                audioBookSession.resolveSession(
                    with: bookshelfViewModel.makeAudioPlayerViewModel(for: item, isInBookshelf: isInBookshelf)
                )
            }) {
                AudioBookPlayerView(viewModel: $0)
            }
            .id(item.bookID)
        case .comic:
            ComicReaderBootstrapView(
                context: ComicLaunchContext(bookshelfItem: item),
                container: container,
                bookshelfItem: item,
                onRequestSourceSwitch: onSourceSwitch
            )
        case .video:
            BookshelfVideoReaderView(item: item, container: container, bookshelfViewModel: bookshelfViewModel, isInBookshelf: isInBookshelf)
        case .text:
            StableViewModelHost(make: { bookshelfViewModel.makeReaderViewModel(for: item, isInBookshelf: isInBookshelf) }) {
                ReaderView(viewModel: $0)
            }
            .id(item.bookID)
        }
    }

    @ViewBuilder
    private func makeBookshelfDetailView(
        _ item: BookshelfItemViewData,
        autoPresentSourceSwitch: Bool,
        onSourceSwitchCompleted: ((PreparedSourceSwitch) -> Void)? = nil
    ) -> some View {
        if let searchItem = item.asSearchBookItem(sourceName: sourceDisplayName(for: item.sourceID)) {
            makeBookDetailView(
                searchItem,
                preferredBookID: item.bookID,
                autoPresentSourceSwitch: autoPresentSourceSwitch,
                onSourceSwitchCompleted: onSourceSwitchCompleted
            )
        } else {
            Text("这本书缺少详情地址，暂时无法打开详情或换源。")
                .appFont(size: 15)
                .foregroundStyle(.secondary)
                .padding()
        }
    }

    private func sourceDisplayName(for sourceID: String) -> String {
        if let name = sourceLibraryViewModel.sources.first(where: { $0.alias == sourceID })?.name,
           !name.isEmpty {
            return name
        }
        if let name = discoverViewModel.sources.first(where: { $0.alias == sourceID })?.name,
           !name.isEmpty {
            return name
        }
        return sourceID
    }
}

// MARK: - Helper Functions

/// 目的地的 view model 只在首次出现时创建一次。父视图每次刷新都会重新求值导航目的地，
/// 直接在闭包里 make 会反复构造：文字阅读每次都要按缓存目录重新定位章节；
/// 有声书页面用 @ObservedObject 持有，会被换成一个没在播放的新播放器。
struct StableViewModelHost<Model: ObservableObject, Content: View>: View {
    @StateObject private var model: Model
    private let content: (Model) -> Content

    init(make: @escaping () -> Model, @ViewBuilder content: @escaping (Model) -> Content) {
        _model = StateObject(wrappedValue: make())
        self.content = content
    }

    var body: some View { content(model) }
}

/// 路由 / 深链 / 小组件 / 启动续读打开在架书时，先等「开书前阅读类型识别」完成再选阅读器，
/// 与书架点击共用 `BookshelfViewModel.resolveMediaTypeBeforeOpening`；已识别过的书直接渲染，不等。
private struct ReaderRouteHost<Content: View>: View {
    @ObservedObject var viewModel: BookshelfViewModel
    let item: BookshelfItemViewData
    let content: (BookshelfItemViewData) -> Content
    @State private var resolvedItem: BookshelfItemViewData?

    init(
        viewModel: BookshelfViewModel,
        item: BookshelfItemViewData,
        @ViewBuilder content: @escaping (BookshelfItemViewData) -> Content
    ) {
        self.viewModel = viewModel
        self.item = item
        self.content = content
    }

    var body: some View {
        let needsResolution = viewModel.needsMediaTypeResolution(for: item)
        Group {
            if let resolvedItem, resolvedItem.bookID == item.bookID {
                content(resolvedItem)
            } else if needsResolution {
                Color.clear
            } else {
                content(item)
            }
        }
        .task(id: "\(item.bookID)::\(needsResolution)") {
            guard needsResolution else {
                if resolvedItem?.bookID == item.bookID { resolvedItem = nil }
                return
            }
            let resolved = await viewModel.resolveMediaTypeBeforeOpening(item)
            guard !Task.isCancelled else { return }
            resolvedItem = resolved
        }
    }
}

/// 书架保存的是书源别名；与请求执行路径一样解析出书源（网页兜底地址、Cookie 分区），再打开原生播放页。
private struct BookshelfVideoReaderView: View {
    let item: BookshelfItemViewData
    let container: DependencyContainer
    let bookshelfViewModel: BookshelfViewModel
    var isInBookshelf = true
    @State private var playerViewModel: VideoPlayerViewModel?

    var body: some View {
        Group {
            if let playerViewModel {
                VideoPlayerView(viewModel: playerViewModel)
            } else {
                ProgressView("正在打开视频…")
            }
        }
        .task(id: item) {
            guard playerViewModel == nil else { return }
            let source = try? await container.sourceRepository.resolveBookSource(alias: item.sourceID)
            guard !Task.isCancelled else { return }
            let route = VideoReaderRoute(
                title: item.title,
                sourceURL: item.detailURL,
                baseURL: source?.normalized.sourceUrl,
                coverURL: item.coverURL ?? item.localCoverPath,
                sourceKey: source?.cookiePartitionKey
            )
            playerViewModel = bookshelfViewModel.makeVideoPlayerViewModel(
                for: item,
                sourceRepository: container.sourceRepository,
                webFallback: route,
                isInBookshelf: isInBookshelf
            )
        }
    }
}

// MARK: - View Extensions

/// 阅读器呈现方式判定。
///
/// iOS 16.x 根栈是 path 驱动的 `NavigationStack`，页面内再挂隐藏的
/// `NavigationLink(isActive:)` 属官方不支持的混用（见 `compatibleNestedNavigationDestination`
/// 与 `PathBoundNavigationRoot` 注释）；详情页用该通路推入最重的阅读器时，真机
/// （iOS 16.5.1）首帧冻结在 SwiftUI AttributeGraph / AutoLayout 并被 watchdog 终止。
/// 这类系统上阅读器改走卡片式详情已在用的全屏模态通路，种子 ViewModel 与退出
/// 回调不变；其余系统保持原导航推入。
enum ReaderPresentationPolicy {
    static func usesFullScreenCover(presentsReadersFullScreen: Bool, pathDrivenStack: Bool) -> Bool {
        presentsReadersFullScreen || pathDrivenStack
    }
}

extension View {
    /// 根栈路由目的地注册：由 `RootNavigationMechanism.current` 决定。iOS 16.x 用值注册
    /// （`navigationDestination(for:)`，与 `PathBoundNavigationRoot` 的 path 驱动配对）；
    /// iOS 17+ 直接绑定路由，避免每次重算根视图时重新构造布尔绑定、反复求值目的地。
    /// iOS 15 仍沿用隐藏的 NavigationLink。
    /// iOS 16 的 isPresented 包装在主题重建 / 栈 stale 时会"置位不 push"
    /// （点搜索、设置没反应，大退 App 才能进）；16.4–16.7 的兼容包装实际是隐藏的
    /// `NavigationLink(isActive:)`，与 NavigationStack 混用时代码驱动的 pop 会留下
    /// 空白页。值注册由栈统一按 path 内容解析，重建后自动恢复。
    @ViewBuilder
    func rootRouteDestination(
        route: Binding<AppRoute?>,
        @ViewBuilder destination: @escaping (AppRoute) -> some View
    ) -> some View {
        if #available(iOS 16.0, *) {
            if RootNavigationMechanism.usesPathDrivenStack {
                self.navigationDestination(for: AppRoute.self, destination: destination)
            } else if #available(iOS 17.0, *) {
                self.navigationDestination(item: route, destination: destination)
            } else {
                self.compatibleNavigationDestination(item: route, destination: destination)
            }
        } else {
            self.compatibleNavigationDestination(item: route, destination: destination)
        }
    }

    /// 卡片式详情里的阅读器改用全屏模态，其余页面仍按导航栈推入。
    @ViewBuilder
    func compatibleReaderDestination<Item: Identifiable, Destination: View>(
        item: Binding<Item?>,
        usesFullScreenCover: Bool,
        @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        if usesFullScreenCover {
            self.fullScreenCover(item: item) { value in
                destination(value)
                    .readerSystemStatusBarHost(defaultColorScheme: nil)
            }
        } else {
            self.compatibleNavigationDestination(item: item) { value in
                destination(value)
            }
        }
    }

    @ViewBuilder
    func compatibleNavigationDestination<Item, Destination: View>(
        item: Binding<Item?>,
        @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        if #available(iOS 17.0, *) {
            self.navigationDestination(
                isPresented: Binding(
                    get: { item.wrappedValue != nil },
                    set: { isPresented in
                        if !isPresented {
                            item.wrappedValue = nil
                        }
                    }
                )
            ) {
                if let value = item.wrappedValue {
                    destination(value)
                } else {
                    EmptyView()
                }
            }
        } else {
            self.background(
                NavigationLink(
                    destination: Group {
                        if let value = item.wrappedValue {
                            destination(value)
                        } else {
                            EmptyView()
                        }
                    },
                    isActive: Binding(
                        get: { item.wrappedValue != nil },
                        set: { isPresented in
                            if !isPresented {
                                item.wrappedValue = nil
                            }
                        }
                    )
                ) {
                    EmptyView()
                }
                .allowsHitTesting(false)
                .frame(width: 0, height: 0)
                .opacity(0)
            )
        }
    }

    /// 根栈内页面自己的二级目的地（详情页里的目录、换源、历史记录开书等）。
    /// iOS 16.x 的根栈是 path 驱动的 `NavigationStack`，页面内再挂隐藏的
    /// `NavigationLink(isActive:)` 属于 NavigationStack 与遗留链接混用（不支持的组合）；
    /// 因此 path 驱动的系统上由调用方改用 `navigationCoordinator.push(route)` 走根路由值注册
    /// （目的地在 `RootView.rootRouteDestination` 的 switch 里），这里不再挂载页面内目的地。
    /// 其余系统（iOS 17+ 的 `navigationDestination(isPresented:)`、iOS 15 的 NavigationView）
    /// 维持 `compatibleNavigationDestination(item:)`。
    @ViewBuilder
    func compatibleNestedNavigationDestination<Item, Destination: View>(
        item: Binding<Item?>,
        @ViewBuilder destination: @escaping (Item) -> Destination
    ) -> some View {
        if RootNavigationMechanism.usesPathDrivenStack {
            self
        } else {
            self.compatibleNavigationDestination(item: item, destination: destination)
        }
    }

    @ViewBuilder
    func hidesTabBarOnPush() -> some View {
        if #available(iOS 16.0, *) {
            toolbar(.hidden, for: .tabBar)
        } else {
#if canImport(UIKit)
            background(
                LegacyTabBarVisibilityBridge(hidden: true)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
            )
#else
            self
#endif
        }
    }

    /// - Parameter fullScreenBack: 传入后启用全屏右滑返回；配合
    ///   `disableMisTouchDuringSwipeBack(_:)` 可在滑动期间屏蔽页面点击。
    @ViewBuilder
    func hidesNavigationBarCompat(
        _ hidden: Bool = true,
        allowsBackGesture: Bool = true,
        onInterceptedBack: (() -> Void)? = nil,
        interactiveClose: BookInteractiveCloseAction? = nil,
        isNavigationRoot: Bool = false,
        keepsInvisibleBarOnRoot: Bool = false,
        fullScreenBack: FullScreenBackAction? = nil,
        backButtonAccessibilityIdentifier: String? = nil
    ) -> some View {
        // 模态弹窗根页（`isNavigationRoot && !keepsInvisibleBarOnRoot`）照旧真隐藏。
        // 首页根栈（`keepsInvisibleBarOnRoot == true`）在 iOS 26+ 保持导航栏挂载（全透明不接触摸、仅退回实际占用的栏高），
        // 使一级 → 二级推入与二级 → 三级同走 `isNavigationBarHidden: false → false`，避免 iOS 27 重建顶栏引起整栏闪动。
        // compiler(>=6.2)：scrollEdgeEffectHidden 是 iOS 26 新 API，旧版 Xcode 应急出包时走下面的分支。
        #if compiler(>=6.2)
        if #available(iOS 26.0, *), hidden, (!isNavigationRoot || keepsInvisibleBarOnRoot) {
            // iOS 26 起栏一隐藏（或藏掉返回键），系统返回手势（边缘与正文左侧）就收不到触摸，左滑返回整页失效。
            // 栏和返回键都留着但看不见：NavigationBackGesture 把栏调成全透明、不接触摸，并把栏占的高度退回给页面。
            toolbar(.visible, for: .navigationBar)
                .toolbarBackground(.hidden, for: .navigationBar)
                .scrollEdgeEffectHidden(true, for: .top)
                .background {
                    navigationBackGesture(isEnabled: allowsBackGesture, onInterceptedBack: onInterceptedBack,
                                          interactiveClose: interactiveClose, keepsInvisibleBar: true,
                                          prefersHiddenBar: hidden,
                                          isNavigationRoot: isNavigationRoot,
                                          fullScreenBack: fullScreenBack,
                                          backButtonAccessibilityIdentifier: backButtonAccessibilityIdentifier)
                }
        } else if #available(iOS 17.0, *) {
            toolbar(hidden ? .hidden : .visible, for: .navigationBar)
                .background {
                    navigationBackGesture(isEnabled: allowsBackGesture, onInterceptedBack: onInterceptedBack,
                                          interactiveClose: interactiveClose, prefersHiddenBar: hidden,
                                          isNavigationRoot: isNavigationRoot,
                                          fullScreenBack: fullScreenBack,
                                          backButtonAccessibilityIdentifier: backButtonAccessibilityIdentifier)
                }
        } else {
            navigationBarHidden(hidden)
                .background {
                    navigationBackGesture(isEnabled: allowsBackGesture, onInterceptedBack: onInterceptedBack,
                                          interactiveClose: interactiveClose, prefersHiddenBar: hidden,
                                          isNavigationRoot: isNavigationRoot,
                                          fullScreenBack: fullScreenBack,
                                          backButtonAccessibilityIdentifier: backButtonAccessibilityIdentifier)
                }
        }
        #else
        if #available(iOS 17.0, *) {
            toolbar(hidden ? .hidden : .visible, for: .navigationBar)
                .background {
                    navigationBackGesture(isEnabled: allowsBackGesture, onInterceptedBack: onInterceptedBack,
                                          interactiveClose: interactiveClose, prefersHiddenBar: hidden,
                                          isNavigationRoot: isNavigationRoot,
                                          fullScreenBack: fullScreenBack,
                                          backButtonAccessibilityIdentifier: backButtonAccessibilityIdentifier)
                }
        } else {
            navigationBarHidden(hidden)
                .background {
                    navigationBackGesture(isEnabled: allowsBackGesture, onInterceptedBack: onInterceptedBack,
                                          interactiveClose: interactiveClose, prefersHiddenBar: hidden,
                                          isNavigationRoot: isNavigationRoot,
                                          fullScreenBack: fullScreenBack,
                                          backButtonAccessibilityIdentifier: backButtonAccessibilityIdentifier)
                }
        }
        #endif
    }

    @ViewBuilder
    private func navigationBackGesture(isEnabled: Bool, onInterceptedBack: (() -> Void)?,
                                       interactiveClose: BookInteractiveCloseAction?, keepsInvisibleBar: Bool = false,
                                       prefersHiddenBar: Bool = false,
                                       isNavigationRoot: Bool = false,
                                       fullScreenBack: FullScreenBackAction? = nil,
                                       backButtonAccessibilityIdentifier: String? = nil) -> some View {
        #if canImport(UIKit)
        NavigationBackGesture(isEnabled: isEnabled, onInterceptedBack: onInterceptedBack,
                              interactiveClose: interactiveClose, keepsInvisibleBar: keepsInvisibleBar,
                              prefersHiddenBar: prefersHiddenBar,
                              isNavigationRoot: isNavigationRoot,
                              fullScreenBack: fullScreenBack,
                              backButtonAccessibilityIdentifier: backButtonAccessibilityIdentifier)
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        #endif
    }

    @ViewBuilder
    func onChangeCompat<Value: Equatable>(
        of value: Value,
        perform action: @escaping (Value) -> Void
    ) -> some View {
        if #available(iOS 17.0, *) {
            onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            onChange(of: value) { newValue in
                action(newValue)
            }
        }
    }
}

#if canImport(UIKit)
private struct LegacyTabBarVisibilityBridge: UIViewRepresentable {
    let hidden: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard hidden, let tabBarController = uiView.nearestTabBarController else {
            return
        }
        context.coordinator.apply(tabBarController)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.release()
    }

    final class Coordinator {
        private weak var tabBarController: UITabBarController?
        private var isActive = false

        func apply(_ tabBarController: UITabBarController) {
            guard !isActive else { return }
            self.tabBarController = tabBarController
            isActive = true
            LegacyTabBarVisibilityRegistry.retainHidden(for: tabBarController)
        }

        func release() {
            guard isActive else { return }
            isActive = false
            LegacyTabBarVisibilityRegistry.releaseHidden(for: tabBarController)
            tabBarController = nil
        }
    }
}

private enum LegacyTabBarVisibilityRegistry {
    private static var retainCount = 0
    private static var originalHiddenState: Bool?

    static func retainHidden(for tabBarController: UITabBarController) {
        if retainCount == 0 {
            originalHiddenState = tabBarController.tabBar.isHidden
        }
        retainCount += 1
        setTabBar(hidden: true, for: tabBarController)
    }

    static func releaseHidden(for tabBarController: UITabBarController?) {
        retainCount = max(0, retainCount - 1)
        guard retainCount == 0, let tabBarController else { return }
        setTabBar(hidden: originalHiddenState ?? false, for: tabBarController)
        originalHiddenState = nil
    }

    private static func setTabBar(hidden: Bool, for tabBarController: UITabBarController) {
        guard tabBarController.tabBar.isHidden != hidden else { return }
        tabBarController.tabBar.isHidden = hidden
        tabBarController.view.setNeedsLayout()
        tabBarController.view.layoutIfNeeded()
    }
}

extension UIView {
    var nearestTabBarController: UITabBarController? {
        var view: UIView? = self
        while let currentView = view {
            var responder: UIResponder? = currentView
            while let currentResponder = responder {
                if let tabBarController = currentResponder as? UITabBarController {
                    return tabBarController
                }
                responder = currentResponder.next
            }
            view = currentView.superview
        }
        return nil
    }
}
#endif

/// 从 `DiscoverView` 的环境读取下方「分类」边界算出的最大可用宽度，仅在悬浮顶栏模式下约束右侧组宽度。
private struct DiscoverDockHeaderTrailingContainer<Content: View>: View {
    @Environment(\.discoverDockHeaderTrailingMaxWidth) private var maxWidth
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: maxWidth, alignment: .trailing)
    }
}

/// 发现页单行顶栏的书源名文字样式：遵循 chromeCap 上限，防止特大字号撑破 38pt 胶囊。
private struct InkDiscoverTitleFont: ViewModifier {
    func body(content: Content) -> some View {
        if HomeHeaderAppearanceKind.active.usesDengxiaDiscoverTitleStyle {
            content.dengxiaChromeTitle(size: 14.5, bold: true)
        } else {
            content.appChromeFont(size: 14, weight: .semibold)
        }
    }
}

/// 持有 `SearchViewModel` 生命周期但不向 `RootView.body` 转发 `@Published` 变更，
/// 避免全书源搜索每 0.65s 进度刷新时连带重算主页与发现页顶栏。
private final class RootSearchViewModelHolder: ObservableObject {
    let searchViewModel: SearchViewModel

    init(_ searchViewModel: SearchViewModel) {
        self.searchViewModel = searchViewModel
    }
}

/// 主题切换时的内容树重建策略。
/// - iOS 17+（非宿主保活）：用 `.id(renderIdentity)` 整树重建；
/// - iOS 26+ 悬浮导航栏（`preservesHost == true`）：外层不重建 `NavigationStack` / `TabView`，
///   改为在各标签页内容与抽屉内局部重建，避免切主题时底栏选区从首项滑回；
/// - iOS 16：不重建整树（防 AttributeGraph 布局环），SwiftUI 靠环境与 `.active` 刷新、UIKit 表格靠局部检测刷新。
private struct ThemeRenderIdentity: ViewModifier {
    @ObservedObject var skinStore: AppSkinStore
    var preservesHost = false

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *), !preservesHost {
            content.id(skinStore.renderIdentity)
        } else {
            content
        }
    }
}

#if DEBUG
private struct RootSkinStateDiagnosticProbe: View {
    @ObservedObject var bookshelfViewModel: BookshelfViewModel
    @ObservedObject var searchViewModel: SearchViewModel
    let rootObjectIDs: [String]
    let listeningSessionID: String

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityLabel("皮肤状态诊断")
            .accessibilityValue(AppSkinStateSnapshot(
                rootObjectIDs: rootObjectIDs,
                searchKeyword: searchViewModel.keyword,
                searchResultTitles: searchViewModel.results.map(\.bookName),
                shelfTitles: bookshelfViewModel.books.map(\.title),
                listeningSessionID: listeningSessionID
            ).encoded)
            .accessibilityIdentifier("app.skin.state")
    }
}
#endif

/// 待导入的配置文件（用 UUID 作为 Identifiable，便于同一个文件重复打开时重新弹窗）。
struct PendingConfigurationImport: Identifiable {
    let id = UUID()
    let url: URL
}

private struct RootAuthorSearchPresentation: Identifiable {
    let id = UUID()
    let author: String
}
