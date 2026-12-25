//
//  DiscoverView.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import SwiftUI

struct DiscoverView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @EnvironmentObject private var container: DependencyContainer
    @EnvironmentObject private var authCoordinator: SourceAuthenticationCoordinator
    @ObservedObject var viewModel: DiscoverViewModel
    @State private var activeLoadTask: Task<Void, Never>?
    @State private var availableWidth: CGFloat = WindowMetrics.current.width
    @State private var categoryLayoutCache = DiscoverCategoryLayoutCache()
    @State private var highlightCache = DiscoverHighlightCache()
    @State private var isCategoriesExpanded = false
    @State private var expandedCategoryDimensions: Set<String> = []
    @State private var isControlsSheetPresented = false
    @State private var pendingExploreControl: ExploreControlSelection?
    @State private var sourceSheetAlias: String?
    @State private var sourceSheetUsesDiscoverResume = false
    @AppStorage(DiscoverDisplayModePreference.discoverModeStorageKey)
    private var discoverDisplayModeRaw = DiscoverDisplayModePreference.followTheme.rawValue
    let bottomSafeAreaInset: CGFloat
    /// 沉浸式顶部内边距：内容顶到屏幕最上沿后，初始内容靠它让开状态栏 + 透明顶栏。0 = 旧布局。
    let topContentInset: CGFloat
    let onManageSources: () -> Void
    let onOpenSourceSettings: (String) -> Void
    let onSearch: (String, String?) -> Void
    let onSelectBook: (SearchBookItem) -> Void
    /// 精选/分类卡进入某个入口的完整列表页。iOS 16.x（path 驱动根栈）经根路由值注册推入，
    /// 其余系统由 `DiscoverCollections` 用页面内目的地推送，不会调用。
    let onOpenCollectionList: (DiscoverFilterEntry) -> Void
    /// 沉浸式标题栏：放在滚动内容最上方，随内容一起滚走（玻璃开启时由根视图传入）。
    let scrollHeader: AnyView?

    private var accent: Color { appearance.accent }
    /// 筛选区超过这么多行才折叠（香色默认全部展开）。
    private let collapsedRowLimit = 2

    init(
        viewModel: DiscoverViewModel,
        bottomSafeAreaInset: CGFloat,
        topContentInset: CGFloat = 0,
        onManageSources: @escaping () -> Void,
        onOpenSourceSettings: @escaping (String) -> Void,
        onSearch: @escaping (String, String?) -> Void,
        onSelectBook: @escaping (SearchBookItem) -> Void,
        onOpenCollectionList: @escaping (DiscoverFilterEntry) -> Void,
        scrollHeader: AnyView? = nil
    ) {
        self.viewModel = viewModel
        self.bottomSafeAreaInset = bottomSafeAreaInset
        self.topContentInset = topContentInset
        self.onManageSources = onManageSources
        self.onOpenSourceSettings = onOpenSourceSettings
        self.onSearch = onSearch
        self.onSelectBook = onSelectBook
        self.onOpenCollectionList = onOpenCollectionList
        self.scrollHeader = scrollHeader
    }

    var body: some View {
        // 图书瀑布流列表与流式分类容器 (可完整原生滑动，绝不锁屏)
        // 根直接是 ScrollView，系统标签栏才能识别主滚动视图并在滚动时最小化。
        ScrollView {
            if let scrollHeader {
                scrollHeader
                    .padding(.top, topContentInset)
            }
            discoverContent
                .padding(.top, scrollHeader == nil ? topContentInset : 0)
                .padding(.bottom, bottomSafeAreaInset)
        }
        .ignoresSafeArea(.container, edges: scrollHeader == nil ? .bottom : Edge.Set([.top, .bottom]))
        .hideTopScrollEdgeWhenImmersive(topContentInset > 0)
        .accessibilityIdentifier("discover.scroll")
        .scrollViewRefreshable {
            await viewModel.refreshCurrentSource()
        }
        .background(pageBackground)
        .background(
            GeometryReader { geo in
                Color.clear.preference(key: DiscoverWidthPreferenceKey.self, value: geo.size.width)
            }
        )
        .onPreferenceChange(DiscoverWidthPreferenceKey.self) { newWidth in
            if newWidth > 0 && abs(availableWidth - newWidth) > 1 {
                availableWidth = newWidth
            }
        }
        .task {
            await viewModel.activateAndSyncAfterAppear()
        }
        .onDisappear {
            activeLoadTask?.cancel()
            activeLoadTask = nil
            viewModel.cancelActiveLoads()
        }
        .ignoresSafeArea(.keyboard)
        .onChangeCompat(of: viewModel.selectedSource?.alias) { _ in
            expandedCategoryDimensions.removeAll()
        }
        .onChangeCompat(of: authCoordinator.pending?.source.alias) { alias in
            guard !viewModel.isDeactivated else {
                sourceSheetAlias = nil
                sourceSheetUsesDiscoverResume = false
                return
            }
            // 登录面板里的「书源设置」等按钮会改源变量；仅在实际发生变更时重新生成发现分类。
            if let alias {
                sourceSheetAlias = alias
                sourceSheetUsesDiscoverResume = authCoordinator.pending?.intent?.action?.kind == .reloadDiscoverEntry
                viewModel.beginAuthSheetObservation(for: alias)
            } else if let closed = sourceSheetAlias {
                let usesDiscoverResume = sourceSheetUsesDiscoverResume
                sourceSheetAlias = nil
                sourceSheetUsesDiscoverResume = false
                if usesDiscoverResume,
                   closed == viewModel.selectedSource?.alias,
                   authCoordinator.phase != .idle {
                    // 发现页直接登录成功时由 `.reloadDiscoverEntry` 恢复动作负责刷新一次，避免重复请求。
                    viewModel.clearAuthSheetObservation(for: closed)
                    return
                }
                if viewModel.consumeAuthSheetRefreshIfNeeded(closedSourceAlias: closed) {
                    startLoad { await viewModel.refreshCurrentSource() }
                }
            }
        }
        .sheet(isPresented: $isControlsSheetPresented, onDismiss: runPendingExploreControl) {
            controlsSheet
        }
        .pageLifecycleLog("DiscoverView") {
            "source=\(viewModel.selectedSource?.alias ?? "nil") items=\(viewModel.items.count) loading=\(viewModel.isLoading)"
        }
    }

    private var discoverContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            sourceActionBar
            XBSCommunityEntryBar(alias: viewModel.selectedSource?.alias, onSelectBook: onSelectBook)
            if let notice = visibleExploreControlNotice {
                DiscoverSourceNotice(text: notice)
                    .padding(.horizontal, AppSpacing.standard)
                    .padding(.top, AppSpacing.small)
                    .onTapGesture { viewModel.clearExploreControlNotice() }
            }

            if let hintText = userFacingHintText {
                DiscoverSourceNotice(text: hintText)
                    .padding(.horizontal, AppSpacing.standard)
                    .padding(.top, 10)
            }

            if viewModel.selectedSource == nil, !viewModel.isLoading, viewModel.items.isEmpty,
               viewModel.errorMessage == nil {
                AppPageStateView(kind: .empty, title: String(localized: "未选择书源"), systemImage: "books.vertical",
                                 actionTitle: String(localized: "管理书源"), action: onManageSources)
                    .padding(.top, 28)
            } else if prefersCurated && canBrowseCollections {
                DiscoverCollections(
                    viewModel: viewModel,
                    sourceName: currentSourceName,
                    onSelectBook: onSelectBook,
                    reloadKey: viewModel.curatedReloadRevision,
                    onOpenCollectionList: onOpenCollectionList
                ) {
                    if placesActionsInlineInCollections {
                        DiscoverCollectionTrailingActions {
                            // 新界面吸附时齿轮已在滚动顶栏的书源名同一行，这里不再重复。
                            if !embedsInDockHeader {
                                discoverSettingsTrigger {
                                    DiscoverDengxiaSettingsLabel()
                                }
                            }
                        } controls: {
                            discoverControlsTrigger { _, activeSummary in
                                DiscoverDengxiaControlsLabel(activeSummary: activeSummary)
                            }
                        }
                    }
                }
            } else {
                topTabBar
                if !viewModel.activeEntries.isEmpty {
                    categoryFlowLayout
                    // 透明页面底（灯下）不画整行分隔线，免得在山水底上出现接缝。
                    if !appearance.hasTransparentPageBackground {
                        Divider().overlay(Color(.separator).opacity(0.3)).inkHairlineIfRefined()
                    }
                }
                bookFeed
            }
        }
    }

    private var canBrowseCollections: Bool {
        !viewModel.categoryEntries.isEmpty || !viewModel.rankingEntries.isEmpty || !viewModel.dataEntries.isEmpty
    }

    private var resolvedDiscoverDisplayMode: DiscoverDisplayMode {
        if UserDefaults.standard.object(forKey: DiscoverDisplayModePreference.discoverModeStorageKey) != nil {
            return DiscoverDisplayModePreference.fromRaw(discoverDisplayModeRaw)
                .resolved(themeDefault: ThemePresentationDefaults.active.discoverDisplayMode)
        }
        return DiscoverDisplayModePreference.resolved(
            in: .standard,
            themeDefault: ThemePresentationDefaults.active.discoverDisplayMode
        )
    }

    private var prefersCurated: Bool {
        resolvedDiscoverDisplayMode == .curated
    }

    private var discoverSourceIdentifier: String {
        guard let alias = viewModel.selectedSource?.alias, !alias.isEmpty else {
            return "discover.source.none"
        }
        return "discover.source.\(alias)"
    }

    private var placesSettingsInlineWithTabs: Bool {
        // 新界面吸附时齿轮已移到滚动顶栏的书源名同一行，频道栏不再重复显示。
        !embedsInDockHeader
            && !appearance.keepsActionsInSourceRow
            && !(prefersCurated && canBrowseCollections)
            && viewModel.exploreControls.isEmpty
            && !resolveTopTabs().isEmpty
    }

    private var placesActionsInlineInCollections: Bool {
        !appearance.keepsActionsInSourceRow
            && prefersCurated
            && canBrowseCollections
            && DiscoverCollectionsLayout.hasMultipleTabs(
                categoryEntries: viewModel.categoryEntries,
                rankingEntries: viewModel.rankingEntries,
                dataEntries: viewModel.dataEntries
            )
    }

    private var bookFeed: some View {
        DiscoverBookFeedSection(
            items: viewModel.items,
            isLoading: viewModel.isLoading,
            errorMessage: viewModel.errorMessage,
            emptyMessage: emptyFeedMessage,
            isLoadingMore: viewModel.isLoadingMore,
            canLoadMore: viewModel.canLoadMore,
            onLoadMore: { await viewModel.loadMore() },
            onReachEnd: { await viewModel.loadMoreIfNeeded(currentItem: $0) },
            onRetry: { startLoad { await viewModel.retryCurrentEntry() } },
            secondaryActionTitle: String(localized: "尝试其他书源"),
            onSecondaryAction: { viewModel.isSourceSheetPresented = true },
            onSelectBook: onSelectBook
        )
        .id(viewModel.bookListIdentity)
        .padding(.top, AppSpacing.xSmall)
        .padding(.bottom, AppSpacing.large)
    }

    /// 新界面（悬浮导航栏）里，顶栏已经把「书源名 + 登录 + 书源设置（齿轮）」放在同一行，
    /// 灯下的书源行再画一遍就是重复入口，这里只保留筛选。
    private var embedsInDockHeader: Bool { scrollHeader != nil }

    @ViewBuilder
    private var sourceActionBar: some View {
        switch appearance {
        case .dengxia:
            if embedsInDockHeader {
                // 书源名、登录与设置都在滚动顶栏同一行；这里只保留筛选入口。
                if !viewModel.exploreControls.isEmpty {
                    DiscoverDengxiaTrailingActions {
                        discoverControlsTrigger { _, activeSummary in
                            DiscoverDengxiaControlsLabel(activeSummary: activeSummary)
                        }
                    }
                }
            } else {
                DiscoverDengxiaSourceRow {
                    discoverSourceSwitchTrigger {
                        DiscoverDengxiaSourceTitleLabel(title: currentSourceName)
                    }
                } login: {
                    discoverLoginTrigger { source in
                        DiscoverDengxiaLoginCapsule {
                            SourceLoginStatusLabel(source: source, compact: true)
                        }
                    }
                } settings: {
                    discoverSettingsTrigger {
                        DiscoverDengxiaSettingsLabel()
                    }
                } controls: {
                    discoverControlsTrigger { _, activeSummary in
                        DiscoverDengxiaControlsLabel(activeSummary: activeSummary)
                    }
                }
            }
        case .classic, .ink, .yelan:
            if viewModel.selectedSource != nil,
               !placesActionsInlineInCollections,
               !viewModel.exploreControls.isEmpty {
                DiscoverStandardSourceActionBar(
                    accent: accent,
                    showsDivider: !(prefersCurated && canBrowseCollections)
                ) {
                    discoverControlsTrigger { summary, _ in
                        DiscoverStandardControlsLabel(summary: summary)
                    }
                } settings: {
                    // 新界面里齿轮已经在书源名同一行的最右侧，这里只留筛选。
                    if !embedsInDockHeader {
                        discoverSettingsTrigger {
                            DiscoverStandardSettingsLabel()
                        }
                    }
                }
            }
        }
    }

    private func discoverSourceSwitchTrigger<Label: View>(
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            viewModel.isSourceSheetPresented = true
        } label: {
            label()
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel("当前书源\(currentSourceName)，切换书源")
        .accessibilityIdentifier(discoverSourceIdentifier)
    }

    private func discoverLoginTrigger<Label: View>(
        @ViewBuilder label: @escaping (StoredSource) -> Label
    ) -> some View {
        DiscoverSourceLoginButton(
            source: viewModel.selectedSource,
            container: container,
            viewModel: viewModel,
            authCoordinator: authCoordinator
        ) { source in
            label(source)
        }
    }

    @ViewBuilder
    private func discoverControlsTrigger<Label: View>(
        @ViewBuilder label: (_ summary: String, _ activeSummary: String?) -> Label
    ) -> some View {
        if !viewModel.exploreControls.isEmpty {
            let activeSummary = activeControlsSummary
            let summary = activeSummary ?? String(localized: "筛选")
            Button {
                AppHaptics.selection()
                isControlsSheetPresented = true
            } label: {
                label(summary, activeSummary)
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel("筛选")
            .accessibilityValue(Text(summary))
            .accessibilityIdentifier("discover.source.controls")
        }
    }

    @ViewBuilder
    private func discoverSettingsTrigger<Label: View>(
        @ViewBuilder label: @escaping () -> Label
    ) -> some View {
        DiscoverSourceSettingsButton(
            source: viewModel.selectedSource,
            viewModel: viewModel,
            onOpenSettings: onOpenSourceSettings,
            label: label
        )
    }

    /// 当前已选条件的简短摘要，例如「男频 · 小说 · 聚合搜索」；没有可摘要的值时为 nil。
    private var activeControlsSummary: String? {
        let values = viewModel.exploreControls
            .filter { $0.kind == .select || $0.kind == .toggle }
            .compactMap { $0.displayValue(infoMap: viewModel.exploreInfo) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !values.isEmpty else { return nil }
        return values.prefix(3).joined(separator: " · ")
    }

    /// 书源自带的控件（搜索、刷新、登录、各类下拉）放在底部弹窗里，页面本身只留列表。
    /// 下拉选择后保持打开、立刻刷新下面的书；按钮和文本提交后自动收起，结果直接可见。
    private var controlsSheet: some View {
        CompatibleNavigationRoot {
            ScrollView {
                DiscoverExploreControlsView(
                    items: viewModel.exploreControls,
                    infoMap: viewModel.exploreInfo,
                    isBusy: viewModel.isRunningExploreControl,
                    usesPairedControls: appearance.pairsExploreControls
                ) { item, value, drafts in
                    guard let sourceID = viewModel.selectedSource?.alias else { return }
                    let selection = ExploreControlSelection(sourceID: sourceID, item: item, value: value, drafts: drafts)
                    let closesSheet = item.kind == .button || (item.kind == .text && item.action?.isEmpty == false)
                    if closesSheet {
                        pendingExploreControl = selection
                        isControlsSheetPresented = false
                    } else {
                        runExploreControl(selection)
                    }
                }
                .padding(.horizontal, AppSpacing.standard)
                .padding(.vertical, AppSpacing.standard)
            }
            .navigationTitle("筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { isControlsSheetPresented = false }
                }
            }
        }
        .discoverSheetDetents()
    }

    private struct ExploreControlSelection {
        let sourceID: String
        let item: ExploreMenuItem
        let value: String?
        let drafts: [String: String]
    }

    private func runPendingExploreControl() {
        guard let selection = pendingExploreControl else { return }
        pendingExploreControl = nil
        runExploreControl(selection)
    }

    private func runExploreControl(_ selection: ExploreControlSelection) {
        startLoad {
            guard !Task.isCancelled, viewModel.selectedSource?.alias == selection.sourceID,
                  let destination = await viewModel.performExploreControl(selection.item, value: selection.value,
                                                                           textValues: selection.drafts) else { return }
            isControlsSheetPresented = false
            switch destination {
            case .search(let query, let sourceID): onSearch(query, sourceID)
            case .login(let source): DiscoverSourceLogin.open(source, viewModel: viewModel, authCoordinator: authCoordinator)
            }
        }
    }

    // MARK: - Top Tab Bar (一级分类/频道，带青色下划线指示器)
    @ViewBuilder
    private var topTabBar: some View {
        let tabs = resolveTopTabs()
        if !tabs.isEmpty {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if appearance.tabBarStyle != .classicUnderline {
                        inkTopTabBar(tabs)
                    } else {
                        classicTopTabBar(tabs)
                    }
                    if placesSettingsInlineWithTabs {
                        discoverSettingsTrigger {
                            DiscoverStandardSettingsLabel()
                                .foregroundStyle(accent)
                        }
                        .padding(.trailing, AppSpacing.small)
                    }
                }
                if appearance.tabBarStyle == .classicUnderline {
                    Divider()
                        .overlay(Color(.separator).opacity(0.35))
                }
            }
        }
    }

    private func classicTopTabBar(_ tabs: [DiscoverTopTabItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 26) {
                ForEach(tabs) { tab in
                    Button {
                        AppHaptics.selection()
                        tab.action()
                    } label: {
                        VStack(spacing: 6) {
                            Text(tab.title)
                                .appFont(size: 16)
                                .foregroundStyle(tab.isSelected ? accent : Color.primary)
                                .animation(AppMotion.fast, value: tab.isSelected)

                            // 香色频道指示条：短粗红橙条
                            Capsule()
                                .fill(accent)
                                .frame(width: 13, height: 3)
                                .opacity(tab.isSelected ? 1 : 0)
                                .scaleEffect(x: tab.isSelected ? 1 : 0.2, y: 1)
                                .animation(AppMotion.standard, value: tab.isSelected)
                        }
                        .frame(minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tab.isSelected ? .isSelected : [])
                    .accessibilityIdentifier("discover.\(tab.id)")
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.top, 6)
        }
    }

    private struct DiscoverTopTabItem: Identifiable {
        let id: String
        let title: String
        let isSelected: Bool
        let action: () -> Void
    }

    private var showsEntriesAsTabs: Bool {
        (2...8).contains(viewModel.categoryEntries.count + viewModel.rankingEntries.count)
    }

    private func resolveTopTabs() -> [DiscoverTopTabItem] {
        if !viewModel.sourceActionTabs.isEmpty {
            return viewModel.sourceActionTabs.map { entry in
                DiscoverTopTabItem(id: "action.\(entry.actionKey)", title: entry.actionKey,
                                   isSelected: viewModel.selectedEntry?.actionKey == entry.actionKey,
                                   action: {
                    guard viewModel.selectedEntry?.actionKey != entry.actionKey else { return }
                    startLoad {
                        await viewModel.loadEntry(entry, allowAutoFallback: false, autoAdvanceFromEmpty: false)
                    }
                })
            }
        }

        let categoryCount = viewModel.categoryEntries.count
        let rankingCount = viewModel.rankingEntries.count

        // 场景 1: 书源具备分类与榜单且总数 <= 8，直接展开为顶栏 Tab（如起点中文网：男频、女频、出版书籍、总排行榜、女频排行榜）
        if showsEntriesAsTabs {
            var tabs: [DiscoverTopTabItem] = []
            for entry in viewModel.categoryEntries {
                let isSelected = viewModel.selectedEntry?.id == entry.id
                tabs.append(
                    DiscoverTopTabItem(
                        id: entry.id,
                        title: entry.label,
                        isSelected: isSelected,
                        action: {
                            handleFilterEntrySelection(entry.id)
                        }
                    )
                )
            }
            for entry in viewModel.rankingEntries {
                let isSelected = viewModel.selectedEntry?.id == entry.id
                tabs.append(
                    DiscoverTopTabItem(
                        id: entry.id,
                        title: entry.label,
                        isSelected: isSelected,
                        action: {
                            handleFilterEntrySelection(entry.id)
                        }
                    )
                )
            }
            return tabs
        }

        // 场景 2: 书源分类/榜单数量较多，提供【分类】与【榜单】大类切换
        if categoryCount > 0 && rankingCount > 0 {
            return [
                DiscoverTopTabItem(
                    id: "mode.category",
                    title: String(localized: "分类"),
                    isSelected: viewModel.currentDiscoverMode == .category,
                    action: {
                        Task { await viewModel.selectDiscoverMode(.category) }
                    }
                ),
                DiscoverTopTabItem(
                    id: "mode.ranking",
                    title: String(localized: "榜单"),
                    isSelected: viewModel.currentDiscoverMode == .ranking,
                    action: {
                        Task { await viewModel.selectDiscoverMode(.ranking) }
                    }
                )
            ]
        }

        return []
    }

    // MARK: - Dot-separated Flow Layout (点分式排版：全部 • 玄幻 • 奇幻 …，每个筛选维度另起一行)
    @ViewBuilder
    private var categoryFlowLayout: some View {
        let layout = categoryLayout(availableWidth: max(availableWidth - 32, 100))
        let highlightedIDs = highlightCache.ids(
            owner: ObjectIdentifier(viewModel),
            revision: viewModel.activeEntriesRevision,
            selected: viewModel.selectedEntry,
            entries: viewModel.activeEntries
        )
        if appearance.usesGroupedCategoryFlow {
            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                ForEach(layout.dimensions) { dimension in
                    categoryDimension(dimension, highlightedIDs: highlightedIDs, groupTails: layout.tails)
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.vertical, AppSpacing.standard)
        } else {
            wrappedCategoryLayout(layout, highlightedIDs: highlightedIDs)
        }
    }

    private func categoryDimension(
        _ dimension: DiscoverCategoryLayout.Dimension,
        highlightedIDs: Set<String>,
        groupTails: Set<String>
    ) -> some View {
        let expanded = expandedCategoryDimensions.contains(dimension.id)
        return VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
            if expanded {
                ForEach(dimension.rows, id: \.first?.id) { row in
                    HStack(spacing: 0) {
                        categoryOptions(row, highlightedIDs: highlightedIDs, groupTails: groupTails,
                                        collapsingDimensionID: dimension.id)
                        if row.last?.id == dimension.options.last?.id {
                            Spacer(minLength: AppSpacing.xSmall)
                            categoryExpansionButton(dimension.id, expanded: true)
                        }
                    }
                    .frame(minHeight: CategoryFlowMetrics.lineHeight)
                }
            } else {
                HStack(spacing: AppSpacing.xSmall) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 0) {
                            categoryOptions(dimension.options, highlightedIDs: highlightedIDs, groupTails: groupTails)
                        }
                        .padding(.horizontal, 7)
                    }
                    if dimension.rows.count > 1 {
                        categoryExpansionButton(dimension.id, expanded: false)
                    }
                }
                .frame(minHeight: CategoryFlowMetrics.lineHeight)
            }
        }
    }

    private func categoryExpansionButton(_ dimensionID: String, expanded: Bool) -> some View {
        Button {
            if expanded { expandedCategoryDimensions.remove(dimensionID) }
            else { expandedCategoryDimensions.insert(dimensionID) }
        } label: {
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: DiscoverCategoryLayout.expansionButtonWidth, height: CategoryFlowMetrics.lineHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel(expanded ? "收起这一组筛选" : "展开这一组筛选")
        .accessibilityIdentifier("discover.categoryDimension.\(dimensionID)")
    }

    private func categoryOptions(
        _ entries: [DiscoverFilterEntry], highlightedIDs: Set<String>, groupTails: Set<String>,
        collapsingDimensionID: String? = nil
    ) -> some View {
        ForEach(entries, id: \.id) { (entry: DiscoverFilterEntry) in
            let isSelected = highlightedIDs.contains(entry.id)
            Button {
                AppHaptics.selection()
                handleFilterEntrySelection(entry.id, collapsingDimensionID: collapsingDimensionID)
            } label: {
                Text(entry.label)
                    .font(.system(size: CategoryFlowMetrics.fontSize,
                                  weight: appearance.highlightsSelectedCategory && isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? accent : Color.skin(.filterText))
                    .lineLimit(1)
                    .background {
                        if appearance.highlightsSelectedCategory, isSelected {
                            Capsule(style: .continuous)
                                .fill(InkPaper.accentSoft)
                                .padding(.horizontal, -7)
                                .padding(.vertical, -5)
                        }
                    }
                    .animation(AppMotion.fast, value: isSelected)
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityAddTraits(isSelected ? .isSelected : [])

            if !groupTails.contains(entry.id) {
                Text("•")
                    .appFont(size: 13)
                    .foregroundStyle(Color.skin(.filterDot))
                    .padding(.horizontal, CategoryFlowMetrics.dotPadding)
                    .accessibilityHidden(true)
            }
        }
    }

    private func wrappedCategoryLayout(
        _ layout: DiscoverCategoryLayout.Result, highlightedIDs: Set<String>
    ) -> some View {
        let allRows = layout.rows
        let visibleRows: [[DiscoverFilterEntry]]
        let isLargeList = allRows.count > collapsedRowLimit + 1

        if isLargeList && !isCategoriesExpanded {
            var prefixRows = Array(allRows.prefix(collapsedRowLimit))
            if let selected = viewModel.selectedEntry,
               !prefixRows.contains(where: { $0.contains(where: { $0.id == selected.id }) }),
               let rowWithSelected = allRows.first(where: { $0.contains(where: { $0.id == selected.id }) }) {
                prefixRows.append(rowWithSelected)
            }
            visibleRows = prefixRows
        } else {
            visibleRows = allRows
        }

        return VStack(alignment: .leading, spacing: 19) {
            if isLargeList {
                Menu {
                    ForEach(viewModel.activeEntries) { entry in
                        Toggle(isOn: .radio(isOn: highlightedIDs.contains(entry.id)) {
                            handleFilterEntrySelection(entry.id)
                        }) {
                            Text(entry.label)
                        }
                    }
                } label: {
                    HStack {
                        Text(viewModel.selectedEntry?.label ?? String(localized: "选择分类"))
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down")
                    }
                    .appFont(size: 14, weight: .medium)
                    .padding(10)
                    .background(Color.skin(.fieldFill), in: RoundedRectangle(cornerRadius: 10))
                }
                .accessibilityIdentifier("discover.categoryPicker")
            }
            ForEach(0..<visibleRows.count, id: \.self) { rowIndex in
                HStack(spacing: 0) {
                    categoryOptions(visibleRows[rowIndex], highlightedIDs: highlightedIDs, groupTails: layout.tails)
                    Spacer(minLength: 0)
                }
            }

            if isLargeList {
                Button {
                    AppHaptics.light()
                    withAnimation(AppMotion.standard) {
                        isCategoriesExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: AppSpacing.xSmall) {
                        Text(isCategoriesExpanded ? String(localized: "收起") : String(localized: "展开全部（共\(viewModel.activeEntries.count)项）"))
                            .appFont(size: 13)
                        Image(systemName: isCategoriesExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Color.skin(.filterText))
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(AppPressableButtonStyle())
            }
        }
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, 14)
        // 不铺底：页面底由 DiscoverView 按主题统一提供（灯下透明，透出山水宣纸底），避免出现色块。
    }

    /// 发现页外观（频道栏样式、强调色等），取值见 AppComponentAppearanceKinds.swift。
    private var appearance: DiscoverAppearanceKind { DiscoverAppearanceKind.active }
    /// 发现页页面底：灯下等透明底主题不铺色（透出首页的山水宣纸底），其余主题铺当前色板的页面画布。
    private var pageBackground: Color {
        appearance.hasTransparentPageBackground ? Color.clear : InkPaper.pageCanvas
    }
    /// 灯下频道栏：纯文字，选中项墨色、其余淡灰。
    private var plainTextTabs: Bool { appearance.tabBarStyle == .plainText }

    private func inkTopTabBar(_ tabs: [DiscoverTopTabItem]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: plainTextTabs ? 2 : 8) {
                ForEach(tabs) { tab in
                    Button {
                        AppHaptics.selection()
                        withAnimation(reduceMotion ? nil : InkPaper.selectionSpring) { tab.action() }
                    } label: {
                        Text(tab.title)
                            .appFont(size: 14.5, weight: tab.isSelected ? .semibold : .medium)
                            .foregroundStyle(plainTextTabs ? (tab.isSelected ? InkPaper.ink : InkPaper.inkTertiary) : (tab.isSelected ? InkPaper.canvas : InkPaper.ink.opacity(0.75)))
                            .padding(.horizontal, plainTextTabs ? 9 : 15)
                            .frame(height: 34)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(plainTextTabs ? AnyShapeStyle(Color.clear) : (tab.isSelected ? AnyShapeStyle(InkPaper.ink) : AnyShapeStyle(InkPaper.fill)))
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(AppPressableButtonStyle())
                    .accessibilityAddTraits(tab.isSelected ? .isSelected : [])
                    .accessibilityIdentifier("discover.\(tab.id)")
                }
            }
            .padding(.horizontal, AppSpacing.standard)
            .padding(.vertical, 8)
        }
    }

    /// 折行结果由 `DiscoverCategoryLayoutCache` 按（视图模型、分类版本号、宽度）缓存：
    /// 条目很多的书源（几千个分类）每次 `body` 都全量折行或全量哈希会把主线程占满。
    /// 高亮 ID 同理，见 `highlightCache`（语义说明在 `DiscoverCategoryLayout.effectivelySelectedIDs`）。
    private func categoryLayout(availableWidth: CGFloat) -> DiscoverCategoryLayout.Result {
        categoryLayoutCache.layout(
            owner: ObjectIdentifier(viewModel),
            revision: viewModel.activeEntriesRevision,
            availableWidth: availableWidth,
            entries: viewModel.activeEntries,
            fontSize: CategoryFlowMetrics.fontSize,
            dotPadding: CategoryFlowMetrics.dotPadding
        )
    }

    private var currentSourceName: String {
        let name = viewModel.selectedSource?.source.sourceName
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? String(localized: "未选择书源") : name
    }

    private var emptyFeedMessage: String {
        if let label = viewModel.selectedEntry?.label, !label.isEmpty {
            return String(localized: "「\(currentSourceName)」的「\(label)」暂时没有书。")
        }
        return String(localized: "这个书源还没有可浏览的分类。")
    }

    private var visibleExploreControlNotice: String? {
        guard let raw = viewModel.exploreControlNotice?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              !SourceUserFacingMessage.isTechnicalDiagnostic(raw) else {
            return nil
        }
        if viewModel.items.isEmpty, let error = viewModel.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !error.isEmpty, raw == error || raw.contains(error) || error.contains(raw) {
            return nil
        }
        return raw
    }

    private var userFacingHintText: String? {
        guard let resolution = viewModel.sourceResolution, resolution.fallbackApplied else {
            return nil
        }
        return String(localized: "当前书源不可用，已自动切到 \(currentSourceName)。")
    }

    private func handleFilterEntrySelection(_ entryID: String, collapsingDimensionID: String? = nil) {
        guard let entry = viewModel.activeEntries.first(where: { $0.id == entryID })
                ?? viewModel.categoryEntries.first(where: { $0.id == entryID })
                ?? viewModel.rankingEntries.first(where: { $0.id == entryID }) else {
            return
        }
        if isCategoriesExpanded || collapsingDimensionID != nil {
            withAnimation(AppMotion.standard) {
                isCategoriesExpanded = false
                if let collapsingDimensionID {
                    expandedCategoryDimensions.remove(collapsingDimensionID)
                }
            }
        }
        startLoad {
            await viewModel.loadFilterEntry(
                entry,
                allowAutoFallback: false,
                autoAdvanceFromEmpty: false
            )
        }
    }

    private func startLoad(_ operation: @escaping @MainActor () async -> Void) {
        activeLoadTask?.cancel()
        activeLoadTask = Task {
            await operation()
        }
    }
}

/// 发现页的书源设置（齿轮）入口：发现页书源行与悬浮顶栏（底部导航栏开启时）的书源行共用，
/// 统一点击动作（记录设置往返基线 → 打开书源详情 / 设置）与无障碍标识；没有已选书源时不显示。
struct DiscoverSourceSettingsButton<Label: View>: View {
    let source: StoredSource?
    @ObservedObject var viewModel: DiscoverViewModel
    let onOpenSettings: (String) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        if let source {
            Button {
                viewModel.beginSettingsRoundTrip(for: source)
                onOpenSettings(source.alias)
            } label: {
                label()
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel("书源设置")
            .accessibilityIdentifier("discover.source.settings")
        }
    }
}

private struct DiscoverWidthPreferenceKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}


private enum CategoryFlowMetrics {
    static let fontSize: CGFloat = 15
    static let dotPadding: CGFloat = 10
    static let lineHeight: CGFloat = 28
}

private extension View {
    /// iOS 16+ 用半屏/全屏两档；iOS 15 保持系统默认的全屏弹窗。
    @ViewBuilder
    func discoverSheetDetents() -> some View {
        if #available(iOS 16.0, *) {
            presentationDetents([.medium, .large])
        } else {
            self
        }
    }
}

/// 发现页的书源登录入口（顶栏按钮使用）：登录完成后重新加载当前发现分类。
enum DiscoverSourceLogin {
    @MainActor
    static func hasLoginEntry(for storedSource: StoredSource, container: DependencyContainer) -> Bool {
        hasLoginEntry(for: storedSource, accessActionService: container.legadoAccessActionService)
    }

    nonisolated static func hasLoginEntry(
        for storedSource: StoredSource,
        accessActionService: LegadoAccessActionService
    ) -> Bool {
        let source = LegadoExecutionSourceFactory.makeForAuthentication(from: storedSource)
        return accessActionService.hasLoginEntry(for: source)
    }

    @MainActor
    static func open(
        _ source: StoredSource,
        viewModel: DiscoverViewModel,
        authCoordinator: SourceAuthenticationCoordinator
    ) {
        let sourceAlias = source.alias
        let entryID = viewModel.selectedEntry?.id
        authCoordinator.requestLoginAndResume(
            source: source,
            reason: String(localized: "发现页打开书源登录或注册"),
            intent: AuthResumeIntent(
                context: nil,
                action: AuthResumeAction(kind: .reloadDiscoverEntry) { token in
                    guard token.sourceAlias == sourceAlias,
                          viewModel.selectedSource?.alias == sourceAlias,
                          viewModel.selectedEntry?.id == entryID else { return .skipped }
                    await viewModel.refreshCurrentSource()
                    guard viewModel.selectedSource?.alias == sourceAlias,
                          viewModel.selectedEntry?.id == entryID else { return .skipped }
                    return viewModel.errorMessage == nil ? .resumed : .failed
                }
            )
        )
    }
}
