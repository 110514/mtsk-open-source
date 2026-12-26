//
//  ComicReaderView.swift
//  mtsk
//
//  PR-4/PR-8：漫画阅读页面（统一阅读器外壳 + UIKit 内容引擎）。
//  外壳接入统一阅读器：ReaderTopBar / ReaderBottomControls / ReaderPanelShell /
//  ReaderPanelTransitionState / ReaderCapabilities，顶栏、底栏与面板随纸墨、经典皮肤统一切换。
//  菜单显示时不盖拦截层：轻点与滑动直接落到内容引擎，滑动会先收起菜单再照常翻页 / 滚动。
//  漫画独有功能全部保留：
//  - 翻页方式（滚动／平移／卡片）与反转方向开关的「翻页」底栏入口
//  - 右下角进度浮标：章节标题 + 页进度（+ 全书百分比）
//  - 漫画阅读设置：侧滑返回方式、进度信息、漫画背景、滚动
//  - 「更多」：加入书架、缓存本章供离线阅读、重试失败项、取消当前下载
//  缓存入口收容在「更多」面板；换源由调用方经 onRequestSourceSwitch 接入。
//

import SwiftUI
import UIKit

@MainActor struct ComicReaderView: View {
    @StateObject var viewModel: ComicReaderViewModel
    @ObservedObject var settings: ComicReaderSettings
    /// 动效与文字阅读器统一（AppMotion.panel + ReduceMotion 降级）。
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var inheritedColorScheme
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme
    @Environment(\.appRootColorScheme) private var appRootColorScheme

    /// 书名（参考顶栏标题）。
    let bookTitle: String
    /// 会话书源身份（E2E 核对换源后 session 真的换了；仅测试读取）。
    let sessionSourceID: String

    /// 与小说 barsHidden=true 一致：进书默认不展示工具栏，点按正文中央显示。
    @State private var isChromeVisible = false
    @State private var didRequestReaderExit = false
    @AppStorage(ReaderPopGestureMode.comicPopGestureKey) private var popGestureType = ReaderPopGestureMode.guarded.rawValue
    /// 底部面板（翻页方式／漫画阅读／更多）统一走阅读器的三段状态机与面板外壳，
    /// 面板锚定在底栏工具栏上方，不遮挡底部四个菜单项。
    @State private var panelState = ReaderPanelTransitionState<ComicPanel>()
    @State private var panelNavigation = ReaderPanelNavigation<ComicPanel>()
    @State private var panelContentDirection = ReaderPanelNavigation<ComicPanel>.Direction.replace
    /// 与在线 / 本地阅读器共用同一份阅读偏好（常亮、隐藏小横条等底部沉浸开关）。
    @StateObject private var readerPreferences = ReaderPreferencesStore()
    @AppStorage(ReaderTimedKeepScreenOn.storageKey) private var keepScreenOnMinutes = 0
    @State private var isAddingToBookshelf = false
    @State private var bookshelfSaveError: String?
    @State private var bookshelfToast: String?

    /// 离线下载进度文案（装配层驱动；nil 时不显示）。
    var downloadProgressText: String?

    var onOpenCatalog: (() -> Void)?
    var onRequestCacheCurrent: (() -> Void)?
    var onRequestCancelDownload: (() -> Void)?
    var onRequestRetryFailed: (() -> Void)?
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
        downloadProgressText: String? = nil,
        onOpenCatalog: (() -> Void)? = nil,
        onRequestCacheCurrent: (() -> Void)? = nil,
        onRequestCancelDownload: (() -> Void)? = nil,
        onRequestRetryFailed: (() -> Void)? = nil,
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
        self.downloadProgressText = downloadProgressText
        self.onOpenCatalog = onOpenCatalog
        self.onRequestCacheCurrent = onRequestCacheCurrent
        self.onRequestCancelDownload = onRequestCancelDownload
        self.onRequestRetryFailed = onRequestRetryFailed
        self.onRequestSourceSwitch = onRequestSourceSwitch
        self.isInBookshelf = isInBookshelf
        self.onAddToBookshelf = onAddToBookshelf
        self.onRequestAuthLogin = onRequestAuthLogin
        self.onDismiss = onDismiss
    }

    @State private var viewportSafeAreaInsets = EdgeInsets()

    /// 漫画阅读器底部面板：翻页方式、漫画阅读设置、更多。
    private enum ComicPanel: String, Identifiable {
        case pageTurn
        case settings
        case more

        var id: String { rawValue }

        var title: String {
            switch self {
            case .pageTurn: return "翻页方式"
            case .settings: return "漫画阅读"
            case .more: return "更多"
            }
        }
    }

    /// 漫画能力配置：与统一外壳共用入口过滤（无书签、笔记、听书与章节缓存；保留换源与翻页菜单）。
    private var capabilities: ReaderCapabilities { .comic }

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
        .hidesNavigationBarCompat(
            allowsBackGesture: allowsReaderBackGesture
        )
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
            syncPageTurn()
            viewModel.prefetchNextChapterImages()
        }
        .onDisappear { viewModel.cancelImagePrefetch() }
        .modifier(ComicChangeModifier(value: settings.prefetchingEnabled) {
            viewModel.prefetchNextChapterImages()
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
                onTapCenter: toggleChrome,
                onSwipeWhileChromeVisible: hideChrome,
                onRequestChapter: { index in Task { await viewModel.loadScrollChapter(index) } }
            )
            .id("comic-scroll-engine")
        } else {
            ComicPageBridgeView(
                session: viewModel,
                isChromeVisible: $isChromeVisible,
                isRightToLeft: reversesPageTurnDirection,
                isCardMode: settings.pageTurn.isCard,
                comicBackground: settings.comicBackground,
                comicBackgroundSystemIsDark: deviceColorScheme == .dark,
                onTapCenter: toggleChrome,
                onSwipeWhileChromeVisible: hideChrome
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
    private static var chromeInactive: Color { ReadingChromeStyle.inactive }

    /// 选中态与文字阅读器强调色同源（香色红 / 朱砂）。
    private static var accent: Color { ReadingChromeStyle.accent }

    /// 统一壳子的顶栏与底栏：常驻并按沉浸状态整体滑出 / 滑入，
    /// 底部控件随工具栏一起下沉收起（与在线 / 本地阅读器的 chrome 动效一致）。
    private var chromeBars: some View {
        let topHeight = comicSafeAreaTopInset + ReadingChromeStyle.topBarHeight
        let bottomHeight = bottomChromeHeight
        return ZStack {
            topOverlay
                .readerChromeBarVisibility(isChromeVisible, hiddenOffset: -topHeight, reduceMotion: reduceMotion, animation: readerChromeAnimation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            bottomOverlay
                .readerChromeBarVisibility(isChromeVisible, hiddenOffset: bottomHeight, reduceMotion: reduceMotion, animation: readerChromeAnimation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .ignoresSafeArea()
    }

    /// 底栏上方是否有下载 / 加载 / 错误状态行。
    private var hasDownloadStatusLine: Bool {
        downloadProgressText != nil || viewModel.isLoadingChapter || viewModel.chapterErrorMessage != nil
    }

    /// 整块底栏高度（可选状态行 + 进度行 + 工具栏 + 底部安全区）：
    /// 底栏隐藏位移与进度浮标的同向位移共用，保证两者一起下沉、一起浮出。
    private var bottomChromeHeight: CGFloat {
        let layout = ReaderBottomBarLayout()
        return comicSafeAreaBottomInset + layout.height + (hasDownloadStatusLine ? 24 : 0)
    }

    @ViewBuilder
    private var topOverlay: some View {
        let isInk = AppSkinLayout.active.readerBars.isInk
        let bar = ReaderTopBar(
            style: isInk ? .ink : .classic,
            bookTitle: bookTitle,
            isBookmarked: false,
            showsBookmark: capabilities.showsBookmarks,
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
        .readerHeaderPullDown(isEnabled: allowsReaderBackGesture && isChromeVisible) {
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
            Group { downloadStatusLine }
                .frame(maxWidth: .infinity)
                .background(layout.background)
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
        return ReaderBottomChapterStepper(
            canGoPrevious: (viewModel.chapterPosition ?? 0) > 0,
            canGoNext: !viewModel.isLastChapter(viewModel.currentChapterIndex),
            progress: ReaderPaginationController.progress(
                currentPage: viewModel.currentPageIndex,
                totalPages: totalPages
            ),
            currentPage: viewModel.currentPageIndex,
            totalPages: totalPages,
            onPrevious: { Task { await viewModel.previousChapter() } },
            onNext: { Task { await viewModel.nextChapter() } },
            onScrub: { value in
                guard let total = viewModel.currentManifest?.pages.count,
                      let page = ReaderPaginationController.pageIndex(forProgress: value, totalPages: total) else { return }
                let chapter = viewModel.currentChapterIndex
                Task { await viewModel.moveToChapter(chapter, page: page) }
            }
        )
    }

    private var bottomBarItems: [ReaderBottomBar.Item] {
        ReaderBottomBar.makeItems(
            capabilities: capabilities,
            accessibilityIDPrefix: "comic.tab",
            isSelected: { id in
                switch id {
                case "pageTurn": return activePanel == .pageTurn
                case "settings": return activePanel == .settings
                default: return false
                }
            },
            action: { id in
                switch id {
                case "catalog":
                    closeActivePanelIfNeeded()
                    onOpenCatalog?()
                case "pageTurn":
                    togglePanel(.pageTurn)
                case "settings":
                    togglePanel(.settings)
                case "sourceSwitch":
                    closeActivePanelIfNeeded()
                    onRequestSourceSwitch?()
                default:
                    break
                }
            }
        )
    }

    /// 经典皮肤下漫画 chrome 恒为深色（comicForcesDarkScheme）；其余主题随 App 外观与真实设备明暗切换。
    private var panelColorScheme: ColorScheme {
        readerChromeColorScheme
    }

    private func panelShell(for panel: ComicPanel) -> some View {
        let layout = ReaderBottomBarLayout()
        return ReaderPanelShell(
            title: panel.title,
            onClose: { closeActivePanel() },
            idealContentHeight: idealContentHeight(for: panel),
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

    @ViewBuilder
    private func panelContent(_ panel: ComicPanel) -> some View {
        switch panel {
        case .pageTurn:
            pageTurnPanelContent
        case .settings:
            ComicReaderSettingsPanel(settings: settings)
        case .more:
            morePanelContent
        }
    }

    /// 面板内容区理想高度（不含 44pt 标题栏）；外壳会按容器可用高度截断并内部滚动。
    private func idealContentHeight(for panel: ComicPanel) -> CGFloat {
        switch panel {
        case .pageTurn:
            return CGFloat(ComicPageTurnMode.allCases.count) * 46 + 16 + 46
        case .settings:
            return 620
        case .more:
            var rows = 1 // 缓存本章供离线阅读
            if onAddToBookshelf != nil, !isInBookshelf { rows += 1 }
            if onRequestRetryFailed != nil { rows += 1 }
            if onRequestCancelDownload != nil { rows += 1 }
            return CGFloat(rows) * 46 + 16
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
            reversePageTurnRow
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
    }

    /// 反转方向作用于平移与卡片；上下滚动时保留原值但禁用开关。
    private var reversePageTurnRow: some View {
        let isEnabled = settings.pageTurn.supportsDirectionReversal
        return HStack(spacing: 12) {
            Text("反转翻页方向")
                .appChromeFont(size: 15, weight: .medium)
                .foregroundStyle(ReadingChromeStyle.onChrome(isEnabled ? 0.9 : 0.48))
            Spacer(minLength: 8)
            Toggle("反转翻页方向", isOn: $settings.reversePageTurnDirection)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(ReaderSettingsStyle.accent)
                .disabled(!isEnabled)
                .accessibilityIdentifier("comic.pageTurn.reverseDirection")
        }
        .padding(.horizontal, AppSpacing.large)
        .padding(.vertical, 10)
        .frame(minHeight: 46)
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

    /// 「更多」（原确认对话框迁入统一面板）：加入书架、离线缓存与下载控制。
    private var morePanelContent: some View {
        VStack(spacing: 0) {
            if onAddToBookshelf != nil, !isInBookshelf {
                moreActionRow(
                    title: isAddingToBookshelf ? "正在加入…" : "加入书架",
                    systemImage: "plus",
                    isDisabled: isAddingToBookshelf
                ) {
                    closeActivePanel()
                    saveToBookshelf()
                }
                ReaderSettingsDivider()
            }
            moreActionRow(title: "缓存本章供离线阅读", systemImage: "arrow.down.circle") {
                closeActivePanel()
                onRequestCacheCurrent?()
            }
            if let onRequestRetryFailed {
                ReaderSettingsDivider()
                moreActionRow(title: "重试失败项", systemImage: "arrow.clockwise") {
                    closeActivePanel()
                    onRequestRetryFailed()
                }
            }
            if let onRequestCancelDownload {
                ReaderSettingsDivider()
                moreActionRow(title: "取消当前下载", systemImage: "xmark.circle", role: .destructive) {
                    closeActivePanel()
                    onRequestCancelDownload()
                }
            }
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
    }

    private func moreActionRow(
        title: String,
        systemImage: String,
        role: ButtonRole? = nil,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isDestructive = role == .destructive
        return Button(role: role, action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .appChromeFont(size: 16, weight: .medium)
                    .foregroundStyle(isDestructive ? Color.red : ReaderSettingsStyle.accent)
                    .frame(width: 24)
                Text(title)
                    .appChromeFont(size: 15, weight: .medium)
                    .foregroundStyle(isDestructive ? Color.red : ReadingChromeStyle.onChrome(0.9))
                Spacer(minLength: 0)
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
        panelContentDirection = panelNavigation.open(panel, asDetail: false)
        let animation = panelState.openingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        withAnimation(animation) {
            panelState.applyOpen(panel)
        }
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

    // MARK: - chrome 显隐与返回手势

    private func toggleChrome() {
        AppHaptics.light()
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

    private var allowsReaderBackGesture: Bool {
        ReaderChromePolicy.allowsComicBackGesture(
            mode: ReaderPopGestureMode(rawValue: popGestureType) ?? .always,
            isChromeVisible: isChromeVisible,
            isBlockedByPanel: activePanel != nil || renderedPanel != nil,
            isExiting: didRequestReaderExit
        )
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
        if let downloadProgressText {
            Text(downloadProgressText)
                .appChromeFont(size: 11)
                .foregroundStyle(Self.chromeInactive)
                .lineLimit(1)
        }
        if viewModel.isLoadingChapter {
            ProgressView()
                .tint(ReadingChromeStyle.onChrome(0.8))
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

    /// 右下角进度浮标：章节标题 + 页进度（+ 全书百分比）。
    /// 固定在页面右下角、「下一章」控件正上方；显隐与底部菜单栏同步：
    /// 菜单栏出现时随它一起上移并渐显，回到阅读状态时随它一起下移并渐隐。
    @ViewBuilder
    private var progressBadge: some View {
        let text = viewModel.progressText()
        if !text.isEmpty {
            Text(text)
                .font(Font(settings.showChapterTitle ? settings.chapterHeaderStyle.font : UIFont.systemFont(ofSize: 12, weight: .medium)))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(Color.black.opacity(0.62)))
                .padding(.trailing, AppSpacing.compact)
                .padding(.bottom, progressBadgeBottomInset)
                // 与底栏同一条位移量、同一条动画曲线：浮标跟随底部菜单栏下移渐隐 / 浮出渐显。
                .readerChromeBarVisibility(
                    isChromeVisible,
                    hiddenOffset: bottomChromeHeight,
                    reduceMotion: reduceMotion,
                    animation: readerChromeAnimation
                )
                .accessibilityLabel(text)
                .accessibilityIdentifier("comic.progress.badge")
        }
    }

    /// 进度浮标底边到屏幕物理底边的距离：整块底栏高度再留 8pt，
    /// 让「下一章」所在的进度行恰好落在浮标与底部四个菜单之间。
    private var progressBadgeBottomInset: CGFloat { bottomChromeHeight + 8 }

    private var comicSafeAreaTopInset: CGFloat { viewportSafeAreaInsets.top }
    private var comicSafeAreaBottomInset: CGFloat { viewportSafeAreaInsets.bottom }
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
